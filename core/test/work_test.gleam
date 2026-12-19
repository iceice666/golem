//// Step 6 of the spec: nodes and work sessions. Each test runs the real
//// `golem-node` against the core's HTTP server on 127.0.0.1, with
//// `test/fake_claude.sh` as the node's program; no test calls a real model
//// or touches a real machine's settings. Build the node first:
////     cargo build --manifest-path ../node/Cargo.toml

import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/httpc
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import golem
import golem/cards
import golem/config
import golem/core.{type Notice}
import golem/http as golem_http
import golem/primitive
import golem/store
import golem/value
import golem/work
import simplifile

@external(erlang, "golem_port_ffi", "run")
fn port_run(
  argv: List(String),
  stdin_path: String,
  cwd: String,
  env: List(#(String, String)),
  timeout_ms: Int,
  on_line: fn(String) -> Nil,
) -> Result(Int, String)

@external(erlang, "golem_port_ffi", "stop")
fn port_stop(run: process.Pid) -> Nil

const token = "node-token-0123456789-abcdefghijklmnop"

const node_bin = "../node/target/debug/golem-node"

type Env {
  Env(
    c: core.Core,
    notices: Subject(Notice),
    db: String,
    dir: String,
    port: Int,
    node: process.Pid,
  )
}

fn here() -> String {
  let assert Ok(here) = simplifile.current_directory()
  here
}

fn settings(dir: String, timeout_ms: Int) -> config.Config {
  let d = config.default()
  config.Config(
    ..d,
    tools: config.ToolServer(port: 0, call_timeout_ms: 5000),
    backend: config.Backend(
      ..d.backend,
      claude: "test/fake_claude.sh",
      env: [#("FAKE_DIR", dir <> "/fake")],
      workspaces: dir <> "/work",
      run_timeout_ms: 20_000,
      infer_timeout_ms: 20_000,
      openai: None,
    ),
    nodes: config.Nodes(
      nodes: [config.Node("box", dir <> "/token")],
      run_timeout_ms: timeout_ms,
    ),
  )
}

/// A fresh folder: the database, the node's token and config, its allowed
/// folder `code`, and the fake's folder.
fn fresh(name: String) -> String {
  let dir = here() <> "/build/work-" <> name
  let _ = simplifile.delete(dir)
  let assert Ok(_) = simplifile.create_directory_all(dir <> "/fake")
  let assert Ok(_) = simplifile.create_directory_all(dir <> "/code/app")
  let assert Ok(_) = simplifile.create_directory_all(dir <> "/other")
  let assert Ok(_) = simplifile.write(dir <> "/token", token <> "\n")
  dir
}

fn start_core(
  dir: String,
  timeout_ms: Int,
) -> #(core.Core, Subject(Notice), Int) {
  let s = settings(dir, timeout_ms)
  let assert Ok(c) = core.start_with(dir <> "/golem.db", s)
  let notices = process.new_subject()
  core.listen(c, notices)
  let assert Ok(port) =
    golem_http.start(c, config.Http(port: 0, token: token), s.nodes)
  #(c, notices, port)
}

/// Run the node, connected to `port`, until `stop_node`.
fn start_node(dir: String, port: Int) -> process.Pid {
  let config =
    "name = \"box\"\ncore = \"ws://127.0.0.1:"
    <> int.to_string(port)
    <> "/node\"\ntoken_file = \""
    <> dir
    <> "/token\"\nfolders = [\""
    <> dir
    <> "/code\"]\nrunner = [\""
    <> here()
    <> "/test/fake_runner.sh\"]\nkill_command = [\""
    <> here()
    <> "/test/fake_kill.sh\"]\n[claude]\ncommand = \""
    <> here()
    <> "/test/fake_claude.sh\"\npermission_mode = \"acceptEdits\"\ntools = [\"Read\", \"Edit\"]\n"
  let assert Ok(_) = simplifile.write(dir <> "/node.toml", config)
  process.spawn_unlinked(fn() {
    port_run(
      [node_bin, "--config", dir <> "/node.toml"],
      "/dev/null",
      dir,
      [#("FAKE_DIR", dir <> "/fake")],
      600_000,
      fn(_) { Nil },
    )
  })
}

fn start(name: String, timeout_ms: Int) -> Env {
  let dir = fresh(name)
  let #(c, notices, port) = start_core(dir, timeout_ms)
  let node = start_node(dir, port)
  let _ = note(notices, "連上了")
  Env(c, notices, dir <> "/golem.db", dir, port, node)
}

fn stop(env: Env) -> Nil {
  port_stop(env.node)
  core.stop(env.c)
}

fn wait_for(notices: Subject(Notice), pick: fn(Notice) -> Bool) -> Notice {
  case process.receive(notices, 15_000) {
    Ok(n) ->
      case pick(n) {
        True -> n
        False -> wait_for(notices, pick)
      }
    Error(Nil) -> panic as "no notice came"
  }
}

fn note(notices: Subject(Notice), part: String) -> String {
  let assert core.PluginNote(text:, ..) =
    wait_for(notices, fn(n) {
      case n {
        core.PluginNote(text:, ..) -> string.contains(text, part)
        _ -> False
      }
    })
  text
}

fn card(notices: Subject(Notice), kind: cards.Kind) -> #(cards.Card, String) {
  let assert core.CardWaiting(card:, hash:) =
    wait_for(notices, fn(n) {
      case n {
        core.CardWaiting(card:, ..) -> card.kind == kind
        _ -> False
      }
    })
  #(card, hash)
}

fn read(path: String) -> String {
  let assert Ok(text) = simplifile.read(path)
  text
}

fn task(
  env: Env,
  folder: String,
  text: String,
) -> Result(#(String, String), String) {
  core.start_work(
    env.c,
    core.WorkRequest(
      node: "box",
      folder:,
      task: text,
      topic: None,
      session: None,
      by: "user",
    ),
  )
}

fn records(db: String, kind: String) -> List(store.Record) {
  let assert Ok(s) = store.open(db)
  let found = store.records_of_kind(s, kind)
  store.close(s)
  found
}

// ------------------------------------------------------------------ tests

pub fn a_user_task_runs_on_the_node_and_ends_in_a_card_test() {
  let env = start("user", 60_000)
  let assert Ok(#(session, run)) =
    task(env, env.dir <> "/code/app", "整理 README")
  assert run == session <> "/1"
  let #(done, _) = card(env.notices, cards.Work)
  assert string.contains(done.title, "做完了")
  assert string.contains(done.body, "fake reply")
  assert string.contains(done.body, env.dir <> "/code/app")
  // The program, its folder and its flags come from the node's config:
  // no Golem tool server, the node's own mode and tools.
  let args = read(env.dir <> "/fake/args-1.txt")
  assert string.contains(args, "--permission-mode\nacceptEdits")
  assert string.contains(args, "--tools\nRead,Edit")
  assert string.contains(args, "--session-id")
  assert !string.contains(args, "--mcp-config")
  assert string.contains(read(env.dir <> "/fake/prompt-1.txt"), "整理 README")
  // The program runs through the runner, and the kill command cleans up:
  // everything when the node starts, the run's group when it ends.
  assert string.starts_with(
    read(env.dir <> "/fake/runner.txt"),
    here() <> "/test/fake_claude.sh -p ",
  )
  let killed = read(env.dir <> "/fake/kill.txt")
  assert string.starts_with(killed, "all\n")
  assert string.contains(killed, "group ")
  // Every line is in the log; the result is an event.
  assert list.length(records(env.db, "WorkStep")) >= 3
  let assert [_] = records(env.db, "WorkEnded")
  assert list.any(records(env.db, "EventReceived"), fn(r) {
    string.contains(r.data, "\"FeedItem\"")
    && string.contains(r.data, "\"sessions\"")
  })
  // The next task resumes the same backend session.
  let assert Ok(#(same, second)) =
    core.start_work(
      env.c,
      core.WorkRequest(
        node: "",
        folder: "",
        task: "再補一段",
        topic: None,
        session: Some(session),
        by: "user",
      ),
    )
  assert same == session && second == session <> "/2"
  let #(done, _) = card(env.notices, cards.Work)
  assert string.contains(done.body, "fake reply")
  assert string.contains(read(env.dir <> "/fake/args-2.txt"), "--resume")
  assert string.contains(core.work_overview(env.c), "app")
  stop(env)
}

pub fn only_the_node_folders_test() {
  let env = start("folders", 60_000)
  // The core refuses what the node did not say it has.
  let assert Error(e) = task(env, env.dir <> "/other", "x")
  assert string.contains(e, "not in the node's folders")
  let assert Error(_) = task(env, env.dir <> "/code/../other", "x")
  let assert Error(_) = task(env, "code", "x")
  let assert Error(_) =
    core.start_work(
      env.c,
      core.WorkRequest("nope", env.dir <> "/code", "x", None, None, "user"),
    )
  // A link inside the folder that points out of it passes the core's check
  // (it cannot see the machine); the node refuses it.
  let assert Ok(_) =
    simplifile.create_symlink(env.dir <> "/other", env.dir <> "/code/out")
  let assert Ok(_) = task(env, env.dir <> "/code/out", "x")
  let #(failed, _) = card(env.notices, cards.Work)
  assert string.contains(failed.title, "沒有完成")
  assert string.contains(failed.body, "not in this node's folders")
  assert simplifile.is_file(env.dir <> "/fake/args-1.txt") == Ok(False)
  stop(env)
}

pub fn a_wrong_token_is_refused_test() {
  let env = start("token", 60_000)
  let assert Ok(req) =
    request.to("http://127.0.0.1:" <> int.to_string(env.port) <> "/node")
  let assert Ok(resp) =
    req
    |> request.set_header(
      "authorization",
      "Bearer not-the-token-0123456789-abcdef",
    )
    |> httpc.send
  assert resp.status == 401
  let assert Ok(resp) = httpc.send(req)
  assert resp.status == 401
  stop(env)
}

pub fn the_assistant_asks_and_the_user_approves_test() {
  let env = start("assistant", 60_000)
  let assert Ok(#(text, bytes)) = golem.read_plugin("../plugins/conversation")
  let assert Ok(_) = core.install(env.c, text, bytes, "test")
  // An unknown node is refused before anyone is asked.
  let _ =
    core.user_message(
      env.c,
      primitive.main,
      "CALL session__start node=nope folder=/x task=y",
    )
  let _ =
    wait_for(env.notices, fn(n) {
      case n {
        core.RunFinished(..) -> True
        _ -> False
      }
    })
  assert string.contains(
    read(env.dir <> "/fake/call-1-1.txt"),
    "no node named nope",
  )
  // A real one: a card with the machine, the folder and the task.
  let _ =
    core.user_message(
      env.c,
      primitive.main,
      "CALL session__start node=box folder=" <> env.dir <> "/code task=跑測試",
    )
  let #(ask, hash) = card(env.notices, cards.Approve)
  let shown = value.to_string(ask.details)
  assert string.contains(shown, "\"node\":\"box\"")
  assert string.contains(shown, env.dir <> "/code")
  assert string.contains(shown, "跑測試")
  let assert Ok(Nil) = core.answer(env.c, ask.id, cards.approve, hash)
  let #(done, _) = card(env.notices, cards.Work)
  assert string.contains(done.body, "跑測試")
  let assert [r] = records(env.db, "WorkStarted")
  assert string.contains(r.data, "\"by\":\"assistant\"")
  // To go on in a session the assistant names its machine and folder too,
  // so the card shows them.
  let _ =
    core.user_message(
      env.c,
      primitive.main,
      "CALL session__start session=s1 node=box folder="
        <> env.dir
        <> "/code/app task=再一次",
    )
  let _ =
    wait_for(env.notices, fn(n) {
      case n {
        core.RunFinished(..) -> True
        _ -> False
      }
    })
  // (Run 3 was the task on the node, run 4 the turn after it.)
  assert string.contains(read(env.dir <> "/fake/call-5-1.txt"), "runs on box")
  stop(env)
}

pub fn a_node_that_drops_stops_its_task_test() {
  let env = start("drop", 60_000)
  let assert Ok(_) = task(env, env.dir <> "/code", "SLEEP 慢慢做")
  process.sleep(500)
  port_stop(env.node)
  let #(cut, _) = card(env.notices, cards.Work)
  assert string.contains(cut.body, "斷線")
  let assert Ok(s) = store.open(env.db)
  let assert [run] = store.work_runs(s, "s1")
  assert run.status == "interrupted"
  let assert Ok(session) = store.work_session(s, "s1")
  assert session.status == "idle"
  store.close(s)
  core.stop(env.c)
}

pub fn what_a_task_leaves_behind_is_stopped_test() {
  let env = start("leftover", 60_000)
  let assert Ok(_) = task(env, env.dir <> "/code", "LEFTOVER")
  let #(done, _) = card(env.notices, cards.Work)
  assert string.contains(done.body, "fake reply")
  let pid = string.trim(read(env.dir <> "/fake/leftover-1.txt"))
  process.sleep(200)
  assert port_run(["kill", "-0", pid], "/dev/null", env.dir, [], 5000, fn(_) {
      Nil
    })
    != Ok(0)
  stop(env)
}

pub fn machine_text_is_cleaned_test() {
  assert work.clean("ok\u{1b}]52;c;eA==\u{7}\nnext\u{202E}line")
    == "ok]52;c;eA==\nnextline"
  let assert Error(_) = work.folder_ok("/code/a\u{1b}b", ["/code"])
}

pub fn a_task_past_its_time_is_stopped_test() {
  let env = start("timeout", 700)
  let assert Ok(_) = task(env, env.dir <> "/code", "SLEEP 很久")
  let #(late, _) = card(env.notices, cards.Work)
  assert string.contains(late.body, "停掉了")
  stop(env)
}

pub fn a_restart_cuts_off_the_task_test() {
  let env = start("restart", 60_000)
  let assert Ok(_) = task(env, env.dir <> "/code", "SLEEP 做到一半")
  process.sleep(300)
  core.stop(env.c)
  port_stop(env.node)
  let assert Ok(c) = core.start_with(env.db, settings(env.dir, 60_000))
  let assert Ok(open) =
    core.open_cards(c) |> list.find(fn(c) { { c.0 }.kind == cards.Work })
  assert string.contains({ open.0 }.body, "被打斷")
  core.stop(c)
}

pub fn nodes_in_the_config_test() {
  let assert Error(_) = config.parse("[nodes.Bad]\ntoken_file = \"x\"\n")
  let assert Error(_) = config.parse("[nodes.box]\n")
  let assert Error(_) =
    config.parse(
      "[nodes]\nrun_timeout_s = 0\n[nodes.box]\ntoken_file = \"t\"\n",
    )
  let assert Ok(cfg) =
    config.parse(
      "[nodes]\nrun_timeout_s = 60\n[nodes.box]\ntoken_file = \"t\"\n",
    )
  assert cfg.nodes.nodes == [config.Node("box", "t")]
  assert cfg.nodes.run_timeout_ms == 60_000
}
