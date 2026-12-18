//// Runs one call of a plugin and checks what it returned. Nothing here has
//// side effects: it computes, and the core decides what to write.

import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import golem/manifest.{type Manifest}
import golem/primitive.{type Command, type Event}
import golem/value.{type Value}
import golem/wasm

/// Starting values from the spec.
pub const max_state_bytes = 1_048_576

pub const max_commands = 32

pub type Outcome {
  /// `state` is the new state as JSON text.
  Updated(state: String, commands: List(Command))
  /// The call trapped, ran out of fuel or memory, or returned something that
  /// failed the check. The state does not change.
  Failed(reason: String)
}

fn call(
  module: wasm.ModuleHash,
  export: String,
  input: String,
) -> Result(String, String) {
  use out <- result.try(wasm.call(
    module,
    export,
    bit_array.from_string(input),
    wasm.default_limits,
  ))
  use text <- result.try(
    bit_array.to_string(out)
    |> result.replace_error(export <> " returned bytes that are not UTF-8"),
  )
  // A plugin reports its own errors as {"error": "..."}.
  case json.parse(text, decode.at(["error"], decode.string)) {
    Ok(reason) -> Error(export <> ": " <> reason)
    Error(_) -> Ok(text)
  }
}

fn field(text: String, name: String, decoder) -> Result(a, String) {
  json.parse(text, decode.at([name], decoder))
  |> result.map_error(fn(e) {
    "the output's `" <> name <> "` is wrong: " <> string.inspect(e)
  })
}

/// Normalize the state: parse and write it again, so equal states have equal text.
fn state_text(state: Value) -> Result(String, String) {
  let text = value.to_string(state)
  let size = bit_array.byte_size(bit_array.from_string(text))
  case size > max_state_bytes {
    True ->
      Error(
        "the state is "
        <> int.to_string(size)
        <> " bytes, more than the limit of "
        <> int.to_string(max_state_bytes),
      )
    False -> Ok(text)
  }
}

pub fn init(module: wasm.ModuleHash) -> Result(String, String) {
  use text <- result.try(call(module, "golem_init", ""))
  use state <- result.try(field(text, "state", value.decoder()))
  state_text(state)
}

/// Call `update` and check its output. Every command must have the right
/// form and be allowed by the declaration. If one is not, none of them run.
pub fn update(
  module: wasm.ModuleHash,
  manifest: Manifest,
  state: String,
  event: Event,
) -> Outcome {
  let input =
    "{\"state\":"
    <> state
    <> ",\"event\":"
    <> json.to_string(primitive.event_to_json(event))
    <> "}"
  let checked = {
    use text <- result.try(call(module, "golem_update", input))
    use new_state <- result.try(field(text, "state", value.decoder()))
    use new_state <- result.try(state_text(new_state))
    use commands <- result.try(field(
      text,
      "commands",
      decode.list(primitive.command_decoder()),
    ))
    use <- guard(
      list.length(commands) > max_commands,
      "returned "
        <> int.to_string(list.length(commands))
        <> " commands, more than the limit of "
        <> int.to_string(max_commands),
    )
    use _ <- result.try(
      list.try_each(commands, manifest.allows(manifest, _))
      |> result.map_error(fn(e) { "not allowed: " <> e }),
    )
    Ok(Updated(new_state, commands))
  }
  case checked {
    Ok(outcome) -> outcome
    Error(reason) -> Failed(reason)
  }
}

fn guard(bad: Bool, reason: String, next: fn() -> Result(a, String)) {
  case bad {
    True -> Error(reason)
    False -> next()
  }
}

pub fn query(
  module: wasm.ModuleHash,
  state: String,
  name: String,
  args: Value,
) -> Result(Value, String) {
  use <- guard(
    !wasm.has_export(module, "golem_query"),
    "the plugin has no query export",
  )
  let input =
    "{\"state\":"
    <> state
    <> ",\"name\":"
    <> json.to_string(json.string(name))
    <> ",\"args\":"
    <> value.to_string(args)
    <> "}"
  use text <- result.try(call(module, "golem_query", input))
  field(text, "result", value.decoder())
}

pub fn view(module: wasm.ModuleHash, state: String) -> Result(String, String) {
  use <- guard(
    !wasm.has_export(module, "golem_view"),
    "the plugin has no view export",
  )
  use text <- result.try(call(
    module,
    "golem_view",
    "{\"state\":" <> state <> "}",
  ))
  field(text, "html", decode.string)
}

pub fn migrate(
  module: wasm.ModuleHash,
  state: String,
) -> Result(String, String) {
  use <- guard(
    !wasm.has_export(module, "golem_migrate"),
    "the plugin has no migrate export",
  )
  use text <- result.try(call(
    module,
    "golem_migrate",
    "{\"state\":" <> state <> "}",
  ))
  use state <- result.try(field(text, "state", value.decoder()))
  state_text(state)
}

/// Whether `module` reads `state` as its own state. A module without
/// `golem_reads` (built before it existed) is asked nothing: `Error`.
pub fn reads(module: wasm.ModuleHash, state: String) -> Result(Nil, String) {
  use <- guard(
    !wasm.has_export(module, "golem_reads"),
    "the plugin has no reads export",
  )
  call(module, "golem_reads", "{\"state\":" <> state <> "}")
  |> result.replace(Nil)
}
