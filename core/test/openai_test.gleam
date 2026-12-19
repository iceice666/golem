//// Step 8: the OpenAI backend (Sign in with ChatGPT). A stand-in for
//// auth.openai.com and api.openai.com answers on 127.0.0.1; no test calls
//// OpenAI. Build the plugins first:
////     cargo build --release --target wasm32-unknown-unknown

import gleam/bit_array
import gleam/bytes_tree
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/uri
import golem
import golem/agent
import golem/claude
import golem/config
import golem/core.{type Notice}
import golem/files
import golem/openai
import golem/openai_auth
import golem/primitive
import golem/store
import golem/value
import mist
import simplifile

// ------------------------------------------------------------- the fake

type Hit {
  Hit(path: String, body: String, auth: String)
}

type FakeMessage {
  Request(hit: Hit, reply: Subject(#(Int, String, String)))
  Hits(reply: Subject(List(Hit)))
}

/// A stand-in for OpenAI. `/v1/responses` answers with `answers` in order
/// (status, body). The token endpoint gives `a-1`/`r-1` for a code, and for
/// a refresh with `r-1` gives `a-2`/`r-2`; any other refresh token is
/// refused with `invalid_grant`.
fn fake_openai(answers: List(#(Int, String))) -> #(Int, Subject(FakeMessage)) {
  let made = process.new_subject()
  process.spawn(fn() {
    let inbox = process.new_subject()
    process.send(made, inbox)
    serve(inbox, answers, [])
  })
  let assert Ok(inbox) = process.receive(made, 1000)
  let port = process.new_subject()
  let assert Ok(_) =
    mist.new(fn(req) {
      let assert Ok(req) = mist.read_body(req, 10_000_000)
      let assert Ok(body) = bit_array.to_string(req.body)
      let auth = case request.get_header(req, "authorization") {
        Ok(a) -> a
        Error(_) -> ""
      }
      let reply = process.new_subject()
      process.send(inbox, Request(Hit(req.path, body, auth), reply))
      let assert Ok(#(status, kind, text)) = process.receive(reply, 5000)
      response.new(status)
      |> response.set_header("content-type", kind)
      |> response.set_body(mist.Bytes(bytes_tree.from_string(text)))
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(p, _, _) { process.send(port, p) })
    |> mist.start
  let assert Ok(port) = process.receive(port, 5000)
  #(port, inbox)
}

fn serve(
  inbox: Subject(FakeMessage),
  answers: List(#(Int, String)),
  hits: List(Hit),
) -> Nil {
  case process.receive_forever(inbox) {
    Hits(reply) -> {
      process.send(reply, list.reverse(hits))
      serve(inbox, answers, hits)
    }
    Request(hit, reply) -> {
      let hits = [hit, ..hits]
      case hit.path {
        "/api/accounts/oauth/token" -> {
          let form = uri.parse_query(hit.body) |> result_or([])
          let get = fn(k) { list.key_find(form, k) |> result_or("") }
          let answer = case get("grant_type"), get("refresh_token") {
            "authorization_code", _ -> #(200, grant("a-1", "r-1"))
            "refresh_token", "r-1" -> #(200, grant("a-2", "r-2"))
            "refresh_token", "busy" -> #(
              400,
              "{\"error\":\"temporarily_unavailable\"}",
            )
            _, _ -> #(400, "{\"error\":\"invalid_grant\"}")
          }
          process.send(reply, #(answer.0, "application/json", answer.1))
          serve(inbox, answers, hits)
        }
        "/v1/responses" ->
          case answers {
            [#(status, body), ..rest] -> {
              let kind = case status {
                200 -> "text/event-stream"
                _ -> "application/json"
              }
              process.send(reply, #(status, kind, body))
              serve(inbox, rest, hits)
            }
            [] -> {
              process.send(reply, #(500, "text/plain", "no more answers"))
              serve(inbox, answers, hits)
            }
          }
        _ -> {
          process.send(reply, #(404, "text/plain", "not found"))
          serve(inbox, answers, hits)
        }
      }
    }
  }
}

fn grant(access: String, refresh: String) -> String {
  json.to_string(
    json.object([
      #("access_token", json.string(access)),
      #("refresh_token", json.string(refresh)),
      #("id_token", json.string("not-checked")),
      #("token_type", json.string("Bearer")),
      #("expires_in", json.int(3600)),
      #("scope", json.string(openai_auth.scope)),
    ]),
  )
}

fn hits(inbox: Subject(FakeMessage)) -> List(Hit) {
  let reply = process.new_subject()
  process.send(inbox, Hits(reply))
  let assert Ok(hits) = process.receive(reply, 1000)
  hits
}

fn responses(inbox: Subject(FakeMessage)) -> List(String) {
  hits(inbox)
  |> list.filter(fn(h) { h.path == "/v1/responses" })
  |> list.map(fn(h) { h.body })
}

fn result_or(r: Result(a, b), fallback: a) -> a {
  case r {
    Ok(v) -> v
    Error(_) -> fallback
  }
}

/// A stream that answers with text, in two pieces.
fn text_answer(text: String) -> #(Int, String) {
  let half = string.length(text) / 2
  let message =
    json.object([
      #("type", json.string("message")),
      #("id", json.string("msg_1")),
      #("role", json.string("assistant")),
      #(
        "content",
        json.preprocessed_array([
          json.object([
            #("type", json.string("output_text")),
            #("text", json.string(text)),
          ]),
        ]),
      ),
    ])
  #(
    200,
    sse([
      delta(string.slice(text, 0, half)),
      delta(string.drop_start(text, half)),
      json.object([
        #("type", json.string("response.output_item.done")),
        #("item", message),
      ]),
      completed([message]),
    ]),
  )
}

/// A stream that asks for one function call.
fn call_answer(call_id: String, name: String, args: String) -> #(Int, String) {
  let item =
    json.object([
      #("type", json.string("function_call")),
      #("id", json.string("fc_" <> call_id)),
      #("call_id", json.string(call_id)),
      #("name", json.string(name)),
      #("arguments", json.string(args)),
    ])
  #(
    200,
    sse([
      json.object([
        #("type", json.string("response.output_item.done")),
        #("item", item),
      ]),
      completed([item]),
    ]),
  )
}

fn delta(text: String) -> json.Json {
  json.object([
    #("type", json.string("response.output_text.delta")),
    #("delta", json.string(text)),
  ])
}

fn completed(output: List(json.Json)) -> json.Json {
  json.object([
    #("type", json.string("response.completed")),
    #(
      "response",
      json.object([
        #("output", json.preprocessed_array(output)),
        #("usage", json.object([#("total_tokens", json.int(10))])),
      ]),
    ),
  ])
}

/// Server-sent events, with CRLF line ends in one of them.
fn sse(events: List(json.Json)) -> String {
  list.index_map(events, fn(e, i) {
    let line = "event: x\ndata: " <> json.to_string(e)
    case i {
      0 -> string.replace(line, "\n", "\r\n") <> "\r\n\r\n"
      _ -> line <> "\n\n"
    }
  })
  |> string.concat
}

// ---------------------------------------------------------------- setup

fn fresh(name: String) -> #(String, String) {
  let db = "build/openai-" <> name <> ".db"
  let assert Ok(here) = simplifile.current_directory()
  let fake = here <> "/build/openai-" <> name <> "-fake"
  let _ = simplifile.delete(db)
  let _ = simplifile.delete(db <> "-wal")
  let _ = simplifile.delete(db <> "-shm")
  let _ = simplifile.delete(fake)
  let _ = simplifile.delete(fake <> "/work.openai")
  let _ = simplifile.delete(fake <> "/work.prompts")
  let assert Ok(_) = simplifile.create_directory_all(fake)
  #(db, fake)
}

fn openai_settings(fake: String, port: Int) -> config.OpenAi {
  let base = "http://127.0.0.1:" <> int.to_string(port)
  config.OpenAi(
    ..config.default_openai("gpt-test"),
    main: True,
    token_file: fake <> "/openai-token.json",
    auth_url: base,
    api_url: base <> "/v1",
  )
}

fn settings(fake: String, openai: config.OpenAi) -> config.Config {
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
      openai: Some(openai),
    ),
  )
}

/// A token file as `openai-login` leaves it.
fn logged_in(o: config.OpenAi, expires_at: Int, refresh: String) -> Nil {
  let assert Ok(_) =
    golem_write(
      o.token_file,
      json.to_string(
        json.object([
          #("client_id", json.string("oaiapp_test")),
          #("host_id", json.string("urn:uuid:test")),
          #("access_token", json.string("a-0")),
          #("refresh_token", json.string(refresh)),
          #("expires_at", json.int(expires_at)),
        ]),
      ),
    )
  Nil
}

fn golem_write(path: String, text: String) {
  let _ = simplifile.delete(path)
  let assert Ok(_) = simplifile.write(path, text)
  simplifile.set_permissions_octal(path, 0o600)
}

/// The conversation plugin, allowed the core's test tools.
fn with_test_tools(text: String) -> String {
  string.split(text, "\n")
  |> list.map(fn(line) {
    case string.starts_with(line, "tools = [") {
      True -> "tools = [\"test.read\", \"test.write\", \"test.send\"]"
      False -> line
    }
  })
  |> string.join("\n")
}

fn as_is(text: String) -> String {
  text
}

fn boot(
  db: String,
  s: config.Config,
  plugins: List(#(String, fn(String) -> String)),
) -> #(core.Core, Subject(Notice)) {
  let assert Ok(c) = core.start_with(db, s)
  let notices = process.new_subject()
  core.listen(c, notices)
  list.each(plugins, fn(p) {
    let assert Ok(#(text, bytes)) = golem.read_plugin("../plugins/" <> p.0)
    let assert Ok(_) = core.install(c, p.1(text), bytes, "test")
  })
  #(c, notices)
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

/// The run's streamed pieces, and how it ended.
fn finished(notices: Subject(Notice)) -> #(String, Result(String, String)) {
  collect(notices, "")
}

fn collect(notices, streamed) {
  case process.receive(notices, 10_000) {
    Ok(core.Streamed(text:, ..)) -> collect(notices, streamed <> text)
    Ok(core.RunFinished(result:, ..)) -> #(streamed, result)
    Ok(_) -> collect(notices, streamed)
    Error(Nil) -> panic as "the run did not finish"
  }
}

fn records(db: String, kind: String) -> List(store.Record) {
  let assert Ok(s) = store.open(db)
  let out = store.records_of_kind(s, kind)
  store.close(s)
  out
}

// ---------------------------------------------------------------- login

pub fn login_registers_once_test() {
  let #(_, fake) = fresh("login")
  let #(port, inbox) = fake_openai([])
  let o = openai_settings(fake, port)
  let first = openai_auth.begin(o)
  let assert Ok(url) = uri.parse(first.url)
  assert url.path == "/api/accounts/authorize"
  let assert Some(q) = url.query
  let assert Ok(q) = uri.parse_query(q)
  let get = fn(k) { list.key_find(q, k) |> result_or("") }
  assert get("client_id") == "dynamic_agent_client"
  assert get("agent_name_hint") == "Golem"
  assert get("redirect_uri") == "http://127.0.0.1:1455/auth/callback"
  assert get("resource") == "https://api.openai.com/v1"
  assert get("code_challenge_method") == "S256"
  assert string.contains(get("scope"), "chatgpt.tokens.use.direct")
  assert string.contains(get("scope"), "offline_access")
  assert string.starts_with(get("ext_agent_host_id"), "urn:uuid:")
  let host = get("ext_agent_host_id")

  // Another request to the port (a favicon) is not the answer.
  let assert openai_auth.NotOurs =
    openai_auth.finish(o, first, [#("state", "other"), #("code", "c")])
  // A first login must bring back the app's own client id.
  let assert openai_auth.Answered(Error(e)) =
    openai_auth.finish(o, first, [#("state", first.state), #("code", "c")])
  assert string.contains(e, "did not register")
  let assert openai_auth.Answered(Error(e)) =
    openai_auth.finish(o, first, [
      #("state", first.state),
      #("error", "access_denied"),
    ])
  assert string.contains(e, "access_denied")
  let assert openai_auth.Answered(Ok(Nil)) =
    openai_auth.finish(o, first, [
      #("state", first.state),
      #("code", "the-code"),
      #("client_id", "oaiapp_abc"),
    ])

  // The code went to the token endpoint with the app's client id, the
  // verifier and the same redirect.
  let assert [exchange] = hits(inbox)
  let assert Ok(form) = uri.parse_query(exchange.body)
  let field = fn(k) { list.key_find(form, k) |> result_or("") }
  assert field("grant_type") == "authorization_code"
  assert field("client_id") == "oaiapp_abc"
  assert field("code") == "the-code"
  assert field("code_verifier") == first.verifier
  assert field("redirect_uri") == "http://127.0.0.1:1455/auth/callback"
  assert field("resource") == "https://api.openai.com/v1"

  // The token file is the user's only, and keeps the client id.
  let assert Ok(info) = simplifile.file_info(o.token_file)
  assert int.bitwise_and(info.mode, 0o077) == 0
  let assert Ok(t) = openai_auth.load(o)
  assert t.client_id == "oaiapp_abc"
  assert t.host_id == host
  assert t.refresh == "r-1"
  assert openai_auth.logged_in(o)

  // The next login uses the same app and host id, and does not register.
  let again = openai_auth.begin(o)
  assert string.contains(again.url, "client_id=oaiapp_abc")
  assert !string.contains(again.url, "agent_name_hint")
  assert string.contains(again.url, uri.percent_encode(host))
}

pub fn tokens_are_refreshed_and_replaced_test() {
  let #(_, fake) = fresh("refresh")
  let #(port, inbox) = fake_openai([])
  let o = openai_settings(fake, port)
  // A fresh access token is used as it is.
  logged_in(o, 4_000_000_000, "r-1")
  assert openai_auth.access_token(o) == Ok("a-0")
  assert hits(inbox) == []
  // An old one is refreshed, and the new refresh token replaces the old.
  logged_in(o, 0, "r-1")
  assert openai_auth.access_token(o) == Ok("a-2")
  let assert Ok(t) = openai_auth.load(o)
  assert t.refresh == "r-2"
  assert t.client_id == "oaiapp_test"
  let assert [refresh] = hits(inbox)
  assert string.contains(refresh.body, "grant_type=refresh_token")
  assert string.contains(refresh.body, "client_id=oaiapp_test")
  // Another error keeps the tokens.
  logged_in(o, 0, "busy")
  let assert Error(e) = openai_auth.access_token(o)
  assert string.contains(e, "temporarily_unavailable")
  assert openai_auth.logged_in(o)
  // A spent refresh token ends the login, but keeps the app's ids.
  logged_in(o, 0, "spent")
  let assert Error(e) = openai_auth.access_token(o)
  assert string.contains(e, "openai-login")
  assert string.contains(e, "invalid_grant")
  assert !openai_auth.logged_in(o)
  let assert Ok(t) = openai_auth.load(o)
  assert t.client_id == "oaiapp_test"
  assert t.host_id == "urn:uuid:test"
  // A token file others can read is refused.
  logged_in(o, 4_000_000_000, "r-1")
  let assert Ok(_) = simplifile.set_permissions_octal(o.token_file, 0o644)
  let assert Error(e) = openai_auth.access_token(o)
  assert string.contains(e, "chmod 600")
}

pub fn refreshes_never_overlap_test() {
  let #(_, fake) = fresh("overlap")
  let #(port, inbox) = fake_openai([])
  let o = openai_settings(fake, port)
  logged_in(o, 0, "r-1")
  // Ten runs need a token at once: one refresh, and all get the new token.
  let got = process.new_subject()
  list.each(list.repeat(Nil, 10), fn(_) {
    process.spawn(fn() { process.send(got, openai_auth.access_token(o)) })
  })
  let tokens =
    list.map(list.repeat(Nil, 10), fn(_) {
      let assert Ok(t) = process.receive(got, 10_000)
      t
    })
  assert list.all(tokens, fn(t) { t == Ok("a-2") })
  assert list.length(hits(inbox)) == 1
}

// ------------------------------------------------------- the agent loop

pub fn the_main_conversation_runs_on_openai_test() {
  let #(db, fake) = fresh("main")
  let #(port, inbox) =
    fake_openai([
      call_answer("c1", "test__read", "{\"what\":\"mail\"}"),
      call_answer(
        "c2",
        "file_write",
        "{\"path\":\"notes/a.txt\",\"text\":\"你好\"}",
      ),
      text_answer("寫好了。"),
      text_answer("第二次"),
    ])
  let o = openai_settings(fake, port)
  logged_in(o, 4_000_000_000, "r-1")
  let #(c, notices) =
    boot(db, settings(fake, o), [#("conversation", with_test_tools)])
  let _ = core.user_message(c, primitive.main, "查信，然後寫筆記")
  let #(streamed, result) = finished(notices)
  assert result == Ok("寫好了。")
  // The reply was shown while it was written.
  assert streamed == "寫好了。"
  // Claude Code was not used.
  assert simplifile.is_file(fake <> "/args-1.txt") == Ok(False)

  let assert [first, second, third] = responses(inbox)
  let assert Ok(body) = value.parse(first)
  assert value.field(body, "model") == Ok(value.String("gpt-test"))
  assert value.field(body, "store") == Ok(value.Bool(False))
  assert value.field(body, "stream") == Ok(value.Bool(True))
  assert value.field(body, "temperature") == Error(Nil)
  let assert Ok(value.String(instructions)) = value.field(body, "instructions")
  assert string.contains(instructions, "Golem")
  assert string.contains(first, "\"name\":\"test__read\"")
  assert string.contains(first, "\"name\":\"file_write\"")
  assert string.contains(first, "查信，然後寫筆記")
  // No system role: the instructions go in their own field.
  assert !string.contains(first, "\"role\":\"system\"")
  // Every request has the access token.
  assert list.all(hits(inbox), fn(h) { h.auth == "Bearer a-0" })
  // The tool's result went back, and the call before it, without its id.
  assert string.contains(second, "\"type\":\"function_call_output\"")
  assert string.contains(second, "Fake message")
  assert string.contains(second, "\"call_id\":\"c1\"")
  assert !string.contains(second, "fc_c1")
  assert string.contains(third, "wrote notes/a.txt")
  // The file tool wrote in the session's workspace.
  // The file tool wrote in the session's workspace, in the private folder.
  assert simplifile.read(
      fake <> "/work.openai/work/conversation/main/notes/a.txt",
    )
    == Ok("你好")
  assert simplifile.is_directory(fake <> "/work/conversation/main") == Ok(False)

  // The call went through the gate as a command of the run, and turned on
  // the labels.
  assert list.any(records(db, "AgentStep"), fn(r) {
    string.contains(r.data, "\"backend\":\"OpenAi\"")
    && string.contains(r.data, "\"model\":\"gpt-test\"")
  })
  assert list.any(records(db, "AgentStep"), fn(r) {
    string.contains(r.data, "\"kind\":\"labels\"")
    && string.contains(r.data, "\"by\":\"test.read\"")
  })
  assert list.any(records(db, "GateDecided"), fn(r) {
    r.command
    |> option.map(string.ends_with(_, "/conversation/0/tool/1"))
    == Some(True)
  })

  // The next turn continues the session: the earlier items are sent again.
  let _ = core.user_message(c, primitive.main, "再一次")
  let #(_, result) = finished(notices)
  assert result == Ok("第二次")
  let assert [_, _, _, fourth] = responses(inbox)
  assert string.contains(fourth, "查信，然後寫筆記")
  assert string.contains(fourth, "寫好了。")
  assert string.contains(fourth, "再一次")
  core.stop(c)

  // One session file is left, and only the core's user can open the folder.
  let assert Ok(s) = store.open(db)
  let assert Ok(session) = store.session(s, "conversation/main")
  store.close(s)
  assert string.starts_with(session.backend_session, "openai-")
  let assert Ok(left) =
    simplifile.read_directory(fake <> "/work.openai/sessions")
  assert left == [session.backend_session <> ".json"]
  let assert Ok(info) = simplifile.file_info(fake <> "/work.openai")
  assert int.bitwise_and(info.mode, 0o077) == 0
}

pub fn a_lost_session_is_built_again_test() {
  let #(db, fake) = fresh("lost")
  let #(port, inbox) = fake_openai([text_answer("一"), text_answer("二")])
  let o = openai_settings(fake, port)
  logged_in(o, 4_000_000_000, "r-1")
  let #(c, notices) = boot(db, settings(fake, o), [#("conversation", as_is)])
  let _ = core.user_message(c, primitive.main, "第一句")
  let assert #(_, Ok("一")) = finished(notices)
  // The session file is gone: the next run builds the context from the log.
  let assert Ok(_) = simplifile.delete(fake <> "/work.openai/sessions")
  let _ = core.user_message(c, primitive.main, "第二句")
  let assert #(_, Ok("二")) = finished(notices)
  let assert [_, second] = responses(inbox)
  assert string.contains(second, "<history")
  assert string.contains(second, "第一句")
  core.stop(c)
}

pub fn without_the_login_claude_code_is_used_test() {
  let #(db, fake) = fresh("no-login")
  let #(port, inbox) = fake_openai([])
  let o = openai_settings(fake, port)
  let #(c, notices) = boot(db, settings(fake, o), [#("conversation", as_is)])
  let _ = core.user_message(c, primitive.main, "hi")
  let assert #(_, Ok(_)) = finished(notices)
  core.stop(c)
  assert simplifile.is_file(fake <> "/args-1.txt") == Ok(True)
  assert hits(inbox) == []
}

pub fn an_error_from_openai_is_told_test() {
  let #(db, fake) = fresh("limit")
  let #(port, _) =
    fake_openai([
      #(
        429,
        "{\"error\":{\"code\":\"subscription_sharing_usage_limit_exceeded\",\"message\":\"limit\"}}",
      ),
      #(200, sse([json.object([#("type", json.string("response.created"))])])),
      #(
        200,
        sse([
          json.object([
            #("type", json.string("error")),
            #("code", json.string("subscription_sharing_usage_limit_exceeded")),
            #("message", json.string("limit")),
          ]),
        ]),
      ),
    ])
  let o = openai_settings(fake, port)
  logged_in(o, 4_000_000_000, "r-1")
  let #(c, notices) = boot(db, settings(fake, o), [#("conversation", as_is)])
  let _ = core.user_message(c, primitive.main, "hi")
  let assert #(_, Error(e)) = finished(notices)
  assert string.contains(e, "429")
  assert string.contains(e, "chatgpt.com/settings/usage")
  // A stream that ends without response.completed is a failure.
  let _ = core.user_message(c, primitive.main, "again")
  let assert #(_, Error(e)) = finished(notices)
  assert string.contains(e, "ended before it was complete")
  // An error event in the stream is explained too.
  let _ = core.user_message(c, primitive.main, "again")
  let assert #(_, Error(e)) = finished(notices)
  assert string.contains(e, "chatgpt.com/settings/usage")
  core.stop(c)
}

// ----------------------------------------------------------------- Infer

pub fn infer_with_api_test() {
  let #(db, fake) = fresh("infer")
  let #(port, inbox) = fake_openai([text_answer("{\"answer\":\"四\"}")])
  let o = openai_settings(fake, port)
  logged_in(o, 4_000_000_000, "r-1")
  let #(c, notices) = boot(db, settings(fake, o), [#("echo", as_is)])
  let _ = core.user_message(c, primitive.main, "/infer-api gpt-mini 2+2?")
  let assert core.Told(text:, ..) =
    wait_for(notices, fn(n) {
      case n {
        core.Told(text:, ..) -> string.contains(text, "完成")
        _ -> False
      }
    })
  assert string.contains(text, "四")
  let assert [body] = responses(inbox)
  // The plugin's model, the output schema, and no tools.
  assert string.contains(body, "\"model\":\"gpt-mini\"")
  assert string.contains(body, "\"type\":\"json_schema\"")
  assert !string.contains(body, "\"tools\"")
  core.stop(c)
}

pub fn the_cores_own_infer_uses_openai_test() {
  let #(_, fake) = fresh("own-infer")
  let #(port, inbox) =
    fake_openai([text_answer("ok"), text_answer("{\"picked\":[\"a\"]}")])
  let o = openai_settings(fake, port)
  let backend = settings(fake, o).backend
  // Not logged in: claude -p.
  let assert Ok(_) = agent.infer(backend, "sys", "hi", None)
  assert simplifile.is_file(fake <> "/args-1.txt") == Ok(True)
  // Logged in: OpenAI.
  logged_in(o, 4_000_000_000, "r-1")
  let assert Ok(claude.Final(text: "ok", structured: None, ..)) =
    agent.infer(backend, "sys", "hi", None)
  // With a schema, the answer is also in `structured`, where the core's
  // own callers (the reviewers, picking memory) read it.
  let schema = value.Object([#("type", value.String("object"))])
  let assert Ok(claude.Final(structured: Some(answer), ..)) =
    agent.infer(backend, "sys", "hi", Some(schema))
  assert value.field(answer, "picked") == Ok(value.Array([value.String("a")]))
  let assert [_, _] = responses(inbox)
  // A plugin's ClaudeCli Infer stays on claude -p.
  let assert Ok(_) = agent.infer_claude(backend, "sys", "hi", None)
  assert simplifile.is_file(fake <> "/args-2.txt") == Ok(True)
}

pub fn infer_without_the_login_fails_test() {
  let #(_, fake) = fresh("no-token")
  let #(port, inbox) = fake_openai([])
  let o = openai_settings(fake, port)
  let assert Error(e) = openai.infer(o, "m", "s", "p", None, 1000)
  assert string.contains(e, "not logged in")
  assert hits(inbox) == []
}

// ------------------------------------------------------------ file tools

pub fn file_tools_stay_in_the_workspace_test() {
  let #(_, fake) = fresh("files")
  let root = fake <> "/ws"
  let assert Ok(_) = simplifile.create_directory_all(root)
  let assert Ok(_) = simplifile.write(fake <> "/secret.txt", "secret")
  let args = fn(pairs: List(#(String, String))) {
    value.Object(list.map(pairs, fn(p) { #(p.0, value.String(p.1)) }))
  }
  let write = fn(path, text) {
    files.call(root, "file_write", args([#("path", path), #("text", text)]))
  }
  let read = fn(path) { files.call(root, "file_read", args([#("path", path)])) }

  let assert Ok(_) = write("src/lib.rs", "fn main() {}")
  assert read("src/lib.rs") == Ok("fn main() {}")
  assert read("./src//lib.rs") == Ok("fn main() {}")
  let assert Ok(listed) = files.call(root, "file_list", args([#("path", ".")]))
  assert listed == "src/"

  // Out of the workspace.
  let assert Error(_) = read("../secret.txt")
  let assert Error(_) = read(fake <> "/secret.txt")
  let assert Error(_) = write("../x.txt", "x")
  let assert Error(_) = write("a/../../x.txt", "x")
  // Links are not followed, as a folder or as the file.
  let assert Ok(_) = simplifile.create_symlink(fake, root <> "/up")
  let assert Error(_) = read("up/secret.txt")
  let assert Error(_) = write("up/new.txt", "x")
  assert simplifile.is_file(fake <> "/new.txt") == Ok(False)
  let assert Ok(_) =
    simplifile.create_symlink(fake <> "/secret.txt", root <> "/s.txt")
  let assert Error(_) = read("s.txt")
  let assert Error(_) = write("s.txt", "changed")
  assert simplifile.read(fake <> "/secret.txt") == Ok("secret")
  // A hard link to another file is not read.
  let assert Ok(_) =
    simplifile.create_link(fake <> "/secret.txt", root <> "/h.txt")
  let assert Error(e) = read("h.txt")
  assert string.contains(e, "hard links")
  // A workspace that is itself a link is refused.
  let assert Ok(_) = simplifile.create_symlink(fake, fake <> "/ws-link")
  let assert Error(_) =
    files.call(fake <> "/ws-link", "file_read", args([#("path", "secret.txt")]))
  let assert Ok(listed) = files.call(root, "file_list", args([#("path", ".")]))
  assert string.contains(listed, "up (link, not followed)")
}
