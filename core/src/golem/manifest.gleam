//// A plugin's declaration (`golem.toml`): what it receives, what it may ask
//// the core to do, and what it provides. The core allows only what the
//// approved declaration lists.

import gleam/dict.{type Dict}
import gleam/list
import gleam/option
import gleam/result
import gleam/set.{type Set}
import gleam/string
import golem/primitive.{type Command}
import tom

pub type Manifest {
  Manifest(
    name: String,
    description: String,
    /// Event kinds that are sent to every plugin that lists them. Today only
    /// `UserMessage`. Events aimed at one plugin (`CommandDone`, `TimerFired`,
    /// `ToolCalled`, `UserAction`) always go to that plugin.
    events: Set(String),
    /// `Emitted` topics that this plugin receives.
    topics: Set(String),
    /// Feeds whose `FeedItem` this plugin receives.
    feeds: Set(String),
    uses: Uses,
    provides: List(Tool),
    exposes: List(Tool),
  )
}

pub type Uses {
  Uses(
    /// Core tools for `UseTool`.
    tools: Set(String),
    agent: Bool,
    ask: Bool,
    infer: Bool,
    timers: Bool,
    tell: Bool,
    /// Topics for `Emit`.
    emits: Set(String),
    /// `"<plugin>.<query>"` names for `Query`.
    queries: Set(String),
    /// Only the conversation plugin may set this. A run that it starts can use
    /// every tool that any plugin provides.
    all_plugin_tools: Bool,
  )
}

/// A tool that the plugin provides to the assistant, or a query that it exposes.
pub type Tool {
  Tool(name: String, description: String, args: String)
}

pub const conversation_plugin = "conversation"

pub fn parse(text: String) -> Result(Manifest, String) {
  use doc <- result.try(
    tom.parse(text) |> result.map_error(fn(e) { "TOML: " <> string.inspect(e) }),
  )
  use name <- result.try(required_string(doc, ["name"]))
  use <- check(
    valid_name(name),
    "name must be lowercase letters, digits, _ or -",
  )
  let description = tom.get_string(doc, ["description"]) |> result.unwrap("")
  use events <- result.try(strings(doc, ["subscribes", "events"]))
  use topics <- result.try(strings(doc, ["subscribes", "topics"]))
  use feeds <- result.try(strings(doc, ["subscribes", "feeds"]))
  use tools <- result.try(strings(doc, ["uses", "tools"]))
  use emits <- result.try(strings(doc, ["uses", "emits"]))
  use queries <- result.try(strings(doc, ["uses", "queries"]))
  use all_plugin_tools <- result.try(flag(doc, ["uses", "all_plugin_tools"]))
  use <- check(
    !all_plugin_tools || name == conversation_plugin,
    "only the conversation plugin may set uses.all_plugin_tools",
  )
  use agent <- result.try(flag(doc, ["uses", "agent"]))
  use ask <- result.try(flag(doc, ["uses", "ask"]))
  use infer <- result.try(flag(doc, ["uses", "infer"]))
  use timers <- result.try(flag(doc, ["uses", "timers"]))
  use tell <- result.try(flag(doc, ["uses", "tell"]))
  use provides <- result.try(tool_list(doc, "provides"))
  use exposes <- result.try(tool_list(doc, "exposes"))
  Ok(Manifest(
    name:,
    description:,
    events: set.from_list(events),
    topics: set.from_list(topics),
    feeds: set.from_list(feeds),
    uses: Uses(
      tools: set.from_list(tools),
      agent:,
      ask:,
      infer:,
      timers:,
      tell:,
      emits: set.from_list(emits),
      queries: set.from_list(queries),
      all_plugin_tools:,
    ),
    provides:,
    exposes:,
  ))
}

fn check(ok: Bool, message: String, next: fn() -> Result(a, String)) {
  case ok {
    True -> next()
    False -> Error(message)
  }
}

/// Lowercase letters, digits, `_` and `-`. Plugin, tool and session names.
pub fn valid_name(name: String) -> Bool {
  name != ""
  && string.to_graphemes(name)
  |> list.all(fn(c) {
    string.contains("abcdefghijklmnopqrstuvwxyz0123456789_-", c)
  })
}

fn required_string(doc, key: List(String)) -> Result(String, String) {
  tom.get_string(doc, key)
  |> result.replace_error(string.join(key, ".") <> " is required")
}

fn key_error(key: List(String), e: tom.GetError) -> String {
  string.join(key, ".") <> ": " <> string.inspect(e)
}

fn strings(doc, key: List(String)) -> Result(List(String), String) {
  case tom.get_array(doc, key) {
    Error(tom.NotFound(_)) -> Ok([])
    Error(e) -> Error(key_error(key, e))
    Ok(items) ->
      list.try_map(items, fn(item) {
        tom.as_string(item) |> result.map_error(key_error(key, _))
      })
  }
}

fn flag(doc, key: List(String)) -> Result(Bool, String) {
  case tom.get_bool(doc, key) {
    Error(tom.NotFound(_)) -> Ok(False)
    Error(e) -> Error(key_error(key, e))
    Ok(b) -> Ok(b)
  }
}

fn tool_list(doc, key: String) -> Result(List(Tool), String) {
  case tom.get_array(doc, [key]) {
    Error(tom.NotFound(_)) -> Ok([])
    Error(e) -> Error(key_error([key], e))
    Ok(items) ->
      list.try_map(items, fn(item) {
        case item {
          tom.Table(t) | tom.InlineTable(t) -> tool(t, key)
          _ -> Error(key <> " must be a list of tables")
        }
      })
  }
}

fn tool(t: Dict(String, tom.Toml), key: String) -> Result(Tool, String) {
  use name <- result.try(
    required_string(t, ["name"]) |> result.map_error(fn(e) { key <> ": " <> e }),
  )
  use <- check(valid_name(name), key <> ": bad name " <> name)
  let description = tom.get_string(t, ["description"]) |> result.unwrap("")
  let args = case dict.get(t, "args") {
    Ok(args) -> string.inspect(args)
    Error(_) -> "{}"
  }
  Ok(Tool(name:, description:, args:))
}

pub fn provides_tool(manifest: Manifest, tool: String) -> Bool {
  list.any(manifest.provides, fn(t) { t.name == tool })
}

pub fn exposes_query(manifest: Manifest, query: String) -> Bool {
  list.any(manifest.exposes, fn(t) { t.name == query })
}

/// Whether the declaration allows this command. This is the batch check after
/// `update`, and rule 1 of the gate. It returns the reason when it refuses.
pub fn allows(manifest: Manifest, command: Command) -> Result(Nil, String) {
  let uses = manifest.uses
  let need = fn(ok: Bool, what: String) {
    case ok {
      True -> Ok(Nil)
      False -> Error(manifest.name <> " does not declare " <> what)
    }
  }
  case command {
    primitive.UseTool(tool:, ..) ->
      need(set.contains(uses.tools, tool), "uses.tools = [\"" <> tool <> "\"]")
    primitive.RunAgent(run) ->
      case run.stream_to, manifest.name == conversation_plugin {
        // A run's reply shows in the conversation and becomes the assistant's
        // words in its history, so only the conversation plugin may do that.
        option.Some(_), False ->
          Error(manifest.name <> " may not stream to a conversation")
        _, _ -> need(uses.agent, "uses.agent = true")
      }
    primitive.AskUser(..) -> need(uses.ask, "uses.ask = true")
    primitive.Infer(..) -> need(uses.infer, "uses.infer = true")
    primitive.Tell(..) -> need(uses.tell, "uses.tell = true")
    primitive.SetTimer(..) -> need(uses.timers, "uses.timers = true")
    primitive.Emit(topic:, ..) ->
      need(
        set.contains(uses.emits, topic),
        "uses.emits = [\"" <> topic <> "\"]",
      )
    primitive.Query(plugin:, name:, ..) -> {
      let q = plugin <> "." <> name
      need(set.contains(uses.queries, q), "uses.queries = [\"" <> q <> "\"]")
    }
    primitive.Reply(..) ->
      need(manifest.provides != [], "any [[provides]] tool")
  }
}
