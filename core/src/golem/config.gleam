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
////     [plugins]
////     repo = "golem-plugins.git"   # the plugin repo (bare); made if missing
////
////     [build]                      # building plugins from the plugin repo
////     cargo = "cargo"
////     rustup_home = "~/.rustup"    # default: $HOME/.rustup
////     toolchain = "stable"         # needs the wasm32-unknown-unknown target
////     vendor = "golem-vendor"      # the allowed crates; `gleam run -- vendor`
////     dir = "golem-build"          # one folder per build, deleted after
////     sdk = "../sdk"               # the SDK in the core repo
////     sandbox = "sandbox-exec"     # macOS default; "none" has no isolation
////     timeout_s = 300
////
////     [gmail]                      # gmail.read; `gleam run -- gmail-login`
////     client_file = ""             # the Google OAuth client (Desktop) JSON
////     token_file = "/home/me/golem-gmail.json"  # by gmail-login, 0600;
////                                  # default: $HOME/.config/golem/gmail-token.json
////
////     [openai]                     # a ChatGPT plan through Sign in with
////                                  # ChatGPT; `gleam run -- openai-login`
////     model = "..."                # required: a model the account can use
////     main = false                 # the main conversation uses it
////     token_file = "/home/me/golem-openai.json"  # by openai-login, 0600;
////                                  # default: $HOME/.config/golem/openai-token.json
////     redirect_port = 1455         # the login's callback on 127.0.0.1
////
////     [nodes]                      # the user's machines (see nix/node.nix)
////     run_timeout_s = 7200         # one task of a work session
////     [nodes.framework]            # one table per node, by its name
////     token_file = "/run/secrets/golem-node-framework"  # the node's token
////
////     [dev]
////     test_tools = false           # turn on test.read/test.write/test.send

import gleam/bool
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
    repo: String,
    build: Build,
    gmail: Gmail,
    nodes: Nodes,
  )
}

/// Gmail, read-only. The addresses can be changed for tests.
pub type Gmail {
  Gmail(
    client_file: String,
    token_file: String,
    api: String,
    token_url: String,
    auth_url: String,
    timeout_ms: Int,
  )
}

pub fn default_gmail() -> Gmail {
  Gmail(
    client_file: "",
    token_file: home() <> "/.config/golem/gmail-token.json",
    api: "https://gmail.googleapis.com",
    token_url: "https://oauth2.googleapis.com/token",
    auth_url: "https://accounts.google.com/o/oauth2/v2/auth",
    timeout_ms: 20_000,
  )
}

/// The nodes the core accepts: each connects to `GET /node` on the HTTP
/// server with the token in its file. Needs `[http]`.
pub type Nodes {
  Nodes(nodes: List(Node), run_timeout_ms: Int)
}

pub type Node {
  Node(name: String, token_file: String)
}

pub fn default_nodes() -> Nodes {
  Nodes(nodes: [], run_timeout_ms: 7_200_000)
}

pub type Build {
  Build(
    cargo: String,
    rustup_home: String,
    toolchain: String,
    vendor: String,
    dir: String,
    sdk: String,
    sandbox: String,
    timeout_ms: Int,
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
    /// Set and logged in: `Infer` of the core itself, `Infer` with `Api`,
    /// and with `main` the conversation plugin's runs use it.
    openai: Option(OpenAi),
  )
}

/// A ChatGPT plan through Sign in with ChatGPT. The addresses can be
/// changed for tests.
pub type OpenAi {
  OpenAi(
    model: String,
    main: Bool,
    token_file: String,
    auth_url: String,
    api_url: String,
    redirect_port: Int,
  )
}

pub fn default_openai(model: String) -> OpenAi {
  OpenAi(
    model:,
    main: False,
    token_file: home() <> "/.config/golem/openai-token.json",
    auth_url: "https://auth.openai.com",
    api_url: "https://api.openai.com/v1",
    redirect_port: 1455,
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
      openai: None,
    ),
    http: None,
    tools: ToolServer(port: 8741, call_timeout_ms: 60_000),
    push: None,
    proactive_per_day: 10,
    test_tools: False,
    repo: "golem-plugins.git",
    build: default_build(),
    gmail: default_gmail(),
    nodes: default_nodes(),
  )
}

fn default_build() -> Build {
  Build(
    cargo: "cargo",
    rustup_home: home() <> "/.rustup",
    toolchain: "stable",
    vendor: "golem-vendor",
    dir: "golem-build",
    sdk: "../sdk",
    sandbox: case simplifile.is_file("/usr/bin/sandbox-exec") {
      Ok(True) -> "sandbox-exec"
      _ -> ""
    },
    timeout_ms: 300_000,
  )
}

pub fn valid_node_name(name: String) -> Bool {
  name != ""
  && string.length(name) <= 40
  && string.to_graphemes(name)
  |> list.all(fn(c) {
    string.contains("abcdefghijklmnopqrstuvwxyz0123456789-", c)
  })
}

@external(erlang, "golem_config_ffi", "home")
fn home() -> String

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
  let b = default_build()
  use repo <- result.try(string(["plugins", "repo"], "golem-plugins.git"))
  use cargo <- result.try(string(["build", "cargo"], b.cargo))
  use rustup_home <- result.try(string(["build", "rustup_home"], b.rustup_home))
  use toolchain <- result.try(string(["build", "toolchain"], b.toolchain))
  use vendor <- result.try(string(["build", "vendor"], b.vendor))
  use dir <- result.try(string(["build", "dir"], b.dir))
  use sdk <- result.try(string(["build", "sdk"], b.sdk))
  use sandbox <- result.try(string(["build", "sandbox"], b.sandbox))
  use build_s <- result.try(integer(["build", "timeout_s"], 300))
  let g = default_gmail()
  use client_file <- result.try(string(["gmail", "client_file"], g.client_file))
  use token_file <- result.try(string(["gmail", "token_file"], g.token_file))
  use openai <- result.try(case tom.get_table(doc, ["openai"]) {
    Error(tom.NotFound(_)) -> Ok(None)
    Error(e) -> Error(bad(["openai"], e))
    Ok(_) -> {
      use model <- result.try(string(["openai", "model"], ""))
      let o = default_openai(string.trim(model))
      use token_file <- result.try(string(
        ["openai", "token_file"],
        o.token_file,
      ))
      use port <- result.try(integer(["openai", "redirect_port"], 1455))
      use main <- result.try(case tom.get_bool(doc, ["openai", "main"]) {
        Ok(b) -> Ok(b)
        Error(tom.NotFound(_)) -> Ok(False)
        Error(e) -> Error(bad(["openai", "main"], e))
      })
      use <- bool.guard(
        o.model == "",
        Error("openai.model is required: a model the ChatGPT account can use"),
      )
      use <- bool.guard(
        port < 1 || port > 65_535,
        Error("openai.redirect_port: 1 to 65535"),
      )
      Ok(Some(OpenAi(..o, main:, token_file:, redirect_port: port)))
    }
  })
  use node_s <- result.try(integer(["nodes", "run_timeout_s"], 7200))
  use <- bool.guard(
    node_s < 1 || node_s > 4_000_000,
    Error("nodes.run_timeout_s: 1 to 4,000,000 seconds"),
  )
  use nodes <- result.try(case tom.get_table(doc, ["nodes"]) {
    Error(tom.NotFound(_)) -> Ok([])
    Error(e) -> Error(bad(["nodes"], e))
    Ok(table) ->
      dict.to_list(table)
      |> list.filter(fn(pair) { pair.0 != "run_timeout_s" })
      |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
      |> list.try_map(fn(pair) {
        let name = pair.0
        use file <- result.try(string(["nodes", name, "token_file"], ""))
        case valid_node_name(name), file {
          False, _ ->
            Error(
              "nodes."
              <> name
              <> ": a node name is lowercase letters, digits and -",
            )
          _, "" -> Error("nodes." <> name <> ".token_file is required")
          True, file -> Ok(Node(name:, token_file: file))
        }
      })
  })
  Ok(Config(
    nodes: Nodes(nodes:, run_timeout_ms: node_s * 1000),
    gmail: Gmail(..g, client_file:, token_file:),
    repo:,
    build: Build(
      cargo:,
      rustup_home:,
      toolchain:,
      vendor:,
      dir:,
      sdk:,
      sandbox:,
      timeout_ms: build_s * 1000,
    ),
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
      openai:,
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
  <> case b.openai {
    Some(o) ->
      ", openai "
      <> o.model
      <> case o.main {
        True -> " (main conversation)"
        False -> ""
      }
    None -> ""
  }
  <> case config.test_tools {
    True -> ", test tools on"
    False -> ""
  }
}
