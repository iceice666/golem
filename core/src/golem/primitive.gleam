//// The two primitive types: the `Event` that a plugin gets, and the
//// `Command` that it returns. The JSON format is defined in `schema/`.

import gleam/dynamic/decode.{type Decoder}
import gleam/json.{type Json}
import gleam/option.{type Option, None}
import golem/value.{type Value}

pub type EventId =
  Int

pub type CommandId =
  String

pub type CallId =
  String

pub type ConversationId =
  String

pub type ToolId =
  String

pub type PluginId =
  String

/// An RFC 3339 time in UTC.
pub type Timestamp =
  String

/// The name of the main conversation.
pub const main = "main"

// ------------------------------------------------------------------ Event

pub type Event {
  Event(
    id: EventId,
    /// The event that caused this one. `None` means this event starts a chain.
    cause: Option(EventId),
    /// Where the chain of causes started.
    origin: Origin,
    /// When it happened. This is the only way for a plugin to know the time.
    at: Timestamp,
    body: EventBody,
  )
}

pub type Origin {
  FromUser
  FromSystem
}

pub type EventBody {
  /// `text` is what the user typed. `shared` is what they shared into Golem
  /// from another app. The core keeps the two apart: the shared part was not
  /// written by the user, so its source is `SharedByUser`.
  UserMessage(
    conversation: ConversationId,
    text: String,
    shared: Option(Shared),
  )
  UserAction(source: ActionSource, value: Value)
  ToolCalled(call: CallId, tool: String, args: Value)
  CommandDone(command: CommandId, result: Result(Value, String))
  TimerFired(name: String, payload: Value)
  FeedItem(feed: String, item: Value)
  Emitted(topic: String, payload: Value)
}

/// Content shared from another app (Web Share Target). Every field may be absent.
pub type Shared {
  Shared(title: Option(String), text: Option(String), url: Option(String))
}

pub type ActionSource {
  FromCard(card: CommandId)
  FromView(action: String)
}

// ---------------------------------------------------------------- Command

pub type Command {
  UseTool(tool: ToolId, args: Value)
  RunAgent(run: AgentRun)
  AskUser(card: Card)
  Tell(conversation: ConversationId, text: String)
  SetTimer(name: String, at: Timestamp, payload: Value)
  Emit(topic: String, payload: Value)
  Reply(call: CallId, result: Value)
  Query(plugin: PluginId, name: String, args: Value)
  Infer(context: List(ContextItem), output: Option(Value), via: Provider)
}

pub type AgentRun {
  AgentRun(
    backend: Backend,
    context: List(ContextItem),
    tools: List(ToolId),
    output: Option(Value),
    place: Place,
    session: Option(String),
    stream_to: Option(ConversationId),
  )
}

pub type Backend {
  ClaudeCode
  Codex
}

pub type Place {
  Sandbox
  OnNode(node: String, path: String)
}

pub type ContextItem {
  Instruction(text: String)
  History(conversation: ConversationId, budget: Int)
  Memory(select: MemorySelect)
  EventContent(event: EventId)
}

pub type MemorySelect {
  Auto
  Topics(topics: List(String))
}

pub type Provider {
  ClaudeCli
  CodexCli
  Api(model: String)
}

pub type Card {
  Card(title: String, body: String, choices: List(String))
}

/// The name of a command's variant, as it appears in the JSON `type` field.
pub fn command_name(command: Command) -> String {
  case command {
    UseTool(..) -> "UseTool"
    RunAgent(..) -> "RunAgent"
    AskUser(..) -> "AskUser"
    Tell(..) -> "Tell"
    SetTimer(..) -> "SetTimer"
    Emit(..) -> "Emit"
    Reply(..) -> "Reply"
    Query(..) -> "Query"
    Infer(..) -> "Infer"
  }
}

pub fn event_name(body: EventBody) -> String {
  case body {
    UserMessage(..) -> "UserMessage"
    UserAction(..) -> "UserAction"
    ToolCalled(..) -> "ToolCalled"
    CommandDone(..) -> "CommandDone"
    TimerFired(..) -> "TimerFired"
    FeedItem(..) -> "FeedItem"
    Emitted(..) -> "Emitted"
  }
}

// ------------------------------------------------------------ JSON: write

fn tagged(name: String, fields: List(#(String, Json))) -> Json {
  json.object([#("type", json.string(name)), ..fields])
}

fn v(value: Value) -> Json {
  value.to_json(value)
}

pub fn event_to_json(event: Event) -> Json {
  json.object([
    #("id", json.int(event.id)),
    #("cause", json.nullable(event.cause, json.int)),
    #("origin", origin_to_json(event.origin)),
    #("at", json.string(event.at)),
    #("body", body_to_json(event.body)),
  ])
}

pub fn origin_to_json(origin: Origin) -> Json {
  case origin {
    FromUser -> json.string("FromUser")
    FromSystem -> json.string("FromSystem")
  }
}

pub fn result_to_json(result: Result(Value, String)) -> Json {
  case result {
    Ok(value) -> json.object([#("ok", v(value))])
    Error(text) -> json.object([#("error", json.string(text))])
  }
}

pub fn body_to_json(body: EventBody) -> Json {
  let name = event_name(body)
  case body {
    UserMessage(conversation, text, shared) ->
      tagged(name, [
        #("conversation", json.string(conversation)),
        #("text", json.string(text)),
        #("shared", json.nullable(shared, shared_to_json)),
      ])
    UserAction(source, value) ->
      tagged(name, [
        #("source", case source {
          FromCard(card) -> tagged("Card", [#("card", json.string(card))])
          FromView(action) -> tagged("View", [#("action", json.string(action))])
        }),
        #("value", v(value)),
      ])
    ToolCalled(call, tool, args) ->
      tagged(name, [
        #("call", json.string(call)),
        #("tool", json.string(tool)),
        #("args", v(args)),
      ])
    CommandDone(command, result) ->
      tagged(name, [
        #("command", json.string(command)),
        #("result", result_to_json(result)),
      ])
    TimerFired(timer, payload) ->
      tagged(name, [#("name", json.string(timer)), #("payload", v(payload))])
    FeedItem(feed, item) ->
      tagged(name, [#("feed", json.string(feed)), #("item", v(item))])
    Emitted(topic, payload) ->
      tagged(name, [#("topic", json.string(topic)), #("payload", v(payload))])
  }
}

fn shared_to_json(shared: Shared) -> Json {
  json.object([
    #("title", json.nullable(shared.title, json.string)),
    #("text", json.nullable(shared.text, json.string)),
    #("url", json.nullable(shared.url, json.string)),
  ])
}

pub fn command_to_json(command: Command) -> Json {
  let name = command_name(command)
  case command {
    UseTool(tool, args) ->
      tagged(name, [#("tool", json.string(tool)), #("args", v(args))])
    RunAgent(run) -> tagged(name, [#("run", agent_run_to_json(run))])
    AskUser(card) ->
      tagged(name, [
        #(
          "card",
          json.object([
            #("title", json.string(card.title)),
            #("body", json.string(card.body)),
            #("choices", json.array(card.choices, json.string)),
          ]),
        ),
      ])
    Tell(conversation, text) ->
      tagged(name, [
        #("conversation", json.string(conversation)),
        #("text", json.string(text)),
      ])
    SetTimer(timer, at, payload) ->
      tagged(name, [
        #("name", json.string(timer)),
        #("at", json.string(at)),
        #("payload", v(payload)),
      ])
    Emit(topic, payload) ->
      tagged(name, [#("topic", json.string(topic)), #("payload", v(payload))])
    Reply(call, result) ->
      tagged(name, [#("call", json.string(call)), #("result", v(result))])
    Query(plugin, query, args) ->
      tagged(name, [
        #("plugin", json.string(plugin)),
        #("name", json.string(query)),
        #("args", v(args)),
      ])
    Infer(context, output, via) ->
      tagged(name, [
        #("context", json.array(context, context_item_to_json)),
        #("output", json.nullable(output, v)),
        #("via", provider_to_json(via)),
      ])
  }
}

fn agent_run_to_json(run: AgentRun) -> Json {
  json.object([
    #("backend", case run.backend {
      ClaudeCode -> json.string("ClaudeCode")
      Codex -> json.string("Codex")
    }),
    #("context", json.array(run.context, context_item_to_json)),
    #("tools", json.array(run.tools, json.string)),
    #("output", json.nullable(run.output, v)),
    #("place", case run.place {
      Sandbox -> tagged("Sandbox", [])
      OnNode(node, path) ->
        tagged("OnNode", [
          #("node", json.string(node)),
          #("path", json.string(path)),
        ])
    }),
    #("session", json.nullable(run.session, json.string)),
    #("stream_to", json.nullable(run.stream_to, json.string)),
  ])
}

fn context_item_to_json(item: ContextItem) -> Json {
  case item {
    Instruction(text) -> tagged("Instruction", [#("text", json.string(text))])
    History(conversation, budget) ->
      tagged("History", [
        #("conversation", json.string(conversation)),
        #("budget", json.int(budget)),
      ])
    Memory(select) ->
      tagged("Memory", [
        #("select", case select {
          Auto -> tagged("Auto", [])
          Topics(topics) ->
            tagged("Topics", [#("topics", json.array(topics, json.string))])
        }),
      ])
    EventContent(event) -> tagged("EventContent", [#("event", json.int(event))])
  }
}

fn provider_to_json(provider: Provider) -> Json {
  case provider {
    ClaudeCli -> tagged("ClaudeCli", [])
    CodexCli -> tagged("CodexCli", [])
    Api(model) -> tagged("Api", [#("model", json.string(model))])
  }
}

// ------------------------------------------------------------- JSON: read

fn value() -> Decoder(Value) {
  value.decoder()
}

/// Decode an object whose `type` field picks the variant.
fn by_type(cases: fn(String) -> Decoder(a)) -> Decoder(a) {
  decode.field("type", decode.string, cases)
}

fn unknown(kind: String, name: String, zero: a) -> Decoder(a) {
  decode.failure(zero, kind <> " " <> name)
}

pub fn event_decoder() -> Decoder(Event) {
  use id <- decode.field("id", decode.int)
  use cause <- decode.field("cause", decode.optional(decode.int))
  use origin <- decode.field("origin", origin_decoder())
  use at <- decode.field("at", decode.string)
  use body <- decode.field("body", body_decoder())
  decode.success(Event(id:, cause:, origin:, at:, body:))
}

pub fn origin_decoder() -> Decoder(Origin) {
  use name <- decode.then(decode.string)
  case name {
    "FromUser" -> decode.success(FromUser)
    "FromSystem" -> decode.success(FromSystem)
    other -> unknown("Origin", other, FromUser)
  }
}

pub fn result_decoder() -> Decoder(Result(Value, String)) {
  decode.one_of(decode.at(["ok"], value()) |> decode.map(Ok), [
    decode.at(["error"], decode.string) |> decode.map(Error),
  ])
}

pub fn body_decoder() -> Decoder(EventBody) {
  let zero = Emitted("", value.Null)
  use name <- by_type
  case name {
    "UserMessage" -> {
      use conversation <- decode.field("conversation", decode.string)
      use text <- decode.field("text", decode.string)
      // Events written before step 2 have no `shared`.
      use shared <- decode.optional_field(
        "shared",
        None,
        decode.optional(shared_decoder()),
      )
      decode.success(UserMessage(conversation:, text:, shared:))
    }
    "UserAction" -> {
      use source <- decode.field("source", source_decoder())
      use value <- decode.field("value", value())
      decode.success(UserAction(source:, value:))
    }
    "ToolCalled" -> {
      use call <- decode.field("call", decode.string)
      use tool <- decode.field("tool", decode.string)
      use args <- decode.field("args", value())
      decode.success(ToolCalled(call:, tool:, args:))
    }
    "CommandDone" -> {
      use command <- decode.field("command", decode.string)
      use result <- decode.field("result", result_decoder())
      decode.success(CommandDone(command:, result:))
    }
    "TimerFired" -> {
      use timer <- decode.field("name", decode.string)
      use payload <- decode.field("payload", value())
      decode.success(TimerFired(name: timer, payload:))
    }
    "FeedItem" -> {
      use feed <- decode.field("feed", decode.string)
      use item <- decode.field("item", value())
      decode.success(FeedItem(feed:, item:))
    }
    "Emitted" -> {
      use topic <- decode.field("topic", decode.string)
      use payload <- decode.field("payload", value())
      decode.success(Emitted(topic:, payload:))
    }
    other -> unknown("Event", other, zero)
  }
}

fn shared_decoder() -> Decoder(Shared) {
  use title <- decode.field("title", decode.optional(decode.string))
  use text <- decode.field("text", decode.optional(decode.string))
  use url <- decode.field("url", decode.optional(decode.string))
  decode.success(Shared(title:, text:, url:))
}

fn source_decoder() -> Decoder(ActionSource) {
  use name <- by_type
  case name {
    "Card" ->
      decode.field("card", decode.string, fn(c) { decode.success(FromCard(c)) })
    "View" ->
      decode.field("action", decode.string, fn(a) {
        decode.success(FromView(a))
      })
    other -> unknown("ActionSource", other, FromView(""))
  }
}

pub fn command_decoder() -> Decoder(Command) {
  let zero = Tell("", "")
  use name <- by_type
  case name {
    "UseTool" -> {
      use tool <- decode.field("tool", decode.string)
      use args <- decode.field("args", value())
      decode.success(UseTool(tool:, args:))
    }
    "RunAgent" ->
      decode.field("run", agent_run_decoder(), fn(run) {
        decode.success(RunAgent(run))
      })
    "AskUser" ->
      decode.field("card", card_decoder(), fn(card) {
        decode.success(AskUser(card))
      })
    "Tell" -> {
      use conversation <- decode.field("conversation", decode.string)
      use text <- decode.field("text", decode.string)
      decode.success(Tell(conversation:, text:))
    }
    "SetTimer" -> {
      use timer <- decode.field("name", decode.string)
      use at <- decode.field("at", decode.string)
      use payload <- decode.field("payload", value())
      decode.success(SetTimer(name: timer, at:, payload:))
    }
    "Emit" -> {
      use topic <- decode.field("topic", decode.string)
      use payload <- decode.field("payload", value())
      decode.success(Emit(topic:, payload:))
    }
    "Reply" -> {
      use call <- decode.field("call", decode.string)
      use result <- decode.field("result", value())
      decode.success(Reply(call:, result:))
    }
    "Query" -> {
      use plugin <- decode.field("plugin", decode.string)
      use query <- decode.field("name", decode.string)
      use args <- decode.field("args", value())
      decode.success(Query(plugin:, name: query, args:))
    }
    "Infer" -> {
      use context <- decode.field(
        "context",
        decode.list(context_item_decoder()),
      )
      use output <- decode.field("output", decode.optional(value()))
      use via <- decode.field("via", provider_decoder())
      decode.success(Infer(context:, output:, via:))
    }
    other -> unknown("Command", other, zero)
  }
}

fn card_decoder() -> Decoder(Card) {
  use title <- decode.field("title", decode.string)
  use body <- decode.field("body", decode.string)
  use choices <- decode.field("choices", decode.list(decode.string))
  decode.success(Card(title:, body:, choices:))
}

fn agent_run_decoder() -> Decoder(AgentRun) {
  use backend <- decode.field("backend", {
    use name <- decode.then(decode.string)
    case name {
      "ClaudeCode" -> decode.success(ClaudeCode)
      "Codex" -> decode.success(Codex)
      other -> unknown("Backend", other, ClaudeCode)
    }
  })
  use context <- decode.field("context", decode.list(context_item_decoder()))
  use tools <- decode.field("tools", decode.list(decode.string))
  use output <- decode.field("output", decode.optional(value()))
  use place <- decode.field("place", {
    use name <- by_type
    case name {
      "Sandbox" -> decode.success(Sandbox)
      "OnNode" -> {
        use node <- decode.field("node", decode.string)
        use path <- decode.field("path", decode.string)
        decode.success(OnNode(node:, path:))
      }
      other -> unknown("Place", other, Sandbox)
    }
  })
  use session <- decode.field("session", decode.optional(decode.string))
  use stream_to <- decode.field("stream_to", decode.optional(decode.string))
  decode.success(AgentRun(
    backend:,
    context:,
    tools:,
    output:,
    place:,
    session:,
    stream_to:,
  ))
}

fn context_item_decoder() -> Decoder(ContextItem) {
  use name <- by_type
  case name {
    "Instruction" ->
      decode.field("text", decode.string, fn(t) {
        decode.success(Instruction(t))
      })
    "History" -> {
      use conversation <- decode.field("conversation", decode.string)
      use budget <- decode.field("budget", decode.int)
      decode.success(History(conversation:, budget:))
    }
    "Memory" ->
      decode.field(
        "select",
        {
          use name <- by_type
          case name {
            "Auto" -> decode.success(Auto)
            "Topics" ->
              decode.field("topics", decode.list(decode.string), fn(t) {
                decode.success(Topics(t))
              })
            other -> unknown("MemorySelect", other, Auto)
          }
        },
        fn(select) { decode.success(Memory(select)) },
      )
    "EventContent" ->
      decode.field("event", decode.int, fn(e) {
        decode.success(EventContent(e))
      })
    other -> unknown("ContextItem", other, Instruction(""))
  }
}

fn provider_decoder() -> Decoder(Provider) {
  use name <- by_type
  case name {
    "ClaudeCli" -> decode.success(ClaudeCli)
    "CodexCli" -> decode.success(CodexCli)
    "Api" ->
      decode.field("model", decode.string, fn(m) { decode.success(Api(m)) })
    other -> unknown("Provider", other, ClaudeCli)
  }
}
