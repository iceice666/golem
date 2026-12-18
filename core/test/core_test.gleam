//// Step 1 of the spec: an event goes in, commands come out, and the log matches.
//// Build the plugins first:
////     cargo build --release --target wasm32-unknown-unknown

import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/calendar
import gleam/time/duration
import gleam/time/timestamp
import golem
import golem/core.{type Notice}
import golem/primitive
import golem/store
import golem/trace
import golem/value
import simplifile

fn fresh_db(name: String) -> String {
  let path = "build/test-" <> name <> ".db"
  let _ = simplifile.delete(path)
  let _ = simplifile.delete(path <> "-wal")
  let _ = simplifile.delete(path <> "-shm")
  path
}

fn start(name: String) -> #(core.Core, Subject(Notice), String) {
  let db = fresh_db(name)
  let assert Ok(c) = core.start(db)
  let notices = process.new_subject()
  core.listen(c, notices)
  install(c, "echo")
  install(c, "homework")
  #(c, notices, db)
}

fn install(c: core.Core, name: String) -> Nil {
  let assert Ok(#(text, bytes)) = golem.read_plugin("../plugins/" <> name)
  let assert Ok(_) = core.install(c, text, bytes, "test")
  Nil
}

/// Wait for a notice that `pick` accepts. Other notices are skipped.
fn wait_for(notices: Subject(Notice), pick: fn(Notice) -> Bool) -> Notice {
  case process.receive(notices, 5000) {
    Ok(n) ->
      case pick(n) {
        True -> n
        False -> wait_for(notices, pick)
      }
    Error(Nil) -> panic as "no notice came"
  }
}

fn told(notices: Subject(Notice)) -> Notice {
  wait_for(notices, fn(n) {
    case n {
      core.Told(..) -> True
      _ -> False
    }
  })
}

fn failed(notices: Subject(Notice)) -> Notice {
  wait_for(notices, fn(n) {
    case n {
      core.UpdateFailed(..) -> True
      _ -> False
    }
  })
}

fn with_store(db: String, f: fn(store.Store) -> a) -> a {
  let assert Ok(s) = store.open(db)
  let out = f(s)
  store.close(s)
  out
}

fn kinds(records: List(store.Record)) -> List(String) {
  list.map(records, fn(r) {
    r.kind <> option.unwrap(option.map(r.plugin, fn(p) { ":" <> p }), "")
  })
}

fn time_from_now(seconds: Int) -> String {
  timestamp.system_time()
  |> timestamp.add(duration.seconds(seconds))
  |> timestamp.to_unix_seconds_and_nanoseconds
  |> fn(t) { timestamp.from_unix_seconds(t.0) }
  |> timestamp.to_rfc3339(calendar.utc_offset)
}

pub fn message_in_commands_out_test() {
  let #(c, notices, db) = start("basic")
  let id = core.user_message(c, primitive.main, "hi")
  let assert core.Told(command:, text:, origin:, ..) = told(notices)
  assert text == "#1 你說了：hi"
  assert origin == primitive.FromUser
  // The command id comes from the event id, the plugin and the position.
  assert command == int.to_string(id) <> "/echo/0"
  // The Emit reaches homework, which subscribes to echo.heard.
  process.sleep(200)
  core.stop(c)

  use s <- with_store(db)
  // Everything about the message event, in order.
  assert kinds(store.records_about_event(s, id))
    == [
      "EventReceived", "UpdateRan:echo", "GateDecided:echo",
      "CommandExecuted:echo", "GateDecided:echo", "CommandExecuted:echo",
    ]
  let records = store.records_about_event(s, id)
  let assert [received, update, ..] = records
  assert received.kind == "EventReceived"
  assert update.kind == "UpdateRan"
  // The UpdateRan record lists exactly the commands that update returned.
  let assert Ok(commands) =
    json.parse(
      update.data,
      decode.at(["commands"], decode.list(decode.at(["id"], decode.string))),
    )
  assert commands
    == [int.to_string(id) <> "/echo/0", int.to_string(id) <> "/echo/1"]
  // Each command went through the gate and ran.
  list.each(commands, fn(cid) {
    assert kinds(store.records_about_command(s, cid))
      == ["GateDecided:echo", "CommandExecuted:echo"]
    assert store.command_status(s, cid) == Ok("done")
  })
  // The Emitted event's cause is the message, and homework received it.
  let assert [emitted] =
    store.records_of_kind(s, "EventReceived")
    |> list.filter(fn(r) { string.contains(r.data, "\"Emitted\"") })
  let assert Some(emitted_id) = emitted.event
  let assert Ok(event) = store.event(s, emitted_id)
  assert event.cause == Some(id)
  assert event.origin == primitive.FromUser
  assert string.contains(emitted.data, "\"targets\":[\"homework\"]")
  // State is saved.
  let assert Ok(echo_row) = store.plugin(s, "echo")
  assert echo_row.state == "{\"count\":1,\"last\":\"hi\"}"
}

pub fn failures_keep_the_state_test() {
  let #(c, notices, db) = start("failures")
  let _ = core.user_message(c, primitive.main, "one")
  let _ = told(notices)
  let checks = [
    #("/panic", "unreachable"),
    #("/loop", "fuel"),
    #("/many", "more than the limit of 32"),
    #("/forbidden", "does not declare uses.tools"),
  ]
  list.each(checks, fn(check) {
    let id = core.user_message(c, primitive.main, check.0)
    let assert core.UpdateFailed(plugin:, event:, reason:) = failed(notices)
    assert plugin == "echo"
    assert event == id
    assert string.contains(reason, check.1)
  })
  let _ = core.user_message(c, primitive.main, "two")
  let assert core.Told(text:, ..) = told(notices)
  // Four failed calls did not change the count.
  assert text == "#2 你說了：two"
  core.stop(c)
  use s <- with_store(db)
  // A refused batch puts no command in the queue.
  assert store.count(s, "commands") == 4
}

pub fn tool_call_timer_and_query_test() {
  let #(c, notices, db) = start("homework")
  let due = time_from_now(1)
  let id =
    core.inject(
      c,
      primitive.ToolCalled(
        "run-1/call-1",
        "add",
        value.Object([
          #("title", value.String("實驗報告")),
          #("due", value.String(due)),
        ]),
      ),
      None,
      primitive.FromUser,
      core.To("homework"),
    )
  // The timer fires in about a second. A timer starts a chain on its own.
  let assert core.Told(text:, origin:, ..) = told(notices)
  assert text == "「實驗報告」今天到期"
  assert origin == primitive.FromSystem

  // echo asks homework for what is due; the answer comes back as CommandDone.
  let _ = core.user_message(c, primitive.main, "/query " <> time_from_now(60))
  let assert core.Told(text:, ..) = told(notices)
  assert string.contains(
    text,
    "完成：[{\"due\":\"" <> due <> "\",\"title\":\"實驗報告\"}]",
  )
  core.stop(c)

  use s <- with_store(db)
  // The timer event points back at the tool call that set it.
  let assert [fired] =
    store.records_of_kind(s, "EventReceived")
    |> list.filter(fn(r) { string.contains(r.data, "\"TimerFired\"") })
  let assert Some(fired_id) = fired.event
  let assert Ok(event) = store.event(s, fired_id)
  assert event.cause == Some(id)
  // An injected call has no run waiting for it, so the Reply goes nowhere.
  let assert [_, executed] =
    store.records_about_command(s, int.to_string(id) <> "/homework/0")
  assert string.contains(executed.data, "no assistant run waits for call")
  // The trace from the reminder goes back to the tool call.
  let assert Ok(lines) =
    trace.command(s, int.to_string(fired_id) <> "/homework/0")
  assert list.any(lines, string.contains(_, "ToolCalled"))
  assert list.any(lines, string.contains(_, "PluginChanged"))
}

pub fn replay_gives_the_same_results_test() {
  let #(c, notices, db) = start("replay")
  list.each(["a", "b", "c"], fn(t) {
    let _ = core.user_message(c, primitive.main, t)
    let _ = told(notices)
  })
  let _ = core.user_message(c, primitive.main, "/panic")
  let _ = failed(notices)
  process.sleep(200)
  core.stop(c)
  use s <- with_store(db)
  let assert Ok(r) = trace.replay(s, "echo")
  assert r.events == 4
  assert r.same == 4
  let assert Ok(r) = trace.replay(s, "homework")
  assert r.events == 3
  assert r.same == 3
}

pub fn restart_test() {
  let #(c, notices, db) = start("restart")
  let _ = core.user_message(c, primitive.main, "before")
  let _ = told(notices)
  // A timer that is due while the core is stopped.
  let _ = core.user_message(c, primitive.main, "/timer " <> time_from_now(1))
  let _ = told(notices)
  process.sleep(100)
  core.stop(c)

  // A command that was committed but never reached the gate, as if the core
  // stopped between the two steps.
  with_store(db, fn(s) {
    let event = store.last_event(s)
    store.add_command(
      s,
      store.QueuedCommand(
        id: "0/echo/9",
        plugin: "echo",
        event:,
        command: primitive.Tell(primitive.main, "recovered"),
      ),
    )
  })
  process.sleep(1500)

  let assert Ok(c) = core.start(db)
  let notices = process.new_subject()
  core.listen(c, notices)
  // Recovery runs before `listen`, so look in the log for the recovered command.
  process.sleep(300)
  let _ = core.user_message(c, primitive.main, "after")
  let assert core.Told(text:, ..) =
    wait_for(notices, fn(n) {
      case n {
        core.Told(text:, ..) -> string.starts_with(text, "#")
        _ -> False
      }
    })
  // The state came back from the store.
  assert text == "#3 你說了：after"
  core.stop(c)
  use s <- with_store(db)
  assert store.command_status(s, "0/echo/9") == Ok("done")
  // The missed timer fired after the restart.
  assert list.any(store.records_of_kind(s, "EventReceived"), fn(r) {
    string.contains(r.data, "\"TimerFired\"")
  })
  assert store.timers(s) == []
}
