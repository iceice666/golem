//// Runs one `claude -p` process. This runs in its own process, never in the
//// core's, so a long run does not stop the core loop. It reports back through
//// `on_line`, and the core writes the records.

import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import golem/claude
import golem/config
import golem/openai
import golem/openai_auth
import golem/value.{type Value}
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

@external(erlang, "golem_port_ffi", "unique_id")
pub fn new_session_id() -> String

/// Stop a run that is going on: its program is killed.
@external(erlang, "golem_port_ffi", "stop")
pub fn stop(run: process.Pid) -> Nil

/// Something that happened in a run, while it runs.
pub type Progress {
  Delta(text: String)
  Step(kind: String, data: Value)
}

/// Run `argv` with `prompt` on standard input. Lines that `claude` prints are
/// read as they come; `on_progress` gets the deltas and steps. Returns the
/// final result, or an error with what the program printed.
fn run(
  backend: config.Backend,
  argv: List(String),
  prompt: String,
  cwd: String,
  prompt_path: String,
  timeout_ms: Int,
  on_progress: fn(Progress) -> Nil,
) -> Result(claude.Final, String) {
  // The program runs in `cwd`, so every path it gets must be absolute.
  let cwd = absolute(cwd)
  use _ <- result.try(
    simplifile.create_directory_all(cwd)
    |> result.replace_error("cannot make the folder " <> cwd),
  )
  use _ <- result.try(
    simplifile.write(prompt_path, prompt)
    |> result.replace_error("cannot write " <> prompt_path),
  )
  // Lines that are not progress are kept here until the run ends. Only this
  // process sends and receives on it.
  let kept = process.new_subject()
  let outcome =
    port_run(argv, prompt_path, cwd, backend.env, timeout_ms, fn(line) {
      case claude.read_line(line) {
        claude.Delta(text) -> on_progress(Delta(text))
        claude.Step(kind, data) -> on_progress(Step(kind, data))
        claude.Done(final) -> process.send(kept, Ok(final))
        claude.NotJson(text) -> process.send(kept, Error(text))
        claude.Ignored -> Nil
      }
    })
  let _ = simplifile.delete(prompt_path)
  let lines = drain(kept, [])
  let final = list.find_map(lines, fn(l) { l })
  let printed =
    lines
    |> list.filter_map(fn(l) {
      case l {
        Error(text) -> Ok(text)
        Ok(_) -> Error(Nil)
      }
    })
    |> string.join("\n")
    |> string.slice(0, 2000)
  case outcome, final {
    Error(reason), _ -> Error(reason <> tail(printed))
    Ok(_), Ok(final) -> Ok(final)
    Ok(status), Error(Nil) ->
      Error(
        "claude exited with status "
        <> string.inspect(status)
        <> " and no result"
        <> tail(printed),
      )
  }
}

fn tail(printed: String) -> String {
  case printed {
    "" -> ""
    _ -> ": " <> printed
  }
}

fn drain(
  subject: process.Subject(Result(claude.Final, String)),
  acc: List(Result(claude.Final, String)),
) {
  case process.receive(subject, 0) {
    Ok(line) -> drain(subject, [line, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}

/// One `Infer` of the core itself (the reviewers, picking memory): on the
/// OpenAI backend when it is set and logged in, otherwise `claude -p`.
pub fn infer(
  backend: config.Backend,
  system: String,
  prompt: String,
  output: Option(Value),
) -> Result(claude.Final, String) {
  case backend.openai {
    Some(o) ->
      case openai_auth.logged_in(o) {
        True ->
          openai.infer(
            o,
            o.model,
            system,
            prompt,
            output,
            backend.infer_timeout_ms,
          )
        False -> infer_claude(backend, system, prompt, output)
      }
    None -> infer_claude(backend, system, prompt, output)
  }
}

/// One `Infer` with `claude -p`: no tools, no session. It runs in an empty
/// folder.
pub fn infer_claude(
  backend: config.Backend,
  system: String,
  prompt: String,
  output: Option(Value),
) -> Result(claude.Final, String) {
  use prompt_path <- result.try(prompt_file(backend))
  run(
    backend,
    claude.infer_args(backend, system, output),
    prompt,
    backend.workspaces <> "/.infer",
    prompt_path,
    backend.infer_timeout_ms,
    fn(_) { Nil },
  )
}

/// One `RunAgent` in the sandbox. Its folder is the session's workspace.
pub fn run_agent(
  backend: config.Backend,
  system: String,
  prompt: String,
  output: Option(Value),
  session: claude.Session,
  tools: claude.ToolServer,
  workspace: String,
  on_progress: fn(Progress) -> Nil,
) -> Result(claude.Final, String) {
  use prompt_path <- result.try(prompt_file(backend))
  let backend =
    config.Backend(..backend, env: list.append(backend.env, claude.agent_env))
  run(
    backend,
    claude.agent_args(backend, system, output, session, tools),
    prompt,
    backend.workspaces <> "/" <> workspace,
    prompt_path,
    backend.run_timeout_ms,
    on_progress,
  )
}

fn trim_slashes(path: String) -> String {
  case string.ends_with(path, "/") && path != "/" {
    True -> trim_slashes(string.drop_end(path, 1))
    False -> path
  }
}

fn absolute(path: String) -> String {
  case string.starts_with(path, "/"), simplifile.current_directory() {
    False, Ok(here) -> here <> "/" <> path
    _, _ -> path
  }
}

/// A new file for one prompt. The prompts live in a folder next to the
/// workspaces, not in them, that only the core's user can open: the sandbox
/// user can write in the workspaces, and could put a link there that makes
/// the core write somewhere else. The name is random, so it cannot be guessed.
fn prompt_file(backend: config.Backend) -> Result(String, String) {
  let dir = trim_slashes(absolute(backend.workspaces)) <> ".prompts"
  use _ <- result.try(
    simplifile.create_directory_all(dir)
    |> result.replace_error("cannot make the folder " <> dir),
  )
  use _ <- result.try(
    simplifile.set_permissions_octal(dir, 0o700)
    |> result.replace_error("cannot make " <> dir <> " private"),
  )
  Ok(dir <> "/" <> new_session_id() <> ".txt")
}

/// The OpenAI backend's own folder, next to the workspaces and not in them:
/// `work/` has its runs' workspaces and `sessions/` its session files. Only
/// the core's user can open it, because its file tools run as the core's
/// user: the sandbox user, who can write in the workspaces, must not be able
/// to change a folder under them (with a link) while they run.
pub fn openai_root(backend: config.Backend) -> String {
  trim_slashes(absolute(backend.workspaces)) <> ".openai"
}

/// Make `openai_root` if it is missing, and make it private.
pub fn make_openai_root(backend: config.Backend) -> Result(String, String) {
  let dir = openai_root(backend)
  use _ <- result.try(
    simplifile.create_directory_all(dir)
    |> result.replace_error("cannot make the folder " <> dir),
  )
  use _ <- result.try(
    simplifile.set_permissions_octal(dir, 0o700)
    |> result.replace_error("cannot make " <> dir <> " private"),
  )
  Ok(dir)
}
