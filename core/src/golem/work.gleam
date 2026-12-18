//// Work sessions on the user's machines (the spec's 「節點與工作階段」).
////
//// A node is `golem-node` on one of the user's machines. It connects to the
//// core over a WebSocket (`GET /node` on the HTTP server) with its token;
//// the core knows it by that token, not by any name it sends. The core
//// sends it a folder, an instruction, a task and a backend session to start
//// or resume. The node decides the rest from its own config (the program,
//// the tools, the permission mode, the folders it may use), and sends back
//// every line the program prints, then the end.
////
//// A work session has a topic, a node, a folder and one backend session:
//// each new task resumes it. Golem does not gate what happens inside; it
//// asks before a session starts (`session.start` is External), logs every
//// line, and when a task ends, it makes an event (`FeedItem` on the feed
//// `sessions`) and a card in the main conversation.
////
//// Messages, as JSON text frames:
////
//// | From | `type`  | Fields                                                  |
//// |------|---------|---------------------------------------------------------|
//// | node | `hello` | `name`, `folders`, `backends`, `version`               |
//// | core | `start` | `run`, `folder`, `system`, `prompt`, `session`, `resume` |
//// | node | `line`  | `run`, `line` (one line the program printed)           |
//// | core | `stop`  | `run`                                                   |
//// | node | `ended` | `run`, `code` (or null), `error` (or null)             |

import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import golem/cards
import golem/memory
import golem/store
import golem/value

/// What the core sends a node.
pub type ToNode {
  Start(
    run: String,
    folder: String,
    system: String,
    prompt: String,
    session: String,
    resume: Bool,
  )
  Stop(run: String)
  /// Another connection of the same node took over.
  Close
}

/// What a node sends the core.
pub type FromNode {
  Hello(folders: List(String), backends: List(String))
  Line(run: String, line: String)
  Ended(run: String, code: Option(Int), error: Option(String))
  /// "I am here": every 20 seconds, so a connection that went quiet (a
  /// machine asleep, a network gone) is noticed.
  Beat
}

pub fn encode(message: ToNode) -> String {
  case message {
    Start(run:, folder:, system:, prompt:, session:, resume:) ->
      json.object([
        #("type", json.string("start")),
        #("run", json.string(run)),
        #("folder", json.string(folder)),
        #("system", json.string(system)),
        #("prompt", json.string(prompt)),
        #("session", json.string(session)),
        #("resume", json.bool(resume)),
      ])
    Stop(run:) ->
      json.object([#("type", json.string("stop")), #("run", json.string(run))])
    Close -> json.object([#("type", json.string("close"))])
  }
  |> json.to_string
}

pub fn decode(text: String) -> Result(FromNode, String) {
  let decoder = {
    use kind <- decode.field("type", decode.string)
    case kind {
      "hello" -> {
        use folders <- decode.field("folders", decode.list(decode.string))
        use backends <- decode.optional_field(
          "backends",
          [],
          decode.list(decode.string),
        )
        decode.success(Hello(folders:, backends:))
      }
      "line" -> {
        use run <- decode.field("run", decode.string)
        use line <- decode.field("line", decode.string)
        decode.success(Line(run:, line:))
      }
      "ended" -> {
        use run <- decode.field("run", decode.string)
        use code <- decode.optional_field(
          "code",
          None,
          decode.optional(decode.int),
        )
        use error <- decode.optional_field(
          "error",
          None,
          decode.optional(decode.string),
        )
        decode.success(Ended(run:, code:, error:))
      }
      "beat" -> decode.success(Beat)
      _ -> decode.failure(Hello([], []), "a message type")
    }
  }
  json.parse(text, decoder)
  |> result_text
}

fn result_text(r: Result(a, json.DecodeError)) -> Result(a, String) {
  case r {
    Ok(v) -> Ok(v)
    Error(e) -> Error("not a node message: " <> string.inspect(e))
  }
}

// ---------------------------------------------------------------- folders

/// A folder the core asks for: absolute, with no `.` or `..` part, and the
/// same as or below one the node said it has. The node checks again on its
/// own machine (symlinks and all); this check is so the card and the error
/// come before anything is sent.
pub fn folder_ok(
  folder: String,
  folders: List(String),
) -> Result(String, String) {
  let parts = string.split(folder, "/")
  case
    string.starts_with(folder, "/"),
    list.any(parts, fn(p) { p == "." || p == ".." }),
    string.length(folder) <= 1000 && !memory.has_control(folder)
  {
    False, _, _ -> Error("the folder must be an absolute path")
    _, True, _ -> Error("the folder must not have . or .. in it")
    _, _, False -> Error("the folder is too long or has control characters")
    True, False, True -> {
      let clean = trim_end(folder)
      case
        list.any(folders, fn(f) {
          let f = trim_end(f)
          clean == f || string.starts_with(clean, f <> "/") || f == "/"
        })
      {
        True -> Ok(clean)
        False ->
          Error(
            folder
            <> " is not in the node's folders: "
            <> string.join(folders, ", "),
          )
      }
    }
  }
}

fn trim_end(path: String) -> String {
  case string.ends_with(path, "/") && path != "/" {
    True -> trim_end(string.drop_end(path, 1))
    False -> path
  }
}

/// The last part of a folder, for a topic's default name.
pub fn base_name(folder: String) -> String {
  string.split(trim_end(folder), "/")
  |> list.last
  |> option.from_result
  |> option.unwrap(folder)
}

// ----------------------------------------------------------------- words

/// The instruction a session gets, added to the backend's own.
pub const system =
  "你是 Golem 在使用者的這台機器上開的工作階段。照交代的事做。做完用幾句話說明：做了什麼、改了哪些檔案、還有什麼沒做或要使用者決定。"

pub const feed = "sessions"

/// A card's text for a task that ended. The result is the session's own
/// words: shown, not acted on.
pub fn ended_card(
  topic: store.Topic,
  session: store.WorkSession,
  run: store.WorkRun,
) -> cards.Card {
  let ok = run.status == "done"
  cards.Card(
    id: "work/" <> run.id,
    plugin: "sessions",
    kind: cards.Work,
    title: case ok {
      True -> "工作階段做完了：" <> topic.name
      False -> "工作階段沒有完成：" <> topic.name
    },
    body: [
      "機器：" <> session.node,
      "資料夾：" <> session.folder,
      "工作階段：" <> session.id <> "（" <> run.id <> "）",
      "交代的事：" <> cut(run.task, 500),
      case ok {
        True -> "結果（工作階段自己說的）：\n" <> cut(run.result, 3000)
        False -> "原因：" <> cut(run.result, 1000)
      },
    ]
      |> string.join("\n"),
    choices: [cards.seen],
    details: value.Object([
      #("session", value.String(session.id)),
      #("run", value.String(run.id)),
    ]),
  )
}

/// Text from a machine, fit to show: no control or direction characters
/// (they could rewrite the user's terminal), except new lines.
pub fn clean(text: String) -> String {
  string.split(text, "\n")
  |> list.map(fn(line) {
    string.to_graphemes(line)
    |> list.filter(fn(g) { !memory.has_control(g) })
    |> string.concat
  })
  |> string.join("\n")
}

pub fn cut(text: String, n: Int) -> String {
  let text = clean(text)
  case string.length(text) > n {
    True -> string.slice(text, 0, n) <> "…"
    False -> text
  }
}

/// The feed item for a task that ended.
pub fn ended_item(
  topic: store.Topic,
  session: store.WorkSession,
  run: store.WorkRun,
) -> value.Value {
  value.Object([
    #("session", value.String(session.id)),
    #("run", value.String(run.id)),
    #("topic", value.String(topic.name)),
    #("node", value.String(session.node)),
    #("folder", value.String(session.folder)),
    #("task", value.String(run.task)),
    #("status", value.String(run.status)),
    #("result", value.String(cut(run.result, 20_000))),
  ])
}

/// A session as `session.read` gives it.
pub fn session_value(
  topic: store.Topic,
  session: store.WorkSession,
  runs: List(store.WorkRun),
) -> value.Value {
  value.Object([
    #("session", value.String(session.id)),
    #("topic", value.String(topic.name)),
    #("node", value.String(session.node)),
    #("folder", value.String(session.folder)),
    #("status", value.String(session.status)),
    #(
      "runs",
      value.Array(
        list.map(runs, fn(r) {
          value.Object([
            #("run", value.String(r.id)),
            #("task", value.String(cut(r.task, 2000))),
            #("by", value.String(r.by)),
            #("status", value.String(r.status)),
            #("started", value.String(r.started)),
            #("ended", value.String(r.ended)),
            #("result", value.String(cut(r.result, 8000))),
          ])
        }),
      ),
    ),
  ])
}

/// Every topic and its sessions, for the shell.
pub fn overview(
  store: store.Store,
  connected: List(#(String, List(String))),
) -> String {
  let nodes = case connected {
    [] -> ["沒有連上的節點"]
    _ ->
      list.map(connected, fn(n) { "節點 " <> n.0 <> "：" <> string.join(n.1, "、") })
  }
  let sessions = store.work_sessions(store)
  let topics =
    store.topics(store)
    |> list.map(fn(t) {
      let lines =
        sessions
        |> list.filter(fn(s) { s.topic == t.id })
        |> list.map(fn(s) {
          let last = store.work_runs(store, s.id) |> list.last
          "  "
          <> s.id
          <> " "
          <> s.node
          <> ":"
          <> s.folder
          <> " · "
          <> s.status
          <> case last {
            Ok(r) -> " · " <> cut(one_line(r.task), 60)
            Error(Nil) -> ""
          }
        })
      [
        "主題 "
          <> t.name
          <> "（"
          <> t.id
          <> "，"
          <> t.node
          <> ":"
          <> t.folder
          <> "）",
        ..lines
      ]
    })
    |> list.flatten
  list.append(nodes, topics) |> string.join("\n")
}

fn one_line(text: String) -> String {
  string.replace(text, "\n", " ")
}

/// How long a task may run, as words.
pub fn minutes(ms: Int) -> String {
  int.to_string(ms / 60_000) <> " 分鐘"
}

/// Keep one log record readable: a line past 64 KiB is cut.
pub fn step_data(line: String) -> value.Value {
  case value.parse(line) {
    Ok(v) ->
      case string.length(line) > 65_536 {
        True -> value.Object([#("cut", value.String(cut(line, 65_536)))])
        False -> v
      }
    Error(_) -> value.Object([#("printed", value.String(cut(line, 65_536)))])
  }
}

pub fn some_text(o: Option(String)) -> String {
  case o {
    Some(t) -> t
    None -> ""
  }
}
