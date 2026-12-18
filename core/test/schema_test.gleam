//// Every file in schema/examples must read and write back as the same JSON value.

import gleam/json
import gleam/list
import gleam/string
import golem/primitive
import golem/value
import simplifile

fn round_trip(dir: String, decoder, encode) -> Int {
  let dir = "../schema/examples/" <> dir
  let assert Ok(files) = simplifile.read_directory(dir)
  list.each(files, fn(file) {
    let assert Ok(text) = simplifile.read(dir <> "/" <> file)
    let assert Ok(original) = value.parse(text)
    let parsed = case json.parse(text, decoder) {
      Ok(p) -> p
      Error(e) -> panic as { file <> ": " <> string.inspect(e) }
    }
    let assert Ok(written) = value.parse(json.to_string(encode(parsed)))
    case value.equal(original, written) {
      True -> Nil
      False ->
        panic as {
          file
          <> " changed:\n"
          <> value.to_string(original)
          <> "\n"
          <> value.to_string(written)
        }
    }
  })
  list.length(files)
}

pub fn events_test() {
  let n =
    round_trip("event", primitive.event_decoder(), primitive.event_to_json)
  assert n >= 7
}

pub fn commands_test() {
  let n =
    round_trip(
      "command",
      primitive.command_decoder(),
      primitive.command_to_json,
    )
  assert n >= 9
}
