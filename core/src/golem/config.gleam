//// The core's settings. They live outside the plugin repo, so the assistant
//// cannot change them. Read from a TOML file (`--config PATH`); every key has
//// a default.
////
////     [backend]
////     claude = "claude"            # path or name of the Claude Code CLI
////     runner = []                  # put before the command, e.g.
////                                  # ["sudo", "-u", "golem-agent", "--"]
////     workspaces = "golem-work"    # one folder per session; the run's cwd
////     allow_shell = false          # give the run Bash; only with a runner
////                                  # that isolates it (see nix/sandbox.nix)
////     model = "claude-opus-5-5"    # optional
////     run_timeout_s = 900
////     infer_timeout_s = 180
////     [backend.env]                # extra environment, e.g.
////     CLAUDE_CONFIG_DIR = "/var/lib/golem-agent/claude"
////
////     [http]                       # leave out to run without HTTP
////     port = 8740                  # POST /share and the cards page
////     token = "..."                # required; sent as a Bearer token
////
////     [tools]                      # the tool server; always on
////     port = 8741                  # 0 picks a free port
////     call_timeout_s = 60          # how long a plugin has to Reply
////
////     [push]                       # leave out to push nothing
////     url = "https://ntfy.example.org/golem"   # the ntfy topic
////     token = ""                   # optional access token
////     click = ""                   # optional: the cards page, for a link
////
////     [gate]
////     proactive_per_day = 10       # FromSystem Tells shown per day
////
////     [dev]
////     test_tools = false           # turn on test.read/test.write/test.send

import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import simplifile
import tom

pub type Config {
  Config(
    backend: Backend,
    http: Option(Http),
    tools: ToolServer,
    push: Option(Push),
    proactive_per_day: Int,
    test_tools: Bool,
  )
}

pub type ToolServer {
  ToolServer(port: Int, call_timeout_ms: Int)
}

pub type Push {
  Push(url: String, token: String, click: String)
}

pub type Backend {
  Backend(
    claude: String,
    runner: List(String),
    env: List(#(String, String)),
    workspaces: String,
    allow_shell: Bool,
    model: Option(String),
    run_timeout_ms: Int,
    infer_timeout_ms: Int,
  )
}

pub type Http {
  Http(port: Int, token: String)
}

pub fn default() -> Config {
  Config(
    backend: Backend(
      claude: "claude",
      runner: [],
      env: [],
      workspaces: "golem-work",
      allow_shell: False,
      model: None,
      run_timeout_ms: 900_000,
      infer_timeout_ms: 180_000,
    ),
    http: None,
    tools: ToolServer(port: 8741, call_timeout_ms: 60_000),
    push: None,
    proactive_per_day: 10,
    test_tools: False,
  )
}

pub fn load(path: String) -> Result(Config, String) {
  use text <- result.try(
    simplifile.read(path) |> result.replace_error("cannot read " <> path),
  )
  parse(text)
}

pub fn parse(text: String) -> Result(Config, String) {
  use doc <- result.try(
    tom.parse(text) |> result.map_error(fn(e) { "TOML: " <> string.inspect(e) }),
  )
  let d = default().backend
  let string = fn(key, fallback) {
    case tom.get_string(doc, key) {
      Ok(s) -> Ok(s)
      Error(tom.NotFound(_)) -> Ok(fallback)
      Error(e) -> Error(bad(key, e))
    }
  }
  let integer = fn(key, fallback) {
    case tom.get_int(doc, key) {
      Ok(n) -> Ok(n)
      Error(tom.NotFound(_)) -> Ok(fallback)
      Error(e) -> Error(bad(key, e))
    }
  }
  use claude <- result.try(string(["backend", "claude"], d.claude))
  use workspaces <- result.try(string(["backend", "workspaces"], d.workspaces))
  use model <- result.try(string(["backend", "model"], ""))
  use run_s <- result.try(integer(["backend", "run_timeout_s"], 900))
  use infer_s <- result.try(integer(["backend", "infer_timeout_s"], 180))
  use allow_shell <- result.try(
    case tom.get_bool(doc, ["backend", "allow_shell"]) {
      Ok(b) -> Ok(b)
      Error(tom.NotFound(_)) -> Ok(False)
      Error(e) -> Error(bad(["backend", "allow_shell"], e))
    },
  )
  use runner <- result.try(case tom.get_array(doc, ["backend", "runner"]) {
    Error(tom.NotFound(_)) -> Ok([])
    Error(e) -> Error(bad(["backend", "runner"], e))
    Ok(items) ->
      list.try_map(items, fn(i) {
        tom.as_string(i) |> result.map_error(bad(["backend", "runner"], _))
      })
  })
  use env <- result.try(case tom.get_table(doc, ["backend", "env"]) {
    Error(tom.NotFound(_)) -> Ok([])
    Error(e) -> Error(bad(["backend", "env"], e))
    Ok(table) ->
      dict.to_list(table)
      |> list.try_map(fn(pair) {
        tom.as_string(pair.1)
        |> result.map(fn(v) { #(pair.0, v) })
        |> result.map_error(bad(["backend", "env", pair.0], _))
      })
  })
  use http <- result.try(case tom.get_table(doc, ["http"]) {
    Error(tom.NotFound(_)) -> Ok(None)
    Error(e) -> Error(bad(["http"], e))
    Ok(_) -> {
      use port <- result.try(integer(["http", "port"], 8740))
      use token <- result.try(string(["http", "token"], ""))
      case string.length(token) < 16 {
        True ->
          Error("http.token is required and must be 16 characters or more")
        False -> Ok(Some(Http(port:, token:)))
      }
    }
  })
  use tool_port <- result.try(integer(["tools", "port"], 8741))
  use call_s <- result.try(integer(["tools", "call_timeout_s"], 60))
  use push <- result.try(case tom.get_table(doc, ["push"]) {
    Error(tom.NotFound(_)) -> Ok(None)
    Error(e) -> Error(bad(["push"], e))
    Ok(_) -> {
      use url <- result.try(string(["push", "url"], ""))
      use token <- result.try(string(["push", "token"], ""))
      use click <- result.try(string(["push", "click"], ""))
      case
        string.starts_with(url, "https://")
        || string.starts_with(url, "http://")
      {
        True -> Ok(Some(Push(url:, token:, click:)))
        False -> Error("push.url must be an http or https address")
      }
    }
  })
  use proactive_per_day <- result.try(integer(["gate", "proactive_per_day"], 10))
  use test_tools <- result.try(case tom.get_bool(doc, ["dev", "test_tools"]) {
    Ok(b) -> Ok(b)
    Error(tom.NotFound(_)) -> Ok(False)
    Error(e) -> Error(bad(["dev", "test_tools"], e))
  })
  Ok(Config(
    tools: ToolServer(port: tool_port, call_timeout_ms: call_s * 1000),
    push:,
    proactive_per_day:,
    test_tools:,
    backend: Backend(
      claude:,
      runner:,
      env:,
      workspaces:,
      allow_shell:,
      model: case model {
        "" -> None
        m -> Some(m)
      },
      run_timeout_ms: run_s * 1000,
      infer_timeout_ms: infer_s * 1000,
    ),
    http:,
  ))
}

fn bad(key: List(String), e: tom.GetError) -> String {
  string.join(key, ".") <> ": " <> string.inspect(e)
}

pub fn describe(config: Config) -> String {
  let b = config.backend
  "backend: "
  <> string.join(list.append(b.runner, [b.claude]), " ")
  <> ", workspaces "
  <> b.workspaces
  <> ", shell "
  <> case b.allow_shell {
    True -> "on"
    False -> "off"
  }
  <> case config.http {
    Some(h) -> ", http on 127.0.0.1:" <> int.to_string(h.port)
    None -> ""
  }
  <> case config.push {
    Some(_) -> ", push on"
    None -> ""
  }
  <> case config.test_tools {
    True -> ", test tools on"
    False -> ""
  }
}
