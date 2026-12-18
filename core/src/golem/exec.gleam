//// Run a program and keep what it prints. For git and the plugin build; the
//// backend has its own runner in `agent`.

import gleam/erlang/process
import gleam/list
import gleam/string

@external(erlang, "golem_port_ffi", "run")
fn port_run(
  argv: List(String),
  stdin_path: String,
  cwd: String,
  env: List(#(String, String)),
  timeout_ms: Int,
  on_line: fn(String) -> Nil,
) -> Result(Int, String)

/// Run `argv` in `cwd`, with `env` added to the environment and nothing on
/// standard input. Returns the exit status and the output (standard error
/// included), or an error if it could not start or ran out of time.
pub fn run(
  argv: List(String),
  cwd: String,
  env: List(#(String, String)),
  timeout_ms: Int,
) -> Result(#(Int, String), String) {
  let lines = process.new_subject()
  let outcome =
    port_run(argv, "/dev/null", cwd, env, timeout_ms, process.send(lines, _))
  let output = drain(lines, []) |> string.join("\n")
  case outcome {
    Ok(status) -> Ok(#(status, output))
    Error(reason) -> Error(reason <> last_lines(output))
  }
}

/// Like `run`, but an exit status other than 0 is an error too.
pub fn ok(
  argv: List(String),
  cwd: String,
  env: List(#(String, String)),
  timeout_ms: Int,
) -> Result(String, String) {
  case run(argv, cwd, env, timeout_ms) {
    Ok(#(0, output)) -> Ok(output)
    Ok(#(_, output)) ->
      Error(
        string.join(list.take(argv, 2), " ") <> " failed" <> last_lines(output),
      )
    Error(e) -> Error(e)
  }
}

/// The end of the output, which is where errors are.
pub fn last_lines(output: String) -> String {
  case string.trim(output) {
    "" -> ""
    text -> {
      let lines = string.split(text, "\n")
      let n = list.length(lines)
      ":\n" <> string.join(list.drop(lines, n - 40), "\n")
    }
  }
}

fn drain(subject: process.Subject(String), acc: List(String)) -> List(String) {
  case process.receive(subject, 0) {
    Ok(line) -> drain(subject, [line, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}
