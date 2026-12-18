//// Read the event log: walk back from an action to where it started, and
//// replay a plugin's updates to check that they give the same results.

import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import golem/manifest
import golem/primitive.{type Event}
import golem/runtime
import golem/store.{type Record, type Store}
import golem/value.{type Value}
import golem/wasm

// ------------------------------------------------------------------ show

fn short(text: String) -> String {
  case string.length(text) > 120 {
    True -> string.slice(text, 0, 117) <> "..."
    False -> text
  }
}

pub fn show_record(record: Record) -> String {
  let where =
    [
      option.map(record.event, fn(e) { "event " <> int.to_string(e) }),
      record.plugin,
      record.command,
    ]
    |> option.values
    |> string.join(" ")
  "#"
  <> int.to_string(record.seq)
  <> " "
  <> record.at
  <> " "
  <> record.kind
  <> " ("
  <> where
  <> ") "
  <> short(record.data)
}

pub fn show_event(event: Event) -> String {
  "event "
  <> int.to_string(event.id)
  <> " "
  <> primitive.event_name(event.body)
  <> " from "
  <> json.to_string(primitive.origin_to_json(event.origin))
  <> " at "
  <> event.at
  <> ": "
  <> short(json.to_string(primitive.body_to_json(event.body)))
}

// ----------------------------------------------------------------- trace

/// Parse a command id `"<event>/<plugin>/<index>"`.
pub fn parse_command_id(id: String) -> Result(#(Int, String), Nil) {
  case string.split(id, "/") {
    [event, plugin, _index] -> {
      use event <- result.try(int.parse(event))
      Ok(#(event, plugin))
    }
    _ -> Error(Nil)
  }
}

/// Walk back from one command to the start of its chain.
pub fn command(store: Store, id: String) -> Result(List(String), String) {
  use #(event, plugin) <- result.try(
    parse_command_id(id) |> result.replace_error("bad command id " <> id),
  )
  let about_command = store.records_about_command(store, id)
  let update =
    store.records_about_event(store, event)
    |> list.filter(fn(r) { r.kind == "UpdateRan" && r.plugin == Some(plugin) })
  let version =
    list.first(update)
    |> result.try(fn(r) {
      json.parse(r.data, decode.at(["version"], decode.string))
      |> result.replace_error(Nil)
    })
  let changed = case version {
    Ok(v) ->
      store.records_of_kind(store, "PluginChanged")
      |> list.filter(fn(r) {
        r.plugin == Some(plugin)
        && json.parse(r.data, decode.at(["to"], decode.string)) == Ok(v)
      })
    Error(Nil) -> []
  }
  let lines =
    list.flatten([
      ["What happened to the command:"],
      list.map(about_command, show_record),
      ["Which update returned it:"],
      list.map(update, show_record),
      ["Where the chain started:"],
      list.map(chain(store, event), show_event),
      ["Who loaded that plugin version:"],
      list.map(changed, show_record),
    ])
  Ok(lines)
}

/// The event and its causes, from the start of the chain to this event.
pub fn chain(store: Store, id: Int) -> List(Event) {
  do_chain(store, Some(id), [])
}

fn do_chain(store: Store, id: Option(Int), acc: List(Event)) -> List(Event) {
  case id {
    None -> acc
    Some(id) ->
      case store.event(store, id) {
        Ok(event) -> do_chain(store, event.cause, [event, ..acc])
        Error(Nil) -> acc
      }
  }
}

// ---------------------------------------------------------------- replay

pub type Replay {
  Replay(plugin: String, events: Int, same: Int, different: List(String))
}

type Logged {
  Logged(error: Option(String), state_after: String, commands: List(Value))
}

fn logged_decoder() {
  use error <- decode.field("error", decode.optional(decode.string))
  use state_after <- decode.field("state_after", decode.string)
  use commands <- decode.field(
    "commands",
    decode.list(decode.at(["command"], value.decoder())),
  )
  decode.success(Logged(error:, state_after:, commands:))
}

/// Run the plugin's current module again from its latest snapshot, over every
/// event it processed since, and compare with what the log recorded.
/// Assistant runs are not pure, so replay never calls a model: it only reruns
/// `update`, which gets the recorded results as events.
pub fn replay(store: Store, name: String) -> Result(Replay, String) {
  use current <- result.try(
    store.plugin(store, name)
    |> result.replace_error("no plugin named " <> name),
  )
  use snapshot <- result.try(
    store.latest_snapshot(store, name)
    |> result.replace_error("no snapshot of " <> name),
  )
  use bytes <- result.try(
    store.module_bytes(store, current.module)
    |> result.replace_error("the module is missing"),
  )
  use module <- result.try(wasm.load(bytes))
  use manifest <- result.try(manifest.parse(current.manifest))
  let events =
    store.events_between(store, name, snapshot.last_event, current.last_event)
  let #(_, same, different) =
    list.fold(events, #(snapshot.state, 0, []), fn(acc, event) {
      let #(state, same, different) = acc
      let logged =
        store.records_about_event(store, event.id)
        |> list.find(fn(r) { r.kind == "UpdateRan" && r.plugin == Some(name) })
        |> result.try(fn(r) {
          json.parse(r.data, logged_decoder()) |> result.replace_error(Nil)
        })
      let outcome = runtime.update(module, manifest, state, event)
      let #(next, matches) = case outcome, logged {
        runtime.Updated(new, commands), Ok(Logged(None, after, logged_commands))
        -> #(
          new,
          store.hash(new) == after
            && list.length(commands) == list.length(logged_commands)
            && list.all(list.zip(commands, logged_commands), fn(pair) {
            let assert Ok(c) =
              value.parse(json.to_string(primitive.command_to_json(pair.0)))
            value.equal(c, pair.1)
          }),
        )
        runtime.Failed(_), Ok(Logged(Some(_), _, _)) -> #(state, True)
        runtime.Updated(new, _), _ -> #(new, False)
        runtime.Failed(_), _ -> #(state, False)
      }
      case matches {
        True -> #(next, same + 1, different)
        False -> #(next, same, [show_event(event), ..different])
      }
    })
  Ok(Replay(
    plugin: name,
    events: list.length(events),
    same:,
    different: list.reverse(different),
  ))
}

/// The commands that `plugin` returned for `event`, as the log has them.
/// Shadow runs do not count.
pub fn logged_commands(
  store: Store,
  event: Int,
  plugin: String,
) -> List(Value) {
  store.records_about_event(store, event)
  |> list.filter(fn(r) {
    r.kind == "UpdateRan"
    && r.plugin == Some(plugin)
    && !string.contains(r.data, "\"shadow\":true")
  })
  |> list.first
  |> result.try(fn(r) {
    json.parse(r.data, logged_decoder()) |> result.replace_error(Nil)
  })
  |> result.map(fn(logged) { logged.commands })
  |> result.unwrap([])
}
