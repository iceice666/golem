//// Step 3 of the spec: the tool server, the gate, cards and push.
//// The backend is `test/fake_claude.sh`; no test calls a real model.
//// Build the plugins first:
////     cargo build --release --target wasm32-unknown-unknown

import gleam/bit_array
import gleam/bytes_tree
import gleam/erlang/process.{type Subject}
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/httpc
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/uri
import golem
import golem/cards
import golem/config
import golem/core.{type Notice}
import golem/gate
import golem/http as golem_http
import golem/manifest
import golem/primitive
import golem/store
import golem/toolserver
import golem/value
import golem/view_page
import mist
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
  let db = "build/tools-" <> name <> ".db"
  let assert Ok(here) = simplifile.current_directory()
  let fake = here <> "/build/tools-" <> name <> "-fake"
  let _ = simplifile.delete(db)
  let _ = simplifile.delete(db <> "-wal")
  let _ = simplifile.delete(db <> "-shm")
  let _ = simplifile.delete(fake)
  let assert Ok(_) = simplifile.create_directory_all(fake)
  #(db, fake)
}

/// `edit` changes a plugin's declaration before it is installed.
fn boot(
  db: String,
  fake: String,
  settings: config.Config,
  plugins: List(#(String, fn(String) -> String)),
) -> Env {
  let assert Ok(c) = core.start_with(db, settings)
  let notices = process.new_subject()
  core.listen(c, notices)
  list.each(plugins, fn(p) {
    let assert Ok(#(text, bytes)) = golem.read_plugin("../plugins/" <> p.0)
    let assert Ok(_) = core.install(c, p.1(text), bytes, "test")
  })
  Env(c, notices, db, fake)
}

fn as_is(text: String) -> String {
  text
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

fn start(name: String, plugins: List(#(String, fn(String) -> String))) -> Env {
  let #(db, fake) = fresh(name)
  boot(db, fake, settings(fake), plugins)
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

fn card_waiting(notices: Subject(Notice)) -> #(cards.Card, String) {
  let assert core.CardWaiting(card:, hash:) =
    wait_for(notices, fn(n) {
      case n {
        core.CardWaiting(..) -> True
        _ -> False
      }
    })
  #(card, hash)
}

fn told(notices: Subject(Notice)) -> String {
  let assert core.Told(text:, ..) =
    wait_for(notices, fn(n) {
      case n {
        core.Told(..) -> True
        _ -> False
      }
    })
  text
}

fn read(path: String) -> String {
  let assert Ok(text) = simplifile.read(path)
  text
}

fn records(db: String, kind: String) -> List(store.Record) {
  let assert Ok(s) = store.open(db)
  let out = store.records_of_kind(s, kind)
  store.close(s)
  out
}

// ------------------------------------------------------------ tool server

pub fn a_run_calls_a_plugin_tool_test() {
  let env =
    start("plugin-tool", [#("conversation", as_is), #("homework", as_is)])
  let _ =
    core.user_message(
      env.c,
      primitive.main,
      "TOOLS CALL homework__add title=lab-report",
    )
  let assert core.RunFinished(result: Ok(_), ..) = finished(env.notices)

  // The run sees every plugin tool (all_plugin_tools), and no core tool:
  // the conversation plugin declares none.
  let listed = read(env.fake <> "/tools-1.txt")
  assert string.contains(listed, "\"name\":\"homework__add\"")
  assert !string.contains(listed, "test__")
  assert string.contains(listed, "\"required\":[\"title\"]")
  // The call became a ToolCalled event to homework, and its Reply came back.
  let answer = read(env.fake <> "/call-1-1.txt")
  assert string.contains(answer, "\"isError\":false")
  assert string.contains(answer, "{\\\"ok\\\":true}")
  assert list.any(records(env.db, "EventReceived"), fn(r) {
    string.contains(r.data, "\"ToolCalled\"")
    && string.contains(r.data, "/conversation/0/tool/1")
  })

  // The token stops working when the run ends.
  let args = read(env.fake <> "/args-1.txt")
  let assert [_, after_url] = string.split(args, "\"url\":\"")
  let assert [url, ..] = string.split(after_url, "\"")
  let assert [_, after_token] = string.split(args, "Bearer ")
  let assert [token, ..] = string.split(after_token, "\"")
  let assert Ok(req) = request.to(url)
  let req =
    req
    |> request.set_method(http.Post)
    |> request.set_header("authorization", "Bearer " <> token)
    |> request.set_header("content-type", "application/json")
    |> request.set_body(
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}",
    )
  let assert Ok(resp) = httpc.send(req)
  assert string.contains(resp.body, "this run has ended")
  core.stop(env.c)
}

pub fn a_read_tool_turns_on_labels_test() {
  let env = start("labels", [#("conversation", with_test_tools)])
  let _ = core.user_message(env.c, primitive.main, "CALL test__read what=mail")
  let assert core.RunFinished(result: Ok(_), ..) = finished(env.notices)
  assert string.contains(read(env.fake <> "/call-1-1.txt"), "Fake message")
  core.stop(env.c)
  // test.read opens both labels; the step that did it is in the log, and the
  // session keeps the labels for the next run.
  assert list.any(records(env.db, "AgentStep"), fn(r) {
    string.contains(r.data, "\"kind\":\"labels\"")
    && string.contains(r.data, "\"untrusted\":true")
    && string.contains(r.data, "\"by\":\"test.read\"")
  })
  let assert Ok(s) = store.open(env.db)
  let assert Ok(session) = store.session(s, "conversation/main")
  store.close(s)
  assert session.untrusted
}

pub fn an_external_tool_waits_for_approval_test() {
  let env = start("approve", [#("conversation", with_test_tools)])
  let _ =
    core.user_message(
      env.c,
      primitive.main,
      "CALL test__send to=bob@example.com text=hi",
    )
  let #(card, hash) = card_waiting(env.notices)
  // The call returns at once, and the run ends.
  let assert core.RunFinished(result: Ok(_), ..) = finished(env.notices)
  assert string.contains(read(env.fake <> "/call-1-1.txt"), "Not done yet")
  assert card.kind == cards.Approve
  assert card.choices == [cards.approve, cards.refuse]
  // The address is in what the user typed.
  let shown = cards.to_text(card, hash)
  assert string.contains(shown, "to = \"bob@example.com\"（你打的）")

  // An answer must carry the hash of the card the user saw.
  let assert Error(_) = core.answer(env.c, card.id, cards.approve, "nope")
  let assert Error(_) = core.answer(env.c, card.id, "maybe", hash)
  let assert Ok(Nil) = core.answer(env.c, card.id, cards.approve, hash)
  let assert Error(_) = core.answer(env.c, card.id, cards.approve, hash)

  // The tool ran, and its result went to the conversation plugin, which
  // continued the same session with it.
  let assert core.RunFinished(result: Ok(_), ..) = finished(env.notices)
  let args = read(env.fake <> "/args-2.txt")
  assert string.contains(args, "--resume\n")
  let prompt = read(env.fake <> "/prompt-2.txt")
  assert string.contains(prompt, "bob@example.com")
  assert string.contains(prompt, "sent")
  core.stop(env.c)

  let decided =
    records(env.db, "GateDecided")
    |> list.filter(fn(r) { r.command == Some(card.id) })
  let assert [asked, approved] = decided
  assert string.contains(asked.data, "\"rule\":2")
  assert string.contains(asked.data, "\"result\":\"ask\"")
  assert string.contains(approved.data, "\"choice\":\"批准\"")
  assert string.contains(approved.data, "\"card\":\"" <> hash <> "\"")
}

pub fn a_refused_tool_tells_the_assistant_test() {
  let env = start("refuse", [#("conversation", with_test_tools)])
  let _ =
    core.user_message(env.c, primitive.main, "CALL test__send to=x text=y")
  let #(card, hash) = card_waiting(env.notices)
  let assert core.RunFinished(..) = finished(env.notices)
  let assert Ok(Nil) = core.answer(env.c, card.id, cards.refuse, hash)
  let assert core.RunFinished(..) = finished(env.notices)
  assert string.contains(
    read(env.fake <> "/prompt-2.txt"),
    "not done: the user said 拒絕",
  )
  core.stop(env.c)
}

pub fn sources_on_the_card_test() {
  let shown =
    cards.approval(
      "1/p/0",
      "p",
      "test.send",
      "External",
      2,
      value.Object([#("to", value.String("eve@example.com"))]),
      ["to"],
      ["send it to bob@example.com"],
      [],
      True,
    )
  assert cards.to_text(shown, "h")
    |> string.contains("to = \"eve@example.com\"（來源不明）")
  assert string.contains(shown.body, "不可信")
}

// ---------------------------------------------------- AskUser and UseTool

pub fn ask_user_test() {
  let env = start("ask", [#("echo", as_is)])
  let _ = core.user_message(env.c, primitive.main, "/ask 要買牛奶嗎？")
  let #(card, hash) = card_waiting(env.notices)
  assert card.kind == cards.Ask
  assert card.title == "要買牛奶嗎？"
  assert card.choices == ["好", "不要"]
  let assert [#(open, _)] = core.open_cards(env.c)
  assert open.id == card.id
  let assert Ok(Nil) = core.answer(env.c, card.id, "不要", hash)
  assert told(env.notices) == "卡片 " <> card.id <> " 的回答：不要"
  assert core.open_cards(env.c) == []
  core.stop(env.c)
  assert list.any(records(env.db, "EventReceived"), fn(r) {
    string.contains(r.data, "\"UserAction\"")
  })
}

pub fn a_plugins_external_tool_asks_test() {
  let env = start("plugin-external", [#("echo", as_is)])
  let _ = core.user_message(env.c, primitive.main, "/send bob hello")
  let #(card, hash) = card_waiting(env.notices)
  assert card.kind == cards.Approve
  let assert Ok(Nil) = core.answer(env.c, card.id, cards.approve, hash)
  let text = told(env.notices)
  assert string.contains(text, "完成")
  assert string.contains(text, "\"sent\":true")
  core.stop(env.c)
}

pub fn test_tools_are_off_by_default_test() {
  let assert Ok(m) =
    manifest.parse("name = \"p\"\n[uses]\ntools = [\"test.send\"]\n")
  let use_tool = primitive.UseTool("test.send", value.Object([]))
  let assert gate.Verdict(1, gate.Deny(_)) =
    gate.decide(m, use_tool, gate.NoRun, False)
  let assert gate.Verdict(2, gate.Ask) =
    gate.decide(m, use_tool, gate.NoRun, True)
  // A tool of a later step is refused before anyone is asked.
  let assert Ok(m) =
    manifest.parse("name = \"p\"\n[uses]\ntools = [\"gmail.send\"]\n")
  let assert gate.Verdict(1, gate.Deny(reason)) =
    gate.decide(
      m,
      primitive.UseTool("gmail.send", value.Null),
      gate.NoRun,
      True,
    )
  assert string.contains(reason, "step 9")
}

// -------------------------------------------- proactive messages and push

pub fn proactive_messages_over_the_limit_wait_test() {
  let #(db, fake) = fresh("held")
  let env =
    boot(db, fake, config.Config(..settings(fake), proactive_per_day: 1), [
      #("echo", as_is),
    ])
  let _ =
    core.user_message(env.c, primitive.main, "/timer 2000-01-01T00:00:00Z")
  // The timer is in the past, so it fires now: the first one of the day.
  let first =
    wait_for(env.notices, fn(n) {
      case n {
        core.Told(origin: primitive.FromSystem, ..) -> True
        _ -> False
      }
    })
  let assert core.Told(..) = first
  let _ =
    core.user_message(env.c, primitive.main, "/timer 2000-01-01T00:00:01Z")
  // The second is over the limit: no notice now.
  process.sleep(500)
  let assert Error(Nil) =
    drain_for(env.notices, fn(n) {
      case n {
        core.Told(origin: primitive.FromSystem, ..) -> True
        _ -> False
      }
    })
  // Looking does not clear it (the cards page only looks).
  let assert [#(_, _, held_text)] = core.held(env.c)
  assert string.contains(held_text, "計時器")
  let assert [_] = core.held(env.c)
  // The user opens the conversation by writing in it, and it shows.
  let _ = core.user_message(env.c, primitive.main, "hi")
  let assert core.Told(text:, origin: primitive.FromSystem, ..) =
    wait_for(env.notices, fn(n) {
      case n {
        core.Told(origin: primitive.FromSystem, ..) -> True
        _ -> False
      }
    })
  assert string.contains(text, "計時器「echo」到了")
  assert core.take_held(env.c) == []
  core.stop(env.c)
}

/// The first notice that `pick` accepts among those already here.
fn drain_for(notices: Subject(Notice), pick: fn(Notice) -> Bool) {
  case process.receive(notices, 0) {
    Ok(n) ->
      case pick(n) {
        True -> Ok(n)
        False -> drain_for(notices, pick)
      }
    Error(Nil) -> Error(Nil)
  }
}

pub fn push_sends_one_line_test() {
  // A stand-in for ntfy that hands each request to the test.
  let got = process.new_subject()
  let port = process.new_subject()
  let assert Ok(_) =
    mist.new(fn(req) {
      let assert Ok(req) = mist.read_body(req, 10_000)
      let assert Ok(body) = bit_array.to_string(req.body)
      process.send(got, #(
        request.get_header(req, "authorization"),
        req.path,
        body,
      ))
      response.new(200) |> response.set_body(mist.Bytes(bytes_tree.new()))
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(p, _, _) { process.send(port, p) })
    |> mist.start
  let assert Ok(port) = process.receive(port, 5000)
  let #(db, fake) = fresh("push")
  let push =
    config.Push(
      url: "http://127.0.0.1:" <> string.inspect(port) <> "/golem-test",
      token: "tk_secret",
      click: "",
    )
  let env =
    boot(db, fake, config.Config(..settings(fake), push: Some(push)), [
      #("echo", as_is),
    ])
  let _ = core.user_message(env.c, primitive.main, "/ask 要買牛奶嗎？\n第二行")
  let assert Ok(#(auth, path, body)) = process.receive(got, 5000)
  assert auth == Ok("Bearer tk_secret")
  assert path == "/golem-test"
  assert body == "echo：要買牛奶嗎？"
  core.stop(env.c)
}

// ---------------------------------------------------------------- restart

pub fn an_external_tool_cut_off_by_a_restart_gets_a_card_test() {
  let #(db, fake) = fresh("unsure")
  let env = boot(db, fake, settings(fake), [#("echo", as_is)])
  core.stop(env.c)
  // As if the core stopped while test.send ran: the user had approved it,
  // so it has an answered approve card under its id.
  let assert Ok(s) = store.open(db)
  let send =
    primitive.UseTool("test.send", value.Object([#("to", value.String("bob"))]))
  store.add_command(s, store.QueuedCommand("1/echo/0", "echo", 1, send))
  store.set_status(s, "1/echo/0", store.Allowed)
  let approve =
    cards.approval(
      "1/echo/0",
      "echo",
      "test.send",
      "External",
      2,
      value.Object([#("to", value.String("bob"))]),
      ["to"],
      [],
      [],
      False,
    )
  store.put_card(s, cards.to_stored(approve))
  store.answer_card(s, "1/echo/0", cards.approve)
  store.close(s)
  let env = boot(db, fake, settings(fake), [])
  let assert [#(card, _)] = core.open_cards(env.c)
  assert card.id == "1/echo/0#unsure-1"
  assert card.kind == cards.Unsure
  assert card.choices == [cards.redo, cards.skip]
  core.stop(env.c)
  // The user said redo, and the core stopped again before the redo ended:
  // the old answer does not count for this new uncertainty.
  let assert Ok(s) = store.open(db)
  store.answer_card(s, "1/echo/0#unsure-1", cards.redo)
  store.set_status(s, "1/echo/0", store.Uncertain)
  store.close(s)
  let env = boot(db, fake, settings(fake), [])
  let assert [#(card, hash)] = core.open_cards(env.c)
  assert card.id == "1/echo/0#unsure-2"
  let assert Ok(s) = store.open(db)
  assert store.command_status(s, "1/echo/0") == Ok("uncertain")
  store.close(s)
  let assert Ok(Nil) = core.answer(env.c, card.id, cards.skip, hash)
  assert core.open_cards(env.c) == []
  core.stop(env.c)
  let assert Ok(s) = store.open(db)
  assert store.command_status(s, "1/echo/0") == Ok("done")
  store.close(s)
}

pub fn a_restart_finishes_what_waited_for_the_user_test() {
  let #(db, fake) = fresh("asked")
  let env = boot(db, fake, settings(fake), [#("echo", as_is)])
  core.stop(env.c)
  let assert Ok(s) = store.open(db)
  // An AskUser whose card was never saved.
  let ask = primitive.AskUser(primitive.Card("要嗎？", "", ["好", "不要"]))
  store.add_command(s, store.QueuedCommand("1/echo/0", "echo", 1, ask))
  store.set_status(s, "1/echo/0", store.Asked)
  // A test.send whose approval was saved, but not acted on.
  let send =
    primitive.UseTool(
      "test.send",
      value.Object([#("to", value.String("bob")), #("text", value.String("x"))]),
    )
  store.add_command(s, store.QueuedCommand("2/echo/0", "echo", 2, send))
  store.set_status(s, "2/echo/0", store.Asked)
  store.put_card(
    s,
    cards.to_stored(cards.approval(
      "2/echo/0",
      "echo",
      "test.send",
      "External",
      2,
      value.Null,
      [],
      [],
      [],
      False,
    )),
  )
  store.answer_card(s, "2/echo/0", cards.refuse)
  store.close(s)
  let env = boot(db, fake, settings(fake), [])
  let assert [#(card, _)] = core.open_cards(env.c)
  assert card.id == "1/echo/0"
  assert card.kind == cards.Ask
  core.stop(env.c)
  let assert Ok(s) = store.open(db)
  assert store.command_status(s, "2/echo/0") == Ok("done")
  store.close(s)
}

pub fn a_value_counts_as_typed_only_as_a_whole_word_test() {
  let typed = ["請寄給 bob@example.com。謝謝", "x"]
  assert cards.source_of("bob@example.com", typed, []) == cards.YouTyped
  assert cards.source_of("bob@example.co", typed, []) == cards.Unknown
  assert cards.source_of("b", typed, []) == cards.Unknown
  assert cards.source_of("x", typed, []) == cards.YouTyped
  // An address the user confirmed in memory says so; one they typed
  // still counts as typed.
  assert cards.source_of("Wang@Example.edu", typed, ["wang@example.edu"])
    == cards.InMemory
  assert cards.source_of("bob@example.com", typed, ["bob@example.com"])
    == cards.YouTyped
  assert cards.source_of("eve@example.com", typed, ["wang@example.edu"])
    == cards.Unknown
  // A value cannot draw a line of its own on the card.
  let card =
    cards.approval(
      "1/p/0",
      "p",
      "test.send",
      "External",
      2,
      value.Object([#("to", value.String("eve\nto = bob（你打的）"))]),
      ["to"],
      [],
      [],
      False,
    )
  let shown = cards.to_text(card, "h")
  assert !string.contains(shown, "\n  to = bob")
  assert string.contains(shown, "to = \"eve\\nto = bob（你打的）\"（來源不明）")
}

// ------------------------------------------------------------------- MCP

pub fn tool_server_protocol_test() {
  let handler =
    toolserver.Handler(
      list: fn(key, token) {
        case key, token {
          "k", "t" ->
            Ok([toolserver.Listed("a__b", "does b", value.Object([]))])
          _, _ -> Error("refused")
        }
      },
      call: fn(_, _, name, args) {
        case name {
          "a__b" -> Ok(args)
          _ -> Error("no tool")
        }
      },
    )
  let post = fn(path, token, body) {
    request.new()
    |> request.set_method(http.Post)
    |> request.set_path(path)
    |> request.set_header("authorization", "Bearer " <> token)
    |> request.set_body(bit_array.from_string(body))
    |> toolserver.handle(handler, _)
  }
  let init =
    post(
      "/mcp/k",
      "t",
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\"}}",
    )
  assert string.contains(init.body, "\"protocolVersion\":\"2025-11-25\"")
  let bad =
    post(
      "/mcp/k",
      "wrong",
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}",
    )
  assert string.contains(bad.body, "refused")
  let note =
    post(
      "/mcp/k",
      "t",
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
    )
  assert note.status == 202
  let call =
    post(
      "/mcp/k",
      "t",
      "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"method\":\"tools/call\",\"params\":{\"name\":\"a__b\",\"arguments\":{\"n\":1}}}",
    )
  assert string.contains(call.body, "\"id\":\"x\"")
  assert string.contains(call.body, "{\\\"n\\\":1}")
  let unknown =
    post(
      "/mcp/k",
      "t",
      "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"server/discover\"}",
    )
  assert string.contains(unknown.body, "-32601")
  let get =
    request.new()
    |> request.set_path("/mcp/k")
    |> request.set_body(<<>>)
    |> toolserver.handle(handler, _)
  assert get.status == 405
  // A page that rebound its own name to 127.0.0.1 sends that name.
  let rebound =
    request.new()
    |> request.set_method(http.Post)
    |> request.set_host("evil.example")
    |> request.set_path("/mcp/k")
    |> request.set_body(bit_array.from_string("{}"))
    |> toolserver.handle(handler, _)
  assert rebound.status == 403
}

// ------------------------------------------------------------- the page

pub fn cards_page_test() {
  let env = start("page", [#("echo", as_is)])
  let _ = core.user_message(env.c, primitive.main, "/ask <b>bold</b>?")
  let _ = card_waiting(env.notices)
  let token = "a-token-of-twenty-chars"
  let call = fn(method, path, headers, body) {
    request.new()
    |> request.set_method(method)
    |> request.set_path(path)
    |> list.fold(headers, _, fn(req, h: #(String, String)) {
      request.set_header(req, h.0, h.1)
    })
    |> request.set_body(bit_array.from_string(body))
    |> golem_http.handle(env.c, token, _)
  }
  // Without the cookie, the page asks for the token.
  let page = call(http.Get, "/", [], "")
  assert string.contains(page.body, "name=token")
  assert !string.contains(page.body, "bold")
  let assert Ok(csp) = response.get_header(page, "content-security-policy")
  assert string.contains(csp, "default-src 'none'")
  // A wrong token, then the right one.
  assert call(http.Post, "/login", [], "token=nope").status == 401
  let login = call(http.Post, "/login", [], "token=" <> token)
  assert login.status == 303
  let assert Ok(cookie) = response.get_header(login, "set-cookie")
  assert string.contains(cookie, "HttpOnly")
  assert string.contains(cookie, "SameSite=Strict")
  assert !string.contains(cookie, token)
  let assert [pair, ..] = string.split(cookie, ";")
  let with_cookie = [#("cookie", pair)]
  // The card's text is escaped.
  let page = call(http.Get, "/", with_cookie, "")
  assert string.contains(page.body, "&lt;b&gt;bold&lt;/b&gt;?")
  assert !string.contains(page.body, "<b>bold")
  let assert [#(card, hash)] = core.open_cards(env.c)
  let form = "card=" <> card.id <> "&choice=" <> "%E5%A5%BD" <> "&hash=" <> hash
  // From another site: refused, even with the cookie.
  let evil =
    call(
      http.Post,
      "/answer",
      [
        #("origin", "https://evil.example"),
        #("host", "127.0.0.1:8740"),
        ..with_cookie
      ],
      form,
    )
  assert evil.status == 403
  assert call(http.Post, "/answer", [], form).status == 401
  let wrong =
    call(
      http.Post,
      "/answer",
      with_cookie,
      "card=" <> card.id <> "&choice=%E5%A5%BD&hash=x",
    )
  assert wrong.status == 409
  let ok =
    call(
      http.Post,
      "/answer",
      [
        #("origin", "http://127.0.0.1:8740"),
        #("host", "127.0.0.1:8740"),
        ..with_cookie
      ],
      form,
    )
  assert ok.status == 303
  assert told(env.notices) == "卡片 " <> card.id <> " 的回答：好"
  core.stop(env.c)
}

pub fn views_page_test() {
  let env = start("views", [#("echo", as_is), #("homework", as_is)])
  let token = "a-token-of-twenty-chars"
  let call = fn(method, path, headers, body) {
    request.new()
    |> request.set_method(method)
    |> request.set_path(path)
    |> list.fold(headers, _, fn(req, h: #(String, String)) {
      request.set_header(req, h.0, h.1)
    })
    |> request.set_body(bit_array.from_string(body))
    |> golem_http.handle(env.c, token, _)
  }
  let login = call(http.Post, "/login", [], "token=" <> token)
  let assert Ok(cookie) = response.get_header(login, "set-cookie")
  let assert [pair, ..] = string.split(cookie, ";")
  let me = [#("cookie", pair)]
  let act = fn(plugin, action, v) {
    call(
      http.Post,
      "/view/" <> plugin <> "/act",
      me,
      uri.query_to_string([#("action", action), #("value", v)]),
    )
  }

  // Logged out: nothing.
  assert call(http.Get, "/views", [], "").status == 401
  assert call(http.Get, "/view/homework/frame", [], "").status == 401
  assert call(http.Post, "/view/homework/act", [], "action=add&value=1").status
    == 401

  let list_page = call(http.Get, "/views", me, "")
  assert string.contains(list_page.body, "href=\"/view/homework\"")
  assert !string.contains(list_page.body, "/view/echo")
  assert call(http.Get, "/view/nobody", me, "").status == 404
  assert call(http.Get, "/view/echo", me, "").status == 404

  // The outer page: a sandboxed iframe, and one script with a fresh nonce.
  let outer = call(http.Get, "/view/homework", me, "")
  assert outer.status == 200
  assert string.contains(
    outer.body,
    "sandbox=\"allow-same-origin allow-forms\"",
  )
  assert !string.contains(outer.body, "allow-scripts")
  let assert Ok(csp) = response.get_header(outer, "content-security-policy")
  let assert [_, rest] = string.split(csp, "script-src 'nonce-")
  let assert [nonce, ..] = string.split(rest, "'")
  assert string.contains(outer.body, "<script nonce=\"" <> nonce <> "\">")
  assert string.contains(csp, "frame-ancestors 'none'")
  let again = call(http.Get, "/view/homework", me, "")
  assert again.body != outer.body

  // The view: added by a form, escaped by the plugin.
  let added = act("homework", "add", "{\"title\":\"<b>報告</b>\"}")
  assert added.status == 200
  assert string.contains(added.body, "\"ran\":true")
  let frame = call(http.Get, "/view/homework/frame", me, "")
  assert string.contains(frame.body, "&lt;b&gt;報告&lt;/b&gt;")
  assert string.contains(frame.body, "data-action=\"done\"")
  let assert Ok(fcsp) = response.get_header(frame, "content-security-policy")
  assert string.starts_with(fcsp, "sandbox allow-same-origin allow-forms;")
  assert string.contains(fcsp, "form-action 'none'")
  assert string.contains(fcsp, "frame-ancestors 'self'")
  assert !string.contains(fcsp, "script-src")

  // A button: done with the first item.
  // A stale position (another title there) does nothing.
  assert act("homework", "done", "{\"index\":0,\"title\":\"x\"}").status == 200
  let frame = call(http.Get, "/view/homework/frame", me, "")
  assert string.contains(frame.body, "報告")
  assert act("homework", "done", "{\"index\":0,\"title\":\"<b>報告</b>\"}").status
    == 200
  let frame = call(http.Get, "/view/homework/frame", me, "")
  assert !string.contains(frame.body, "報告")

  // Refused: not JSON, no action, a plugin that is not loaded, another site.
  assert act("homework", "add", "not json").status == 400
  assert act("homework", "", "null").status == 409
  assert act("homework", string.repeat("a", 101), "null").status == 409
  assert act("nobody", "add", "null").status == 404
  assert act("echo", "x", "null").status == 404
  assert call(http.Get, "/view/nobody/frame", me, "").status == 404
  // Opened on its own (not in its page's iframe): refused.
  let alone =
    call(
      http.Get,
      "/view/homework/frame",
      [#("sec-fetch-dest", "document"), ..me],
      "",
    )
  assert alone.status == 403
  let framed =
    call(
      http.Get,
      "/view/homework/frame",
      [#("sec-fetch-dest", "iframe"), ..me],
      "",
    )
  assert framed.status == 200
  let evil =
    call(
      http.Post,
      "/view/homework/act",
      [#("origin", "https://evil.example"), #("host", "127.0.0.1:8740"), ..me],
      "action=add&value=%7B%7D",
    )
  assert evil.status == 403
  core.stop(env.c)
}

pub fn a_view_cannot_refresh_link_or_embed_test() {
  let html =
    view_page.frame(Ok(
      "<META http-equiv=refresh content=\"0;url=https://evil.example\"><LINK rel=dns-prefetch href=//x.evil.example><a href=https://evil.example>a</a><AREA href=/x><template shadowrootmode=open><iframe srcdoc=x></iframe><object data=x></object><embed src=x><base href=/><math href=x></math><p>ok</p><metal><abbr>x</abbr><form data-action=go><button>go</button></form>",
    ))
  let low = string.lowercase(html)
  list.each(
    [
      "<meta http-equiv", "<link", "<a ", "<area", "<template", "<iframe",
      "<object", "<embed", "<base", "<math",
    ],
    fn(tag) {
      assert !string.contains(low, tag)
    },
  )
  assert string.contains(html, "&lt;META http-equiv")
  assert string.contains(html, "&lt;a href")
  assert string.contains(
    html,
    "<p>ok</p><metal><abbr>x</abbr><form data-action=go><button>go</button></form>",
  )
  assert string.contains(view_page.frame(Error("<x>")), "&lt;x&gt;")
}
