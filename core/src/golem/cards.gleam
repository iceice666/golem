//// Cards: what the core asks the user. There are three kinds.
////
//// | Kind      | Made when                                  | Answer becomes              |
//// |-----------|--------------------------------------------|-----------------------------|
//// | `ask`     | a plugin returns `AskUser`                 | `UserAction` to the plugin  |
//// | `approve` | the gate asks (an `External` tool, rule 3) | the tool runs, or it fails  |
//// | `unsure`  | the core restarted while an `External` tool ran | redo it, or not        |
//// | `change`  | a proposed plugin version passed the checks | it is loaded, or not       |
//// | `resend`  | a plugin was rolled back                   | events go to it again, or not |
//// | `memory`  | a memory entry needs the user's word       | it becomes active, or not   |
////
//// A card keeps exactly what it showed, and the hash of that. An answer must
//// carry the hash: the user approves what they saw, and nothing else.

import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import golem/store
import golem/value.{type Value}

pub type Kind {
  Ask
  Approve
  Unsure
  Change
  Resend
  Memory
  /// A work session's task ended; only to be seen.
  Work
}

pub type Card {
  Card(
    /// The id of the command that the card is about.
    id: String,
    plugin: String,
    kind: Kind,
    title: String,
    body: String,
    choices: List(String),
    /// For `approve` and `unsure`: the tool, its arguments, where each key
    /// argument came from, and the run's labels.
    details: Value,
  )
}

pub const approve = "批准"

pub const refuse = "拒絕"

pub const redo = "重做"

pub const skip = "不要重做"

pub const resend = "重送"

pub const no_resend = "不要重送"

pub const keep = "記下"

pub const drop = "不要"

pub const seen = "知道了"

pub fn kind_name(kind: Kind) -> String {
  case kind {
    Ask -> "ask"
    Approve -> "approve"
    Unsure -> "unsure"
    Change -> "change"
    Resend -> "resend"
    Memory -> "memory"
    Work -> "work"
  }
}

fn kind_from(name: String) -> Result(Kind, Nil) {
  case name {
    "ask" -> Ok(Ask)
    "approve" -> Ok(Approve)
    "unsure" -> Ok(Unsure)
    "change" -> Ok(Change)
    "resend" -> Ok(Resend)
    "memory" -> Ok(Memory)
    "work" -> Ok(Work)
    _ -> Error(Nil)
  }
}

/// Where the value of a key argument came from. The core decides by
/// matching, not by asking a model.
pub type Source {
  /// The value is in what the user typed in the conversation, as it is.
  /// Shared content does not count.
  YouTyped
  /// The value is an address that the user confirmed in memory. It only
  /// shows on the card: the gate does not read memory.
  InMemory
  /// Anything else: read content, or the assistant's own words.
  Unknown
}

pub fn source_name(source: Source) -> String {
  case source {
    YouTyped -> "你打的"
    InMemory -> "記憶裡確認過的"
    Unknown -> "來源不明"
  }
}

/// The value must be one whole word of what the user typed (or all of it):
/// `bob@x.co` does not count as typed because the user typed `bob@x.com`.
pub fn source_of(
  text: String,
  user_texts: List(String),
  confirmed: List(String),
) -> Source {
  let text = string.trim(text)
  let lower = string.lowercase(text)
  let typed =
    text != ""
    && list.any(user_texts, fn(typed) {
      string.trim(typed) == text || list.contains(words(typed), text)
    })
  case
    typed,
    list.any(confirmed, fn(a) { string.lowercase(string.trim(a)) == lower })
  {
    True, _ -> YouTyped
    False, True if text != "" -> InMemory
    _, _ -> Unknown
  }
}

const separators = [
  "\n", "\t", "，", "。", "、", "；", "：", "！", "？", "「", "」", "『", "』", "（", "）",
  "(", ")", "[", "]", "<", ">", ",", ";", "!", "?", "\"", "'", "　", "=",
]

fn words(text: String) -> List(String) {
  list.fold(separators, text, fn(t, sep) { string.replace(t, sep, " ") })
  |> string.split(" ")
  |> list.map(fn(w) {
    // A word at the end of a sentence keeps no full stop or colon.
    case string.ends_with(w, ".") || string.ends_with(w, ":") {
      True -> string.drop_end(w, 1)
      False -> w
    }
  })
  |> list.filter(fn(w) { w != "" })
}

/// The card that asks to approve a tool.
pub fn approval(
  id: String,
  plugin: String,
  tool: String,
  effect: String,
  rule: Int,
  args: Value,
  key_args: List(String),
  user_texts: List(String),
  confirmed: List(String),
  untrusted: Bool,
) -> Card {
  let sources =
    list.map(key_args, fn(name) {
      let shown = case value.field(args, name) {
        Ok(value.String(s)) -> s
        Ok(other) -> value.to_string(other)
        Error(Nil) -> ""
      }
      value.Object([
        #("arg", value.String(name)),
        #("value", value.String(shown)),
        #(
          "source",
          value.String(source_name(source_of(shown, user_texts, confirmed))),
        ),
      ])
    })
  Card(
    id:,
    plugin:,
    kind: Approve,
    title: plugin <> " 要用 " <> tool,
    body: case untrusted {
      True -> "這一輪讀過不是你寫的內容（不可信）。"
      False -> ""
    },
    choices: [approve, refuse],
    details: value.Object([
      #("tool", value.String(tool)),
      #("effect", value.String(effect)),
      #("rule", value.Int(rule)),
      #("args", args),
      #("sources", value.Array(sources)),
      #("untrusted", value.Bool(untrusted)),
    ]),
  )
}

/// The card for an `External` tool that may or may not have run.
pub fn unsure(id: String, plugin: String, tool: String, args: Value) -> Card {
  Card(
    id:,
    plugin:,
    kind: Unsure,
    title: "不確定 " <> tool <> " 有沒有做完",
    body: "核心重啟的時候，這個動作正在做。它可能做了，也可能沒做。",
    choices: [redo, skip],
    details: value.Object([
      #("tool", value.String(tool)),
      #("args", args),
    ]),
  )
}

fn content(card: Card) -> String {
  json.to_string(
    json.object([
      #("id", json.string(card.id)),
      #("plugin", json.string(card.plugin)),
      #("kind", json.string(kind_name(card.kind))),
      #("title", json.string(card.title)),
      #("body", json.string(card.body)),
      #("choices", json.array(card.choices, json.string)),
      #("details", value.to_json(card.details)),
    ]),
  )
}

pub fn to_stored(card: Card) -> store.StoredCard {
  let text = content(card)
  store.StoredCard(
    id: card.id,
    plugin: card.plugin,
    kind: kind_name(card.kind),
    content: text,
    hash: store.hash(text),
    answer: None,
  )
}

pub fn from_stored(stored: store.StoredCard) -> Result(Card, Nil) {
  use v <- result.try(value.parse(stored.content) |> result.replace_error(Nil))
  use kind <- result.try(kind_from(stored.kind))
  let text = fn(name) {
    case value.field(v, name) {
      Ok(value.String(s)) -> s
      _ -> ""
    }
  }
  let choices = case value.field(v, "choices") {
    Ok(value.Array(items)) ->
      list.filter_map(items, fn(i) {
        case i {
          value.String(s) -> Ok(s)
          _ -> Error(Nil)
        }
      })
    _ -> []
  }
  Ok(Card(
    id: stored.id,
    plugin: stored.plugin,
    kind:,
    title: text("title"),
    body: text("body"),
    choices:,
    details: value.field(v, "details") |> result.unwrap(value.Null),
  ))
}

/// The one line that a push shows on the lock screen. The full content is
/// only in Golem.
pub fn push_line(card: Card) -> String {
  case card.kind {
    Ask -> card.plugin <> "：" <> first_line(card.title)
    Approve -> card.title <> "，等你批准"
    Unsure -> card.title
    Change -> card.title <> "，等你批准"
    Resend -> card.title
    Memory -> card.title
    Work -> card.title
  }
}

pub fn first_line(text: String) -> String {
  case string.split(string.trim(text), "\n") {
    [line, ..] -> string.slice(line, 0, 120)
    [] -> ""
  }
}

/// The card as plain text, for the development shell.
pub fn to_text(card: Card, hash: String) -> String {
  let lines = [
    "[" <> card.id <> "] " <> card.title,
    card.body,
    ..detail_lines(card)
  ]
  list.filter(lines, fn(l) { l != "" })
  |> list.append([
    "choices: " <> string.join(card.choices, " / "),
    "hash: " <> string.slice(hash, 0, 12),
  ])
  |> string.join("\n  ")
}

fn detail_lines(card: Card) -> List(String) {
  let d = card.details
  let args = case value.field(d, "args") {
    Ok(a) -> ["args: " <> value.to_string(a)]
    Error(Nil) -> []
  }
  let sources = case value.field(d, "sources") {
    Ok(value.Array(items)) ->
      list.map(items, fn(s) {
        let f = fn(name) {
          case value.field(s, name) {
            Ok(value.String(t)) -> t
            _ -> ""
          }
        }
        // The value is JSON-quoted, so it cannot draw a line of its own.
        f("arg")
        <> " = "
        <> value.to_string(value.String(f("value")))
        <> "（"
        <> f("source")
        <> "）"
      })
    _ -> []
  }
  list.append(args, sources)
}

// ------------------------------------------------------------------- page

/// The cards page. It has no script, and every text is escaped: card bodies
/// can hold text that the user did not write.
pub fn page(
  cards: List(#(Card, String)),
  held: List(#(String, String, String)),
  live: List(#(String, String)),
  plugins: List(#(String, String)),
  error: Option(String),
) -> String {
  let error_html = case error {
    Some(e) -> "<p class=error>" <> escape(e) <> "</p>"
    None -> ""
  }
  let held_html = case held {
    [] -> ""
    _ ->
      "<h2>先留著的訊息</h2><ul>"
      <> string.concat(
        list.map(held, fn(h) {
          "<li><b>" <> escape(h.1) <> "</b> " <> escape(h.2) <> "</li>"
        }),
      )
      <> "</ul><form method=post action=/seen>"
      <> string.concat(list.map(held, fn(h) { hidden("seen", h.0) }))
      <> "<button>已讀</button></form>"
  }
  let cards_html = case cards {
    [] -> "<p>沒有在等你的卡片。</p>"
    _ -> string.concat(list.map(cards, card_html(_, live)))
  }
  let plugins_html = case plugins {
    [] -> ""
    _ ->
      "<h2>Plugin</h2><p class=meta>退回：換回上一版和那時的狀態。</p><ul>"
      <> string.concat(
        list.map(plugins, fn(p) {
          "<li><form method=post action=/rollback><b>"
          <> escape(p.0)
          <> "</b> <span class=meta>"
          <> escape(p.1)
          <> "</span> "
          <> hidden("plugin", p.0)
          <> hidden("version", p.1)
          <> "<button>退回</button></form></li>"
        }),
      )
      <> "</ul>"
  }
  shell(
    "Golem",
    "<p><a href=/memory>記憶</a> · <a href=/sessions>工作階段</a> · <a href=/views>畫面</a></p>"
      <> error_html
      <> held_html
      <> "<h2>在等你的卡片</h2>"
      <> cards_html
      <> plugins_html,
  )
}

fn card_html(pair: #(Card, String), live: List(#(String, String))) -> String {
  let #(card, hash) = pair
  let details = detail_lines(card)
  "<section><h3>"
  <> escape(card.title)
  <> "</h3><p class=meta>"
  <> escape(card.plugin <> " · " <> card.id)
  <> "</p>"
  <> case card.body {
    "" -> ""
    body -> "<p class=body>" <> escape(body) <> "</p>"
  }
  // Live text (the shadow's counts) is not part of what the hash covers.
  <> case list.key_find(live, card.id) {
    Ok(text) -> "<p class=live>" <> escape(text) <> "</p>"
    Error(Nil) -> ""
  }
  <> case details {
    [] -> ""
    _ -> "<pre>" <> escape(string.join(details, "\n")) <> "</pre>"
  }
  <> "<form method=post action=/answer>"
  <> hidden("card", card.id)
  <> hidden("hash", hash)
  <> string.concat(
    list.map(card.choices, fn(c) {
      "<button name=choice value=\""
      <> escape(c)
      <> "\">"
      <> escape(c)
      <> "</button> "
    }),
  )
  <> "</form></section>"
}

pub fn login_page(error: Option(String)) -> String {
  shell(
    "Golem",
    case error {
      Some(e) -> "<p class=error>" <> escape(e) <> "</p>"
      None -> ""
    }
      <> "<form method=post action=/login><label>Token <input type=password name=token autocomplete=current-password></label> <button>登入</button></form>",
  )
}

pub fn shell(title: String, body: String) -> String {
  "<!doctype html><html lang=zh-Hant><head><meta charset=utf-8><meta name=viewport content=\"width=device-width,initial-scale=1\"><title>"
  <> escape(title)
  <> "</title><style>body{font:16px/1.5 system-ui,sans-serif;max-width:40rem;margin:1rem auto;padding:0 1rem}section{border:1px solid #ccc;border-radius:8px;padding:.5rem 1rem;margin:1rem 0}pre{white-space:pre-wrap;background:#f4f4f4;padding:.5rem}.meta{color:#666;font-size:.85rem}.error{color:#b00}.body,.live{white-space:pre-wrap}.live{background:#eef6ff;padding:.5rem}button{font-size:1rem;margin:.25rem}</style></head><body><h1>Golem</h1>"
  <> body
  <> "</body></html>"
}

pub fn hidden(name: String, v: String) -> String {
  "<input type=hidden name=" <> name <> " value=\"" <> escape(v) <> "\">"
}

pub fn escape(text: String) -> String {
  text
  |> string.replace("&", "&amp;")
  |> string.replace("<", "&lt;")
  |> string.replace(">", "&gt;")
  |> string.replace("\"", "&quot;")
  |> string.replace("'", "&#39;")
}
