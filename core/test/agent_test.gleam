//// Step 2 of the spec: RunAgent, Infer and the conversation plugin.
//// The backend is `test/fake_claude.sh`; no test calls a real model.
//// Build the plugins first:
////     cargo build --release --target wasm32-unknown-unknown

import gleam/erlang/process.{type Subject}
import gleam/http
import gleam/http/request
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import golem
import golem/claude
import golem/config
import golem/core.{type Notice}
import golem/http as golem_http
import golem/json_schema
import golem/manifest
import golem/primitive
import golem/store
import golem/value
import simplifile

type Env {
  Env(c: core.Core, notices: Subject(Notice), db: String, fake: String)
}

fn settings(fake: String) -> config.Config {
  let d = config.default()
  config.Config(
    ..d,
    tools: config.ToolServer(port: 0, call_timeout_ms: 5000),
    test_tools: True,
    backend: config.Backend(
      ..d.backend,
      claude: "test/fake_claude.sh",
      env: [#("FAKE_DIR", fake)],
      workspaces: fake <> "/work",
      run_timeout_ms: 20_000,
      infer_timeout_ms: 20_000,
      openai: None,
    ),
  )
}

fn fresh(name: String) -> #(String, String) {
  let db = "build/agent-" <> name <> ".db"
  let assert Ok(here) = simplifile.current_directory()
  let fake = here <> "/build/agent-" <> name <> "-fake"
  let _ = simplifile.delete(db)
  let _ = simplifile.delete(db <> "-wal")
  let _ = simplifile.delete(db <> "-shm")
  let _ = simplifile.delete(fake)
  let assert Ok(_) = simplifile.create_directory_all(fake)
  #(db, fake)
}

fn boot(db: String, fake: String, plugins: List(String)) -> Env {
  let assert Ok(c) = core.start_with(db, settings(fake))
  let notices = process.new_subject()
  core.listen(c, notices)
  list.each(plugins, fn(name) {
    let assert Ok(#(text, bytes)) = golem.read_plugin("../plugins/" <> name)
    let assert Ok(_) = core.install(c, text, bytes, "test")
  })
  Env(c, notices, db, fake)
}

fn start(name: String, plugins: List(String)) -> Env {
  let #(db, fake) = fresh(name)
  boot(db, fake, plugins)
}

fn wait_for(notices: Subject(Notice), pick: fn(Notice) -> Bool) -> Notice {
  case process.receive(notices, 10_000) {
    Ok(n) ->
      case pick(n) {
        True -> n
        False -> wait_for(notices, pick)
      }
    Error(Nil) -> panic as "no notice came"
  }
}

fn finished(notices: Subject(Notice)) -> Notice {
  wait_for(notices, fn(n) {
    case n {
      core.RunFinished(..) -> True
      _ -> False
    }
  })
}

fn told(notices: Subject(Notice)) -> Notice {
  wait_for(notices, fn(n) {
    case n {
      core.Told(..) -> True
      _ -> False
    }
  })
}

fn read(path: String) -> String {
  let assert Ok(text) = simplifile.read(path)
  text
}

fn steps(db: String, command: String) -> List(String) {
  let assert Ok(s) = store.open(db)
  let kinds =
    store.records_about_command(s, command)
    |> list.filter(fn(r) { r.kind == "AgentStep" })
    |> list.map(fn(r) {
      let assert Ok(v) = value.parse(r.data)
      let assert Ok(value.String(kind)) = value.field(v, "kind")
      kind
    })
  store.close(s)
  kinds
}

fn context_step(db: String, command: String) -> value.Value {
  let assert Ok(s) = store.open(db)
  let assert [first, ..] =
    store.records_about_command(s, command)
    |> list.filter(fn(r) { r.kind == "AgentStep" })
  store.close(s)
  let assert Ok(v) = value.parse(first.data)
  let assert Ok(data) = value.field(v, "data")
  data
}

pub fn chat_turn_test() {
  let env = start("chat", ["conversation"])
  let id = core.user_message(env.c, primitive.main, "hello")
  let run = string.inspect(id) <> "/conversation/0"
  // The reply streams into the main conversation, then the run ends.
  let assert core.Streamed(command:, conversation:, text:) =
    wait_for(env.notices, fn(n) {
      case n {
        core.Streamed(..) -> True
        _ -> False
      }
    })
  assert command == run
  assert conversation == primitive.main
  assert text == "fake "
  let assert core.RunFinished(command:, conversation:, result:) =
    finished(env.notices)
  assert command == run
  assert conversation == Some(primitive.main)
  assert result == Ok("fake reply 1")

  // A new session, with the message as input from the user.
  let args = read(env.fake <> "/args-1.txt")
  assert string.contains(args, "--session-id\n")
  assert string.contains(args, "--disable-slash-commands\n")
  assert string.contains(args, "--strict-mcp-config\n")
  assert string.contains(args, "--tools\nRead,Write,Edit,Glob,Grep\n")
  assert !string.contains(args, "Bash")
  let prompt = read(env.fake <> "/prompt-1.txt")
  assert string.contains(
    prompt,
    "<input source=\"ByUser\" ref=\""
      <> string.inspect(id)
      <> "\">hello</input>",
  )
  // The main conversation is private from the start.
  assert value.field(context_step(env.db, run), "private")
    == Ok(value.Bool(True))
  assert value.field(context_step(env.db, run), "untrusted")
    == Ok(value.Bool(False))
  process.sleep(200)
  assert steps(env.db, run) == ["context", "init", "assistant", "result"]

  // The second turn continues the session and sends only what is new.
  let id2 = core.user_message(env.c, primitive.main, "again")
  let assert core.RunFinished(result: Ok("fake reply 2"), ..) =
    finished(env.notices)
  let args = read(env.fake <> "/args-2.txt")
  assert string.contains(args, "--resume\n")
  let prompt = read(env.fake <> "/prompt-2.txt")
  assert !string.contains(prompt, "hello")
  assert !string.contains(prompt, "fake reply 1")
  assert string.contains(prompt, ">again</input>")

  // The backend lost its session: the core builds the whole context again
  // from the log and starts a new one.
  let assert Ok(_) = simplifile.delete(env.fake <> "/sessions")
  let id3 = core.user_message(env.c, primitive.main, "third")
  let run3 = string.inspect(id3) <> "/conversation/0"
  let assert core.RunFinished(result: Ok("fake reply 4"), ..) =
    finished(env.notices)
  assert string.contains(read(env.fake <> "/args-3.txt"), "--resume\n")
  assert string.contains(read(env.fake <> "/args-4.txt"), "--session-id\n")
  let prompt = read(env.fake <> "/prompt-4.txt")
  assert string.contains(prompt, "<history>")
  assert string.contains(prompt, ">hello</message>")
  assert string.contains(prompt, "role=\"assistant\" source=\"ByAssistant\"")
  assert string.contains(prompt, "fake reply 2")
  assert !string.contains(prompt, ">third</message>")
  process.sleep(200)
  assert list.contains(steps(env.db, run3), "session_lost")
  core.stop(env.c)

  // The conversation plugin recorded the turns as references.
  let assert Ok(s) = store.open(env.db)
  let assert Ok(row) = store.plugin(s, "conversation")
  assert string.contains(row.state, "\"Done\"")
  assert !string.contains(row.state, "hello")
  assert list.length(store.conversation_items(s, primitive.main)) == 6
  let _ = id2
  store.close(s)
}

pub fn runs_of_one_session_wait_test() {
  let env = start("queue", ["conversation"])
  let first = core.user_message(env.c, primitive.main, "SLEEP first")
  let second = core.user_message(env.c, primitive.main, "second")
  let _third = core.user_message(env.c, primitive.main, "third")
  let assert core.RunFinished(command: a, ..) = finished(env.notices)
  let assert core.RunFinished(command: b, ..) = finished(env.notices)
  let assert core.RunFinished(..) = finished(env.notices)
  assert a == string.inspect(first) <> "/conversation/0"
  assert b == string.inspect(second) <> "/conversation/0"
  // A run sees no message that came after its own.
  assert !string.contains(read(env.fake <> "/prompt-1.txt"), "second")
  assert !string.contains(read(env.fake <> "/prompt-2.txt"), "third")
  // The second run started after the first, and continued its session.
  assert string.contains(read(env.fake <> "/args-2.txt"), "--resume\n")
  core.stop(env.c)
}

pub fn a_plugin_reads_only_its_own_events_test() {
  let env = start("peek", ["conversation", "echo"])
  let _ = core.user_message(env.c, primitive.main, "hello")
  // Wait for the conversation's run; its CommandDone went only to conversation.
  let assert core.RunFinished(command:, ..) =
    wait_for(env.notices, fn(n) {
      case n {
        core.RunFinished(conversation: Some(_), ..) -> True
        _ -> False
      }
    })
  process.sleep(200)
  let assert Ok(s) = store.open(env.db)
  let assert [done] =
    store.records_of_kind(s, "EventReceived")
    |> list.filter(fn(r) {
      string.contains(r.data, "\"command\":\"" <> command <> "\"")
    })
  store.close(s)
  let assert Some(id) = done.event
  let _ =
    core.user_message(env.c, primitive.main, "/peek " <> string.inspect(id))
  let assert core.Told(text:, ..) =
    wait_for(env.notices, fn(n) {
      case n {
        core.Told(text:, ..) -> string.contains(text, "/echo/0 失敗")
        _ -> False
      }
    })
  assert string.contains(text, "is not an event that was sent to echo")
  core.stop(env.c)
}

pub fn failed_run_is_told_test() {
  let env = start("fail", ["conversation"])
  let _ = core.user_message(env.c, primitive.main, "FAIL please")
  let assert core.RunFinished(result: Error(e), ..) = finished(env.notices)
  assert e == "fake failure"
  let assert core.Told(text:, ..) = told(env.notices)
  assert text == "這一輪沒有完成：fake failure"
  core.stop(env.c)
}

pub fn infer_checks_the_output_test() {
  let env = start("infer", ["echo"])
  let id = core.user_message(env.c, primitive.main, "/infer what is 2+2")
  let assert core.RunFinished(conversation: None, result: Ok(_), ..) =
    finished(env.notices)
  let assert core.Told(text:, ..) = told(env.notices)
  assert string.contains(text, "\"answer\":\"fake\"")
  let args = read(env.fake <> "/args-1.txt")
  assert string.contains(args, "--tools\n\n")
  assert string.contains(args, "--no-session-persistence\n")
  assert string.contains(args, "--json-schema\n")
  assert string.contains(
    read(env.fake <> "/prompt-1.txt"),
    "/infer what is 2+2",
  )
  process.sleep(200)
  assert steps(env.db, string.inspect(id) <> "/echo/0") == ["context", "result"]

  // A reply that does not match the schema fails the command.
  let _ = core.user_message(env.c, primitive.main, "/infer BADSCHEMA")
  let assert core.RunFinished(result: Error(e), ..) = finished(env.notices)
  assert string.contains(e, "$.answer is required")
  core.stop(env.c)
}

pub fn share_test() {
  let env = start("share", ["conversation"])
  let token = "0123456789abcdef"
  let post = fn(body, auth) {
    request.new()
    |> request.set_method(http.Post)
    |> request.set_path("/share")
    |> request.set_body(<<body:utf8>>)
    |> fn(r) {
      case auth {
        True -> request.set_header(r, "authorization", "Bearer " <> token)
        False -> r
      }
    }
    |> golem_http.handle(env.c, token, _)
  }
  assert post("note=hi", False).status == 401
  assert post("", True).status == 400
  let reply =
    post(
      "note=%E9%80%99%E9%80%B1%E8%A6%81%E8%AE%80&url=https%3A%2F%2Fexample.com%2Fa&title=A+paper",
      True,
    )
  assert reply.status == 200
  let assert core.RunFinished(command:, result: Ok(_), ..) =
    finished(env.notices)
  let prompt = read(env.fake <> "/prompt-1.txt")
  assert string.contains(prompt, "source=\"ByUser\"")
  assert string.contains(prompt, ">這週要讀</input>")
  assert string.contains(prompt, "source=\"SharedByUser\" ref=")
  assert string.contains(prompt, "A paper\nhttps://example.com/a</input>")
  // Shared content turns on "untrusted", and the label stays with the session.
  assert value.field(context_step(env.db, command), "untrusted")
    == Ok(value.Bool(True))
  let id = core.user_message(env.c, primitive.main, "next")
  let _ = finished(env.notices)
  assert value.field(
      context_step(env.db, string.inspect(id) <> "/conversation/0"),
      "untrusted",
    )
    == Ok(value.Bool(True))
  core.stop(env.c)
}

pub fn restart_interrupts_a_run_test() {
  let #(db, fake) = fresh("restart")
  let env = boot(db, fake, ["conversation"])
  let id = core.user_message(env.c, primitive.main, "SLEEP long")
  process.sleep(300)
  core.stop(env.c)
  // The run was cut off. After the restart the plugin gets an error, not a
  // second run.
  // The Tell can come while the core recovers, before the test listens, so
  // it is read from the store.
  let env = boot(db, fake, [])
  process.sleep(2500)
  let assert Ok(s) = store.open(db)
  assert store.command_status(s, string.inspect(id) <> "/conversation/0")
    == Ok("done")
  let assert Ok(text) =
    store.commands_with_status(s, store.Done)
    |> list.find_map(fn(q) {
      case q.command {
        primitive.Tell(text:, ..) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  assert text
    == "這一輪沒有完成：interrupted: the core restarted while this run was going"
  store.close(s)
  core.stop(env.c)
}

pub fn json_schema_test() {
  let assert Ok(schema) =
    value.parse(
      "{\"type\":\"object\",\"properties\":{\"from\":{\"type\":\"string\"},\"due\":{\"type\":[\"string\",\"null\"]},\"tags\":{\"type\":\"array\",\"items\":{\"enum\":[\"a\",\"b\"]}}},\"required\":[\"from\",\"due\"],\"additionalProperties\":false}",
    )
  let check = fn(text) {
    let assert Ok(data) = value.parse(text)
    json_schema.check(schema, data)
  }
  assert check("{\"from\":\"ta\",\"due\":null}") == Ok(Nil)
  assert check("{\"from\":\"ta\",\"due\":\"x\",\"tags\":[\"a\"]}") == Ok(Nil)
  assert check("{\"from\":\"ta\"}") == Error("$.due is required")
  assert check("{\"from\":1,\"due\":null}")
    == Error("$.from should be string, but it is integer/number")
  assert check("{\"from\":\"ta\",\"due\":null,\"x\":1}")
    == Error("$.x is not allowed")
  assert check("{\"from\":\"ta\",\"due\":null,\"tags\":[\"c\"]}")
    == Error("$.tags[0] is not one of [\"a\",\"b\"]")
}

pub fn claude_lines_test() {
  let assert claude.Delta("hi") =
    claude.read_line(
      "{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}}",
    )
  let assert claude.Done(final) =
    claude.read_line(
      "{\"type\":\"result\",\"is_error\":true,\"session_id\":\"s\",\"errors\":[\"No conversation found\"],\"startup_failure_reason\":\"resume_target_not_found\"}",
    )
  assert final.session_lost
  assert final.is_error
  assert claude.read_line("not json") == claude.NotJson("not json")
}

pub fn step_1_events_still_read_test() {
  // Step 1 wrote UserMessage without `shared`.
  let assert Ok(primitive.Event(
    body: primitive.UserMessage(shared: None, text: "hi", ..),
    ..,
  )) =
    json.parse(
      "{\"id\":1,\"cause\":null,\"origin\":\"FromUser\",\"at\":\"2026-12-18T09:00:00Z\",\"body\":{\"type\":\"UserMessage\",\"conversation\":\"main\",\"text\":\"hi\"}}",
      primitive.event_decoder(),
    )
}

pub fn agent_args_test() {
  let backend = config.default().backend
  let server = claude.ToolServer("http://127.0.0.1:1/mcp/k", "secret")
  let args =
    claude.agent_args(backend, "sys", None, claude.NewSession("abc"), server)
  // --safe-mode would turn off Golem's own MCP server too.
  assert !list.contains(args, "--safe-mode")
  assert list.contains(args, "--disable-slash-commands")
  assert list.contains(args, "--strict-mcp-config")
  assert list.contains(args, "mcp__golem")
  assert list.any(args, string.contains(_, "Bearer secret"))
  assert list.contains(args, "acceptEdits")
  assert !list.contains(args, "bypassPermissions")
  let shell =
    claude.agent_args(
      config.Backend(..backend, allow_shell: True, runner: ["sudo", "--"]),
      "sys",
      None,
      claude.Resume("abc"),
      server,
    )
  assert list.take(shell, 3) == ["sudo", "--", "claude"]
  assert list.contains(shell, "Read,Write,Edit,Glob,Grep,Bash")
}

pub fn a_resumed_session_gets_what_the_last_run_left_out_test() {
  let env = start("leftout", ["conversation", "echo"])
  let _ = core.user_message(env.c, primitive.main, "first")
  let assert core.RunFinished(..) = finished(env.notices)
  process.sleep(200)
  let _ = core.user_message(env.c, primitive.main, "second")
  let assert core.RunFinished(..) =
    wait_for(env.notices, fn(n) {
      case n {
        core.RunFinished(conversation: Some(_), ..) -> True
        _ -> False
      }
    })
  // Echo's notice about "first" came with the first run's input, so the first
  // run left it out. The resumed session gets it now; the notice about
  // "second" waits for the next run.
  assert !string.contains(read(env.fake <> "/prompt-1.txt"), "你說了")
  let prompt = read(env.fake <> "/prompt-2.txt")
  assert string.contains(read(env.fake <> "/args-2.txt"), "--resume\n")
  assert string.contains(prompt, "role=\"notice\" source=\"ToldBy:echo\"")
  assert string.contains(prompt, "#1 你說了：first")
  assert !string.contains(prompt, "你說了：second")
  core.stop(env.c)
}

pub fn only_the_conversation_plugin_streams_test() {
  let assert Ok(other) =
    manifest.parse("name = \"other\"\n[uses]\nagent = true\n")
  let run =
    primitive.AgentRun(
      backend: primitive.ClaudeCode,
      context: [],
      tools: [],
      output: None,
      place: primitive.Sandbox,
      session: Some("x"),
      stream_to: Some(primitive.main),
    )
  let assert Error(_) = manifest.allows(other, primitive.RunAgent(run))
  assert manifest.allows(
      other,
      primitive.RunAgent(primitive.AgentRun(..run, stream_to: None)),
    )
    == Ok(Nil)
}
