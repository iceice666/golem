//// The Claude Code CLI (`claude -p`) as a backend: the flags the core starts
//// it with, and how the core reads what it prints.
////
//// The flags shut out everything that is not Golem's (checked with real runs,
//// 2026-12-18). `--bare` is not used: it never reads the OAuth login, so it
//// cannot run on the subscription.
////
//// - `Infer`: `--safe-mode` skips CLAUDE.md, skills, plugins, hooks and MCP
////   servers but keeps the login; `--setting-sources ""` skips the user's
////   settings; `--strict-mcp-config` and `--disallowedTools mcp__*` keep out
////   MCP servers configured elsewhere.
//// - `RunAgent`: `--safe-mode` also turns off the servers of `--mcp-config`,
////   so the run could not reach Golem's tool server. It uses instead
////   `--setting-sources ""` (no user settings, so no hooks or plugins from
////   them), `--disable-slash-commands` (no skills or commands),
////   `--strict-mcp-config` with Golem's server only, and the environment
////   variable `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`. A real run with these saw
////   no CLAUDE.md (the user's or a parent folder's), no memory and no hooks.

import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import golem/config
import golem/value.{type Value}

const infer_flags = [
  "-p", "--safe-mode", "--setting-sources", "", "--strict-mcp-config",
  "--disallowedTools", "mcp__*",
]

/// Environment for a `RunAgent`; see the top of this module.
pub const agent_env = [#("CLAUDE_CODE_DISABLE_AUTO_MEMORY", "1")]

/// The name of Golem's MCP server in the run. The backend calls its tools
/// `mcp__golem__<name>`.
pub const server_name = "golem"

/// Where a run reaches the tool server, and its token.
pub type ToolServer {
  ToolServer(url: String, token: String)
}

/// The flags of one `Infer`: no tools, no session, one JSON result.
pub fn infer_args(
  backend: config.Backend,
  system: String,
  output: Option(Value),
) -> List(String) {
  list.flatten([
    backend.runner,
    [backend.claude],
    infer_flags,
    ["--tools", "", "--no-session-persistence"],
    ["--system-prompt", system, "--output-format", "json"],
    schema_flag(output),
    model_flag(backend),
  ])
}

pub type Session {
  /// Start a new backend session with this id.
  NewSession(id: String)
  /// Continue a backend session.
  Resume(id: String)
}

/// The flags of one `RunAgent` in the sandbox. The backend keeps only file
/// tools and, if the config allows it, the shell. Everything else goes
/// through Golem's tool server.
pub fn agent_args(
  backend: config.Backend,
  system: String,
  output: Option(Value),
  session: Session,
  tools: ToolServer,
) -> List(String) {
  let mcp =
    json.object([
      #(
        "mcpServers",
        json.object([
          #(
            server_name,
            json.object([
              #("type", json.string("http")),
              #("url", json.string(tools.url)),
              #(
                "headers",
                json.object([
                  #("Authorization", json.string("Bearer " <> tools.token)),
                ]),
              ),
            ]),
          ),
        ]),
      ),
    ])
  let #(builtin, mode) = case backend.allow_shell {
    // Without a runner that isolates the run, Bash would run as the user.
    True -> #("Read,Write,Edit,Glob,Grep,Bash", "bypassPermissions")
    // `acceptEdits` allows file edits in the run's folder. Anything else
    // would need a person to approve it, and `-p` has none, so it is refused.
    False -> #("Read,Write,Edit,Glob,Grep", "acceptEdits")
  }
  list.flatten([
    backend.runner,
    [backend.claude],
    ["-p", "--setting-sources", "", "--disable-slash-commands"],
    ["--strict-mcp-config", "--mcp-config", json.to_string(mcp)],
    // Every tool of Golem's server may run; the core's gate decides.
    ["--allowedTools", "mcp__" <> server_name],
    ["--tools", builtin, "--permission-mode", mode],
    ["--system-prompt", system],
    [
      "--output-format",
      "stream-json",
      "--verbose",
      "--include-partial-messages",
    ],
    case session {
      NewSession(id) -> ["--session-id", id]
      Resume(id) -> ["--resume", id]
    },
    schema_flag(output),
    model_flag(backend),
  ])
}

fn schema_flag(output: Option(Value)) -> List(String) {
  case output {
    Some(schema) -> ["--json-schema", value.to_string(schema)]
    None -> []
  }
}

fn model_flag(backend: config.Backend) -> List(String) {
  case backend.model {
    Some(m) -> ["--model", m]
    None -> []
  }
}

// ------------------------------------------------------------------ output

/// One line that the CLI printed, read.
pub type Line {
  /// A piece of the reply while it is written.
  Delta(text: String)
  /// One step of the run, for the `AgentStep` record.
  Step(kind: String, data: Value)
  /// The last line: the result of the run.
  Done(Final)
  /// A line the core does not use (status, rate limits, partial events).
  Ignored
  /// A line that is not JSON, for example a message on standard error.
  NotJson(text: String)
}

pub type Final {
  Final(
    text: String,
    structured: Option(Value),
    session: String,
    is_error: Bool,
    /// The CLI could not find the session to resume.
    session_lost: Bool,
    errors: List(String),
    usage: Value,
  )
}

pub fn read_line(line: String) -> Line {
  case value.parse(line) {
    Error(_) -> NotJson(line)
    Ok(v) -> {
      let str = fn(path) { get_string(v, path) }
      case str(["type"]) {
        "result" -> Done(read_final(v))
        "stream_event" ->
          case str(["event", "delta", "type"]) {
            "text_delta" -> Delta(str(["event", "delta", "text"]))
            _ -> Ignored
          }
        "system" ->
          case str(["subtype"]) {
            "init" ->
              Step(
                "init",
                value.Object([
                  #("session", value.String(str(["session_id"]))),
                  #("model", value.String(str(["model"]))),
                  #("tools", get(v, ["tools"])),
                  #("mcp_servers", get(v, ["mcp_servers"])),
                ]),
              )
            _ -> Ignored
          }
        "assistant" -> Step("assistant", get(v, ["message", "content"]))
        "user" -> Step("tool_result", get(v, ["message", "content"]))
        _ -> Ignored
      }
    }
  }
}

fn read_final(v: Value) -> Final {
  let errors = case get(v, ["errors"]) {
    value.Array(items) ->
      list.filter_map(items, fn(i) {
        case i {
          value.String(s) -> Ok(s)
          _ -> Error(Nil)
        }
      })
    _ -> []
  }
  Final(
    text: get_string(v, ["result"]),
    structured: case get(v, ["structured_output"]) {
      value.Null -> None
      s -> Some(s)
    },
    session: get_string(v, ["session_id"]),
    is_error: get(v, ["is_error"]) == value.Bool(True),
    session_lost: get_string(v, ["startup_failure_reason"])
      == "resume_target_not_found",
    errors:,
    usage: value.Object([
      #("usage", get(v, ["usage"])),
      #("cost_usd", get(v, ["total_cost_usd"])),
      #("duration_ms", get(v, ["duration_ms"])),
      #("turns", get(v, ["num_turns"])),
    ]),
  )
}

fn get(v: Value, path: List(String)) -> Value {
  case path {
    [] -> v
    [key, ..rest] ->
      case value.field(v, key) {
        Ok(inner) -> get(inner, rest)
        Error(Nil) -> value.Null
      }
  }
}

fn get_string(v: Value, path: List(String)) -> String {
  case get(v, path) {
    value.String(s) -> s
    _ -> ""
  }
}

/// The result of `--output-format json` (one object, for `Infer`).
pub fn read_json_result(text: String) -> Result(Final, String) {
  text
  |> string.split("\n")
  |> list.reverse
  |> list.find_map(fn(line) {
    case read_line(line) {
      Done(final) -> Ok(final)
      _ -> Error(Nil)
    }
  })
  |> result.replace_error(
    "the CLI printed no result: " <> string.slice(text, 0, 500),
  )
}

/// The parts of the result that go into the `AgentStep` record.
pub fn final_to_json(final: Final) -> json.Json {
  json.object([
    #("session", json.string(final.session)),
    #("is_error", json.bool(final.is_error)),
    #("errors", json.array(final.errors, json.string)),
    #("usage", value.to_json(final.usage)),
  ])
}
