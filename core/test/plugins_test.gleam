//// Step 4 of the spec: the plugin repo, the build, the checks, shadow,
//// approval, loading, the trial and rollback. The backend is
//// `test/fake_claude.sh`; no test calls a real model. The builds are real:
//// cargo in the sandbox, with the crates vendored in `build/test-vendor`
//// (made once, with the network). Build the plugins first:
////     cargo build --release --target wasm32-unknown-unknown

import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import golem
import golem/build
import golem/cards
import golem/config
import golem/core.{type Notice}
import golem/exec
import golem/primitive
import golem/repo
import golem/store
import golem/value
import simplifile

type Env {
  Env(c: core.Core, notices: Subject(Notice), db: String, fake: String)
}

fn here() -> String {
  let assert Ok(here) = simplifile.current_directory()
  here
}

fn settings(fake: String) -> config.Config {
  let d = config.default()
  config.Config(
    ..d,
    tools: config.ToolServer(port: 0, call_timeout_ms: 5000),
    repo: fake <> "/plugins.git",
    build: config.Build(
      ..d.build,
      dir: fake <> "/build",
      vendor: here() <> "/build/test-vendor",
      sdk: here() <> "/../sdk",
    ),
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
  let db = "build/plugins-" <> name <> ".db"
  let fake = here() <> "/build/plugins-" <> name <> "-fake"
  let _ = simplifile.delete(db)
  let _ = simplifile.delete(db <> "-wal")
  let _ = simplifile.delete(db <> "-shm")
  let _ = simplifile.delete(fake)
  let assert Ok(_) = simplifile.create_directory_all(fake)
  #(db, fake)
}

/// The allowed crates, vendored once for all the tests.
fn vendored(s: config.Config) -> Nil {
  case simplifile.is_directory(s.build.vendor <> "/serde") {
    Ok(True) -> Nil
    _ -> {
      let assert Ok(_) = build.vendor(s.build)
      Nil
    }
  }
}

fn boot(
  db: String,
  fake: String,
  s: config.Config,
  plugins: List(String),
) -> Env {
  vendored(s)
  let assert Ok(Nil) =
    repo.init(
      s.repo,
      list.map(["conversation", "echo", "homework"], fn(n) {
        #(n, "../plugins/" <> n)
      }),
      s.build.dir,
    )
  let assert Ok(c) = core.start_with(db, s)
  let notices = process.new_subject()
  core.listen(c, notices)
  list.each(plugins, fn(p) {
    let assert Ok(#(text, bytes)) = golem.read_plugin("../plugins/" <> p)
    let assert Ok(_) = core.install(c, text, bytes, "test")
  })
  Env(c, notices, db, fake)
}

fn wait_for(
  notices: Subject(Notice),
  ms: Int,
  pick: fn(Notice) -> Bool,
) -> Notice {
  case process.receive(notices, ms) {
    Ok(n) ->
      case pick(n) {
        True -> n
        False -> wait_for(notices, ms, pick)
      }
    Error(Nil) -> panic as "no notice came"
  }
}

fn change_card(notices: Subject(Notice)) -> #(cards.Card, String) {
  let assert core.CardWaiting(card:, hash:) =
    wait_for(notices, 45_000, fn(n) {
      case n {
        core.CardWaiting(card:, ..) -> card.kind == cards.Change
        _ -> False
      }
    })
  #(card, hash)
}

fn note(notices: Subject(Notice), part: String) -> String {
  let assert core.PluginNote(text:, ..) =
    wait_for(notices, 10_000, fn(n) {
      case n {
        core.PluginNote(text:, ..) -> string.contains(text, part)
        _ -> False
      }
    })
  text
}

/// Wait until a run's prompt has `part`; returns the prompt.
fn prompt_with(fake: String, part: String, tries: Int) -> String {
  let found =
    simplifile.read_directory(fake)
    |> result.unwrap([])
    |> list.filter(string.starts_with(_, "prompt-"))
    |> list.filter_map(fn(f) { simplifile.read(fake <> "/" <> f) })
    |> list.find(string.contains(_, part))
  case found, tries {
    Ok(text), _ -> text
    Error(Nil), 0 -> panic as { "no prompt has " <> part }
    Error(Nil), _ -> {
      process.sleep(500)
      prompt_with(fake, part, tries - 1)
    }
  }
}

/// A plugin folder from `../plugins/<name>`, changed by `edit`, with a test.
fn folder(
  fake: String,
  name: String,
  edit: fn(String) -> String,
  test_json: String,
) -> String {
  let dir = fake <> "/src/" <> name
  let assert Ok(_) = simplifile.create_directory_all(dir <> "/src")
  let assert Ok(_) = simplifile.create_directory_all(dir <> "/tests")
  let assert Ok(toml) = simplifile.read("../plugins/" <> name <> "/golem.toml")
  let assert Ok(lib) = simplifile.read("../plugins/" <> name <> "/src/lib.rs")
  let assert Ok(_) = simplifile.write(dir <> "/golem.toml", toml)
  let assert Ok(_) = simplifile.write(dir <> "/src/lib.rs", edit(lib))
  let assert Ok(_) = simplifile.write(dir <> "/tests/basic.json", test_json)
  dir
}

const homework_test =
  "{
  \"name\": \"a due item is told on its day\",
  \"steps\": [
    {\"event\": {\"type\": \"ToolCalled\", \"call\": \"c1\", \"tool\": \"add\",
               \"args\": {\"title\": \"報告\", \"due\": \"2026-12-19T09:00:00Z\"}},
     \"commands\": [
       {\"type\": \"Reply\", \"call\": \"c1\", \"result\": {\"ok\": true}},
       {\"type\": \"SetTimer\", \"name\": \"報告\", \"at\": \"2026-12-19T09:00:00Z\", \"payload\": null}]},
    {\"event\": {\"type\": \"TimerFired\", \"name\": \"報告\", \"payload\": null},
     \"origin\": \"FromSystem\",
     \"commands\": [{\"type\": \"Tell\", \"conversation\": \"main\", \"text\": \"「報告」今天要交\"}]}
  ]
}"

fn due_today_to_hand_in(lib: String) -> String {
  string.replace(lib, "今天到期", "今天要交")
}

fn propose(env: Env, words: String, source: String, plugin: String) -> Int {
  core.user_message(
    env.c,
    primitive.main,
    words
      <> " COPY "
      <> source
      <> " plugins/"
      <> plugin
      <> " CALL plugin__propose plugin="
      <> plugin
      <> " message=change",
  )
}

fn eventually(tries: Int, check: fn() -> Bool) -> Bool {
  case check(), tries {
    True, _ -> True
    False, 0 -> False
    False, _ -> {
      process.sleep(200)
      eventually(tries - 1, check)
    }
  }
}

fn source_of(c: core.Core, plugin: String) -> String {
  core.versions(c)
  |> list.key_find(plugin)
  |> result.unwrap("")
}

fn fire(c: core.Core, plugin: String, name: String) -> Int {
  core.inject(
    c,
    primitive.TimerFired(name, value.Null),
    None,
    primitive.FromSystem,
    core.To(plugin),
  )
}

// ---------------------------------------------------------------- tests

pub fn a_folder_has_only_plugin_files_test() {
  let #(_, fake) = fresh("take")
  let dir = folder(fake, "homework", fn(l) { l }, homework_test)
  let assert Ok(files) = repo.take(dir, fake <> "/copy")
  assert files == ["golem.toml", "src/lib.rs", "tests/basic.json"]
  // No build script, and no links.
  let assert Ok(_) = simplifile.write(dir <> "/build.rs", "fn main() {}")
  let assert Error(e) = repo.take(dir, fake <> "/copy2")
  assert string.contains(e, "build.rs is not allowed")
  let assert Ok(_) = simplifile.delete(dir <> "/build.rs")
  let assert Ok(_) =
    simplifile.create_symlink("/etc/hosts", dir <> "/src/hosts.rs")
  let assert Error(e) = repo.take(dir, fake <> "/copy3")
  assert string.contains(e, "is a link")
  let assert Ok(_) = simplifile.delete(dir <> "/src/hosts.rs")
  // A FIFO is not read (it would never end), and size is checked first.
  let assert Ok(_) = exec.ok(["mkfifo", dir <> "/src/pipe.rs"], "/", [], 10_000)
  let assert Error(e) = repo.take(dir, fake <> "/copy4")
  assert string.contains(e, "not a plain file")
  let assert Ok(_) = simplifile.delete(dir <> "/src/pipe.rs")
  let assert Ok(_) =
    simplifile.write(dir <> "/src/big.rs", string.repeat("/", 1_100_000))
  let assert Error(e) = repo.take(dir, fake <> "/copy5")
  assert string.contains(e, "more than 1 MiB")
}

pub fn a_run_gets_a_plain_copy_kept_in_line_with_main_test() {
  let #(_, fake) = fresh("refresh")
  let s = settings(fake)
  let seed = folder(fake, "homework", fn(l) { l }, homework_test)
  let assert Ok(_) = repo.init(s.repo, [#("homework", seed)], s.build.dir)
  let dest = fake <> "/work/plugins"
  let assert Ok(known) = repo.refresh(s.repo, dest, [], s.build.dir)
  let assert Ok(tree) = list.key_find(known, "homework")
  // No git in the run's copy.
  assert simplifile.is_directory(dest <> "/.git") == Ok(False)
  assert simplifile.is_file(dest <> "/homework/src/lib.rs") == Ok(True)
  // The run's edits stay while main does not move.
  let assert Ok(_) = simplifile.write(dest <> "/homework/README.md", "mine")
  let assert Ok(known) = repo.refresh(s.repo, dest, known, s.build.dir)
  assert simplifile.read(dest <> "/homework/README.md") == Ok("mine")
  assert repo.current(s.repo, "homework", tree)
  // main moves (another version was approved): the copy is old now, and
  // the next refresh replaces it, even if the run made it a link.
  // The seed is committed already; the same folder becomes v2.
  let other =
    folder(fake, "homework", fn(l) { l <> "\n// v2\n" }, homework_test)
  let assert Ok(#(sha, clone)) =
    repo.propose(s.repo, "homework", other, 1, "v2", s.build.dir)
  let _ = simplifile.delete(clone)
  let assert Ok(_) =
    repo.set_folder(s.repo, "homework", sha, True, "Load v2", s.build.dir)
  assert repo.current(s.repo, "homework", tree) == False
  let target = fake <> "/elsewhere"
  let assert Ok(_) = simplifile.create_directory_all(target)
  let assert Ok(_) = simplifile.delete(dest <> "/homework")
  let assert Ok(_) = simplifile.create_symlink(target, dest <> "/homework")
  let assert Ok(_) = repo.refresh(s.repo, dest, known, s.build.dir)
  assert simplifile.is_symlink(dest <> "/homework") == Ok(False)
  let assert Ok(lib) = simplifile.read(dest <> "/homework/src/lib.rs")
  assert string.contains(lib, "// v2")
  assert simplifile.read_directory(target) == Ok([])
  // A file the core puts there replaces a link instead of writing through.
  let assert Ok(_) = simplifile.write(target <> "/secret", "keep")
  let assert Ok(_) =
    simplifile.create_symlink(target <> "/secret", fake <> "/work/PLUGINS.md")
  let assert Ok(_) = repo.place(fake <> "/work/PLUGINS.md", "guide")
  assert simplifile.read(target <> "/secret") == Ok("keep")
  assert simplifile.read(fake <> "/work/PLUGINS.md") == Ok("guide")
}

pub fn rolling_back_again_goes_further_back_test() {
  let #(db, _) = fresh("chain")
  let assert Ok(st) = store.open(db)
  let row = fn(module) {
    store.Plugin(
      name: "p",
      manifest: "",
      module:,
      source: "local:x",
      state: "{}",
      last_event: 0,
      updates: 0,
    )
  }
  // v1 is installed, v2 replaces it, v3 replaces v2.
  store.start_snapshot(st, row("v1"))
  let _ = store.snapshot(st, row("v1"))
  store.start_snapshot(st, row("v2"))
  let _ = store.snapshot(st, row("v2"))
  store.start_snapshot(st, row("v3"))
  // Back from v3 to v2, then from v2 to v1, then nothing.
  let assert Ok(#(id, back)) = store.rollback_target(st, "p")
  assert back.module == "v2"
  store.not_a_target(st, id)
  store.start_snapshot(st, back)
  let assert Ok(#(id, back)) = store.rollback_target(st, "p")
  assert back.module == "v1"
  store.not_a_target(st, id)
  store.start_snapshot(st, back)
  assert store.rollback_target(st, "p") == Error(Nil)
  store.close(st)
}

pub fn a_change_is_checked_shadowed_loaded_and_rolled_back_test() {
  let #(db, fake) = fresh("change")
  let s = settings(fake)
  let env = boot(db, fake, s, ["conversation", "homework"])
  let source = folder(fake, "homework", due_today_to_hand_in, homework_test)
  propose(env, "到期的提醒改成「今天要交」", source, "homework")
  // The call answers at once; the result comes in a new turn.
  let _ = prompt_with(fake, "passed the checks", 60)
  let #(card, hash) = change_card(env.notices)
  assert card.title == "要換上「homework」的新版本嗎？"
  assert string.contains(card.body, "測試：1 個，共 2 步，全部通過。")
  assert string.contains(card.body, "狀態：讀得懂現在的狀態。")
  assert string.contains(card.body, "驗證通過")
  assert !string.contains(card.body, "（新增）")
  // The shadow gets real events after the loaded version.
  let _ = fire(env.c, "homework", "報告")
  let _ =
    wait_for(env.notices, 10_000, fn(n) {
      case n {
        core.Told(text:, ..) -> text == "「報告」今天到期"
        _ -> False
      }
    })
  process.sleep(300)
  let assert Ok(live) = list.key_find(core.live(env.c), card.id)
  assert string.contains(live, "收了 1 個真的事件，0 個")
  // After a restart the card waits, and the shadow starts again.
  core.stop(env.c)
  let env = boot(db, fake, s, [])
  let assert [#(open, hash2)] = core.open_cards(env.c)
  assert open.id == card.id && hash2 == hash
  let assert Ok(live) = list.key_find(core.live(env.c), card.id)
  assert string.contains(live, "收了 0 個")
  // Approve: the new version runs, and main in the repo has it.
  let assert Ok(Nil) = core.answer(env.c, card.id, cards.approve, hash)
  let _ = note(env.notices, "換上了新版本")
  assert string.contains(source_of(env.c, "homework"), "@repo:")
  // The repo is brought in line outside the core's loop.
  assert eventually(50, fn() {
    case
      exec.ok(
        ["git", "--git-dir", s.repo, "show", "main:homework/src/lib.rs"],
        "/",
        [],
        10_000,
      )
    {
      Ok(main) -> string.contains(main, "今天要交")
      Error(_) -> False
    }
  })
  let _ = fire(env.c, "homework", "報告")
  let _ =
    wait_for(env.notices, 10_000, fn(n) {
      case n {
        core.Told(text:, ..) -> text == "「報告」今天要交"
        _ -> False
      }
    })
  // Roll back by hand: the version before, and a card for the events
  // that the new version handled.
  let assert Ok(_) = core.roll_back(env.c, "homework", "")
  assert string.contains(source_of(env.c, "homework"), "@test")
  let assert core.CardWaiting(card: resend, ..) =
    wait_for(env.notices, 10_000, fn(n) {
      case n {
        core.CardWaiting(card:, ..) -> card.kind == cards.Resend
        _ -> False
      }
    })
  assert string.contains(resend.title, "1 個事件")
  // There is no version before that one.
  let assert Error(_) = core.roll_back(env.c, "homework", "")
  core.stop(env.c)
  let assert Ok(st) = store.open(db)
  let changed = store.records_of_kind(st, "PluginChanged")
  assert list.length(changed) == 4
  assert list.any(changed, fn(r) {
    string.contains(r.data, "\"by\":\"assistant\"")
    && string.contains(r.data, "\"approved_by\":\"user\"")
  })
  store.close(st)
}

pub fn a_proposal_that_fails_goes_back_to_the_assistant_test() {
  let #(db, fake) = fresh("fails")
  let env = boot(db, fake, settings(fake), ["conversation", "homework"])
  // The code still says 今天到期, but the test wants 今天要交.
  let source = folder(fake, "homework", fn(l) { l }, homework_test)
  propose(env, "改一下提醒", source, "homework")
  let back = prompt_with(fake, "did not pass the checks", 60)
  assert string.contains(back, "tests failed")
  assert core.open_cards(env.c) == []
  core.stop(env.c)
}

pub fn a_concern_goes_back_once_then_to_the_user_test() {
  let #(db, fake) = fresh("doubt")
  let env = boot(db, fake, settings(fake), ["conversation", "homework"])
  let source = folder(fake, "homework", due_today_to_hand_in, homework_test)
  propose(env, "DOUBT 改成今天要交", source, "homework")
  let back = prompt_with(fake, "has concerns", 60)
  assert string.contains(back, "它多做了一件事")
  assert core.open_cards(env.c) == []
  // Proposed again with the concern left: the user sees it on the card.
  propose(env, "再一次", source, "homework")
  let #(card, _) = change_card(env.notices)
  assert string.contains(card.body, "驗證有疑慮")
  assert string.contains(card.body, "它多做了一件事")
  core.stop(env.c)
}

const flaky_toml =
  "name = \"flaky\"
description = \"測試用：計時器一到就壞掉\"

[subscribes]
events = [\"TimerFired\"]
topics = []

[uses]
tools = []
agent = false
ask = false
infer = false
timers = false
tell = false
emits = []
queries = []
"

const flaky_lib =
  "use golem_sdk::{plugin, Command, Event, EventBody};
use serde::{Deserialize, Serialize};

#[derive(Default, Serialize, Deserialize)]
pub struct State {}

pub fn update(state: State, event: Event) -> (State, Vec<Command>) {
    match event.body {
        EventBody::TimerFired { .. } => panic!(\"broken\"),
        _ => (state, vec![]),
    }
}

plugin!(State, update);
"

const flaky_test =
  "{\"steps\": [{\"event\": {\"type\": \"Emitted\", \"topic\": \"x\", \"payload\": null}, \"commands\": []}]}"

pub fn a_new_plugin_that_fails_its_trial_is_removed_test() {
  let #(db, fake) = fresh("trial")
  let env = boot(db, fake, settings(fake), ["conversation"])
  let dir = fake <> "/src/flaky"
  let assert Ok(_) = simplifile.create_directory_all(dir <> "/src")
  let assert Ok(_) = simplifile.create_directory_all(dir <> "/tests")
  let assert Ok(_) = simplifile.write(dir <> "/golem.toml", flaky_toml)
  let assert Ok(_) = simplifile.write(dir <> "/src/lib.rs", flaky_lib)
  let assert Ok(_) = simplifile.write(dir <> "/tests/basic.json", flaky_test)
  propose(env, "做一個 flaky", dir, "flaky")
  let #(card, hash) = change_card(env.notices)
  assert card.title == "要加上新的 plugin「flaky」嗎？"
  assert string.contains(card.body, "收到 TimerFired 事件")
  assert string.contains(card.body, "狀態：從頭開始。")
  let assert Ok(Nil) = core.answer(env.c, card.id, cards.approve, hash)
  let _ = note(env.notices, "換上了新版本")
  let _ = fire(env.c, "flaky", "a")
  let _ = fire(env.c, "flaky", "b")
  let _ = note(env.notices, "已移除")
  assert list.key_find(core.versions(env.c), "flaky") == Error(Nil)
  core.stop(env.c)
}
