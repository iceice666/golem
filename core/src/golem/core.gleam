//// The core loop. Every event goes around the same circle:
////
//// 1. The event comes in. The core writes it to the log.
//// 2. The core finds the plugins that receive it.
//// 3. Each plugin's process calls `update` in a new WASM instance.
//// 4. The output is checked (`runtime.update`). One bad command fails the batch.
//// 5. The new state and the commands are written in one transaction.
//// 6. Each command goes through the gate and runs.
//// 7. Results become new events, and the circle starts again.
////
//// The core process is the only writer of the store. Each plugin has its own
//// process, which handles its events one at a time, in log order.

import gleam/bit_array
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/otp/actor
import gleam/result
import gleam/set
import gleam/string
import gleam/time/calendar
import gleam/time/duration
import gleam/time/timestamp
import golem/agent
import golem/cards
import golem/claude
import golem/config.{type Config}
import golem/context
import golem/gate
import golem/json_schema
import golem/manifest.{type Manifest}
import golem/primitive.{
  type AgentRun, type Command, type Event, type EventBody, type Origin,
  CommandDone, Emitted, FeedItem, FromSystem, TimerFired, UserMessage,
}
import golem/push
import golem/runtime
import golem/store.{type Store, QueuedCommand}
import golem/tools
import golem/toolserver
import golem/value.{type Value}
import golem/wasm

// ------------------------------------------------------------------ types

/// What the core tells the user interface. The web interface and the
/// development shell listen to these.
pub type Notice {
  Told(command: String, conversation: String, text: String, origin: Origin)
  UpdateFailed(plugin: String, event: Int, reason: String)
  /// A card waits for the user's answer. `hash` must come back with it.
  CardWaiting(card: cards.Card, hash: String)
  /// A push to the phone failed. The card or message is still in Golem.
  PushFailed(reason: String)
  /// A piece of a reply, while the assistant writes it.
  Streamed(command: String, conversation: String, text: String)
  /// A `RunAgent` or `Infer` ended. `conversation` is where it streamed to.
  RunFinished(
    command: String,
    conversation: Option(String),
    result: Result(String, String),
  )
}

pub type Target {
  /// Every plugin whose declaration subscribes to this kind of event.
  Broadcast
  To(plugin: String)
}

pub opaque type Message {
  Install(
    manifest: String,
    module: BitArray,
    source: String,
    reply: Subject(Result(String, String)),
  )
  Ingest(
    body: EventBody,
    cause: Option(Int),
    origin: Origin,
    target: Target,
    reply: Option(Subject(Int)),
  )
  Computed(
    plugin: String,
    module: String,
    event: Event,
    before: String,
    outcome: runtime.Outcome,
  )
  QueryDone(
    queued: store.QueuedCommand,
    origin: Origin,
    result: Result(Value, String),
  )
  TimerDue(plugin: String, name: String)
  RunProgress(command: String, progress: agent.Progress)
  RunEnded(
    queued: store.QueuedCommand,
    origin: Origin,
    kind: RunKind,
    result: Result(claude.Final, String),
  )
  ToolList(
    key: String,
    token: String,
    reply: Subject(Result(List(toolserver.Listed), String)),
  )
  ToolCall(
    key: String,
    token: String,
    name: String,
    args: Value,
    reply: Subject(Result(Value, String)),
  )
  /// A core tool finished. `inline` is the run's call that waits for it;
  /// `None` sends the result back as a `CommandDone`.
  ToolRan(
    queued: store.QueuedCommand,
    origin: Origin,
    result: Result(Value, String),
    inline: Option(#(String, Subject(Result(Value, String)))),
  )
  Answer(
    card: String,
    choice: String,
    hash: String,
    reply: Subject(Result(Nil, String)),
  )
  OpenCards(reply: Subject(List(#(cards.Card, String))))
  ToolPort(reply: Subject(Int))
  TakeHeld(reply: Subject(List(#(String, String))))
  PeekHeld(reply: Subject(List(#(String, String, String))))
  Seen(commands: List(String), reply: Subject(Nil))
  Listen(Subject(Notice))
  Shutdown(reply: Subject(Nil))
}

/// A tool that a run can call, by its name on the tool server.
type RunTool {
  CoreToolOf(tool: tools.CoreTool)
  PluginToolOf(plugin: String, tool: manifest.Tool)
}

type RunKind {
  /// `resumed` is true when the run continued a live backend session.
  AgentKind(run: AgentRun, resumed: Bool)
  InferKind(output: Option(Value))
}

/// A `RunAgent` or `Infer` that is going on.
type Running {
  Running(
    queued: store.QueuedCommand,
    origin: Origin,
    /// The run's address on the tool server, and its token. Empty for Infer.
    key: String,
    token: String,
    tools: Dict(String, RunTool),
    /// Tool calls so far; the next call's id is `<run>/tool/<calls + 1>`.
    calls: Int,
    /// The run labels. They only turn on.
    private: Bool,
    untrusted: Bool,
    conversation: Option(String),
    /// The session key (`plugin/name`).
    session: Option(String),
    steps: Int,
    /// What the session will have seen if this run succeeds.
    sent_upto: Int,
    sent_anchor: Int,
    pid: process.Pid,
  )
}

type Loaded {
  Loaded(row: store.Plugin, manifest: Manifest, worker: Subject(WorkerMessage))
}

type State {
  State(
    self: Subject(Message),
    store: Store,
    plugins: Dict(String, Loaded),
    listeners: List(Subject(Notice)),
    timers: Dict(#(String, String), process.Timer),
    config: Config,
    runs: Dict(String, Running),
    /// Runs that wait for their session to be free, oldest first.
    waiting: Dict(String, List(#(store.QueuedCommand, Origin))),
    /// The port of the tool server.
    tool_port: Int,
    /// Tool server addresses (`key`) of the runs that are going on.
    run_keys: Dict(String, String),
    /// Calls of plugin tools that wait for a `Reply`, with the plugin that
    /// got the call: only it may answer.
    calls: Dict(String, #(String, Subject(Result(Value, String)))),
  )
}

pub type Core =
  Subject(Message)

// -------------------------------------------------------------------- API

/// Open the store at `path`, load every installed plugin, and recover from
/// the last run: commands that did not finish, events that were not processed,
/// and timers.
/// With the default config, and the tool server on any free port. For
/// tests and one-off tools.
pub fn start(path: String) -> Result(Core, String) {
  let d = config.default()
  start_with(
    path,
    config.Config(..d, tools: config.ToolServer(..d.tools, port: 0)),
  )
}

pub fn start_with(path: String, config: Config) -> Result(Core, String) {
  actor.new_with_initialiser(30_000, fn(self) {
    use store <- result.try(store.open(path))
    use tool_port <- result.try(start_tool_server(self, config))
    let state =
      State(
        self:,
        store:,
        plugins: dict.new(),
        listeners: [],
        timers: dict.new(),
        config:,
        runs: dict.new(),
        waiting: dict.new(),
        tool_port:,
        run_keys: dict.new(),
        calls: dict.new(),
      )
    use state <- result.try(load_plugins(state))
    let state = recover(state)
    actor.initialised(state) |> actor.returning(self) |> Ok
  })
  |> actor.on_message(handle)
  |> actor.start
  |> result.map(fn(started) { started.data })
  |> result.map_error(fn(e) { string.inspect(e) })
}

pub fn listen(core: Core, listener: Subject(Notice)) -> Nil {
  process.send(core, Listen(listener))
}

/// Load a plugin, or a new version of one, by the user's own action.
/// Step 4 replaces this with propose, build, check, shadow and approve.
pub fn install(
  core: Core,
  manifest: String,
  module: BitArray,
  source: String,
) -> Result(String, String) {
  process.call(core, 30_000, Install(manifest, module, source, _))
}

/// The user typed a message. Returns the event id.
pub fn user_message(core: Core, conversation: String, text: String) -> Int {
  share(core, conversation, text, None)
}

/// The user shared something from another app, maybe with a line of their own.
pub fn share(
  core: Core,
  conversation: String,
  text: String,
  shared: Option(primitive.Shared),
) -> Int {
  process.call(core, 10_000, fn(reply) {
    Ingest(
      UserMessage(conversation, text, shared),
      None,
      primitive.FromUser,
      Broadcast,
      Some(reply),
    )
  })
}

/// Put any event into the loop. For tests and for the shell.
pub fn inject(
  core: Core,
  body: EventBody,
  cause: Option(Int),
  origin: Origin,
  target: Target,
) -> Int {
  process.call(core, 10_000, fn(reply) {
    Ingest(body, cause, origin, target, Some(reply))
  })
}

pub fn stop(core: Core) -> Nil {
  process.call(core, 30_000, Shutdown)
}

/// The port the tool server listens on.
pub fn tool_port(core: Core) -> Int {
  process.call(core, 10_000, ToolPort)
}

/// The cards that wait for the user, each with the hash to answer with.
pub fn open_cards(core: Core) -> List(#(cards.Card, String)) {
  process.call(core, 10_000, OpenCards)
}

/// Answer a card with one of its choices. `hash` is the hash of the card
/// the user saw; if the card is not that card, the answer is refused.
pub fn answer(
  core: Core,
  card: String,
  choice: String,
  hash: String,
) -> Result(Nil, String) {
  process.call(core, 10_000, Answer(card, choice, hash, _))
}

/// Proactive messages held over the daily limit, as `#(conversation, text)`.
/// The user has seen them now, so they are no longer held.
pub fn take_held(core: Core) -> List(#(String, String)) {
  process.call(core, 10_000, TakeHeld)
}

/// The held messages, which stay held: `#(command, conversation, text)`.
pub fn held(core: Core) -> List(#(String, String, String)) {
  process.call(core, 10_000, PeekHeld)
}

/// The user saw these held messages (by command id); they are no longer held.
pub fn seen(core: Core, commands: List(String)) -> Nil {
  process.call(core, 10_000, Seen(commands, _))
}

/// The tool server's handler sends to the core and waits. It runs in the
/// server's process, never in the core's.
fn start_tool_server(self: Subject(Message), config: Config) {
  toolserver.start(
    config.tools.port,
    toolserver.Handler(
      list: fn(key, token) { ask(self, ToolList(key, token, _), 10_000) },
      call: fn(key, token, name, args) {
        ask(
          self,
          ToolCall(key, token, name, args, _),
          config.tools.call_timeout_ms + 5000,
        )
      },
    ),
  )
}

fn ask(
  self: Subject(Message),
  make: fn(Subject(Result(a, String))) -> Message,
  timeout: Int,
) -> Result(a, String) {
  let reply = process.new_subject()
  process.send(self, make(reply))
  process.receive(reply, timeout)
  |> result.unwrap(Error("no answer from the core in time"))
}

// ---------------------------------------------------------------- handler

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Listen(listener) ->
      actor.continue(State(..state, listeners: [listener, ..state.listeners]))

    Install(text, module, source, reply) -> {
      let #(state, result) = do_install(state, text, module, source)
      process.send(reply, result)
      actor.continue(state)
    }

    Ingest(body, cause, origin, target, reply) -> {
      let event = ingest(state, body, cause, origin, target)
      option.map(reply, process.send(_, event.id))
      actor.continue(state)
    }

    Computed(plugin, module, event, before, outcome) ->
      actor.continue(commit(state, plugin, module, event, before, outcome))

    QueryDone(queued, origin, result) -> {
      finish(state, queued, origin, result, True)
      actor.continue(state)
    }

    TimerDue(plugin, name) -> actor.continue(timer_due(state, plugin, name))

    RunProgress(id, progress) ->
      actor.continue(run_progress(state, id, progress))

    RunEnded(queued, origin, kind, result) ->
      actor.continue(run_ended(state, queued, origin, kind, result))

    ToolList(key, token, reply) -> {
      process.send(
        reply,
        find_run(state, key, token)
          |> result.map(fn(pair) { list_tools({ pair.1 }.tools) }),
      )
      actor.continue(state)
    }

    ToolCall(key, token, name, args, reply) ->
      actor.continue(tool_call(state, key, token, name, args, reply))

    ToolRan(queued, origin, result, inline) ->
      actor.continue(tool_ran(state, queued, origin, result, inline))

    Answer(card, choice, hash, reply) -> {
      let #(state, result) = answer_card(state, card, choice, hash)
      process.send(reply, result)
      actor.continue(state)
    }

    ToolPort(reply) -> {
      process.send(reply, state.tool_port)
      actor.continue(state)
    }

    OpenCards(reply) -> {
      process.send(
        reply,
        store.open_cards(state.store)
          |> list.filter_map(fn(stored) {
            cards.from_stored(stored)
            |> result.map(fn(card) { #(card, stored.hash) })
          }),
      )
      actor.continue(state)
    }

    PeekHeld(reply) -> {
      process.send(reply, store.held(state.store))
      actor.continue(state)
    }

    Seen(commands, reply) -> {
      list.each(commands, store.release_one(state.store, _))
      process.send(reply, Nil)
      actor.continue(state)
    }

    TakeHeld(reply) -> {
      process.send(
        reply,
        store.release_held(state.store, "")
          |> list.map(fn(row) { #(row.1, row.2) }),
      )
      actor.continue(state)
    }

    Shutdown(reply) -> {
      // Stop the runs that are going on, and kill their programs.
      dict.each(state.runs, fn(_, running) { agent.stop(running.pid) })
      dict.each(state.plugins, fn(_, loaded) {
        process.send(loaded.worker, StopWorker)
      })
      store.close(state.store)
      process.send(reply, Nil)
      actor.stop()
    }
  }
}

fn notify(state: State, notice: Notice) -> Nil {
  list.each(state.listeners, process.send(_, notice))
}

// ----------------------------------------------------------------- plugins

fn load_plugins(state: State) -> Result(State, String) {
  store.plugins(state.store)
  |> list.try_fold(state, fn(state, row) {
    use bytes <- result.try(
      store.module_bytes(state.store, row.module)
      |> result.replace_error("module of " <> row.name <> " is missing"),
    )
    use _ <- result.try(wasm.load(bytes))
    use manifest <- result.try(manifest.parse(row.manifest))
    use worker <- result.try(start_worker(state.self, row, manifest))
    Ok(add_loaded(state, Loaded(row:, manifest:, worker:)))
  })
}

fn add_loaded(state: State, loaded: Loaded) -> State {
  State(..state, plugins: dict.insert(state.plugins, loaded.row.name, loaded))
}

fn do_install(
  state: State,
  text: String,
  bytes: BitArray,
  source: String,
) -> #(State, Result(String, String)) {
  let result = {
    use manifest <- result.try(manifest.parse(text))
    use module <- result.try(wasm.load(bytes))
    store.save_module(state.store, module, bytes)
    let name = manifest.name
    let old = dict.get(state.plugins, name)
    use row <- result.try(case old {
      Error(Nil) -> {
        use first <- result.try(runtime.init(module))
        Ok(store.Plugin(
          name:,
          manifest: text,
          module:,
          source:,
          state: first,
          // A new plugin does not get events from before it was installed.
          last_event: store.last_event(state.store),
          updates: 0,
        ))
      }
      Ok(loaded) ->
        // Step 4 adds `migrate` and the trial period.
        Ok(store.Plugin(..loaded.row, manifest: text, module:, source:))
    })
    let from = case old {
      Ok(loaded) -> json.string(store.version(loaded.row))
      Error(Nil) -> json.null()
    }
    {
      use <- store.transaction(state.store)
      // Save the state from before this version. A new plugin's first state
      // is saved too, so replay can start from it.
      case old {
        Ok(loaded) -> store.snapshot(state.store, loaded.row)
        Error(Nil) -> store.snapshot(state.store, row)
      }
      store.put_plugin(state.store, row)
      store.append(
        state.store,
        "PluginChanged",
        None,
        Some(name),
        None,
        json.object([
          #("plugin", json.string(name)),
          #("from", from),
          #("to", json.string(store.version(row))),
          #("by", json.string("user")),
          #("approved_by", json.string("user")),
          #("message", json.null()),
        ]),
      )
    }
    use worker <- result.try(case old {
      Ok(loaded) -> {
        process.send(loaded.worker, Replace(module, manifest))
        Ok(loaded.worker)
      }
      Error(Nil) -> start_worker(state.self, row, manifest)
    })
    Ok(Loaded(row:, manifest:, worker:))
  }
  case result {
    Ok(loaded) -> #(add_loaded(state, loaded), Ok(store.version(loaded.row)))
    Error(e) -> #(state, Error(e))
  }
}

// ------------------------------------------------------------------ events

fn targets(state: State, body: EventBody, target: Target) -> List(String) {
  case target {
    To(plugin) ->
      case dict.has_key(state.plugins, plugin) {
        True -> [plugin]
        False -> []
      }
    Broadcast ->
      state.plugins
      |> dict.values
      |> list.filter(fn(loaded) {
        let m = loaded.manifest
        case body {
          UserMessage(..) -> set.contains(m.events, "UserMessage")
          Emitted(topic:, ..) -> set.contains(m.topics, topic)
          FeedItem(feed:, ..) -> set.contains(m.feeds, feed)
          _ -> False
        }
      })
      |> list.map(fn(loaded) { loaded.row.name })
      |> list.sort(string.compare)
  }
}

fn ingest(
  state: State,
  body: EventBody,
  cause: Option(Int),
  origin: Origin,
  target: Target,
) -> Event {
  let to = targets(state, body, target)
  let event = store.add_event(state.store, cause, origin, body, to)
  case body {
    UserMessage(conversation:, ..) -> {
      store.add_conversation_item(
        state.store,
        conversation,
        event.id,
        event.id,
        store.UserItem,
        int.to_string(event.id),
      )
      // The user is in the conversation now: show what was held for it.
      store.release_held(state.store, conversation)
      |> list.each(fn(row) {
        notify(state, Told(row.0, row.1, row.2, FromSystem))
      })
    }
    _ -> Nil
  }
  deliver(state, event, to)
  event
}

fn deliver(state: State, event: Event, to: List(String)) -> Nil {
  list.each(to, fn(name) {
    case dict.get(state.plugins, name) {
      Ok(loaded) -> process.send(loaded.worker, Deliver(event))
      Error(Nil) -> Nil
    }
  })
}

// ----------------------------------------------------------------- commit

fn commit(
  state: State,
  plugin: String,
  module: String,
  event: Event,
  before: String,
  outcome: runtime.Outcome,
) -> State {
  case dict.get(state.plugins, plugin) {
    Error(Nil) -> state
    // Already committed before a restart.
    Ok(loaded) if event.id <= loaded.row.last_event -> state
    Ok(loaded) -> {
      let row = loaded.row
      let order = row.updates + 1
      let version = string.slice(module, 0, 16) <> "@" <> row.source
      let #(new_state, queued, error) = case outcome {
        runtime.Updated(new_state, commands) -> #(
          new_state,
          list.index_map(commands, fn(command, i) {
            QueuedCommand(
              id: command_id(event.id, plugin, i),
              plugin:,
              event: event.id,
              command:,
            )
          }),
          None,
        )
        runtime.Failed(reason) -> #(row.state, [], Some(reason))
      }
      let row =
        store.Plugin(
          ..row,
          state: new_state,
          last_event: event.id,
          updates: order,
        )
      {
        use <- store.transaction(state.store)
        store.append(
          state.store,
          "UpdateRan",
          Some(event.id),
          Some(plugin),
          None,
          json.object([
            #("plugin", json.string(plugin)),
            #("version", json.string(version)),
            #("event", json.int(event.id)),
            #("order", json.int(order)),
            #("shadow", json.bool(False)),
            #("state_before", json.string(store.hash(before))),
            #("state_after", json.string(store.hash(new_state))),
            #(
              "commands",
              json.array(queued, fn(q) {
                json.object([
                  #("id", json.string(q.id)),
                  #("command", primitive.command_to_json(q.command)),
                ])
              }),
            ),
            #("error", json.nullable(error, json.string)),
          ]),
        )
        list.each(queued, store.add_command(state.store, _))
        store.put_plugin(state.store, row)
      }
      option.map(error, fn(reason) {
        notify(state, UpdateFailed(plugin, event.id, reason))
      })
      let state = add_loaded(state, Loaded(..loaded, row:))
      let state = case event.body {
        primitive.ToolCalled(call:, ..) -> {
          let replied =
            list.any(queued, fn(q) {
              case q.command {
                primitive.Reply(call: c, ..) -> c == call
                _ -> False
              }
            })
          case replied {
            True -> state
            False ->
              fail_call(
                state,
                call,
                option.unwrap(error, plugin <> " did not Reply to the call"),
              )
          }
        }
        _ -> state
      }
      let labels = labels_behind(state, event.body)
      list.fold(queued, state, fn(state, q) {
        dispatch(state, q, event.origin, labels)
      })
    }
  }
}

pub fn command_id(event: Int, plugin: String, index: Int) -> String {
  int.to_string(event) <> "/" <> plugin <> "/" <> int.to_string(index)
}

// --------------------------------------------------------- gate and execute

/// `labels` are those of the run whose tool call made the plugin return
/// this command, if it was one: what the run read is now in the plugin's
/// hands.
fn dispatch(
  state: State,
  queued: store.QueuedCommand,
  origin: Origin,
  labels: gate.RunLabels,
) -> State {
  case dict.get(state.plugins, queued.plugin) {
    Error(Nil) -> state
    Ok(loaded) -> {
      let verdict = case args_problem(queued.command) {
        Error(e) -> gate.Verdict(1, gate.Deny(e))
        Ok(Nil) ->
          gate.decide(
            loaded.manifest,
            queued.command,
            labels,
            state.config.test_tools,
          )
      }
      gate_record(state, queued, verdict, json.null())
      case verdict.decision {
        gate.Allow -> execute(state, queued, origin)
        gate.Ask -> {
          // A plugin's own command carries the plugin's labels, and those of
          // the run that called it, if any.
          let #(_, untrusted) = manifest.labels(loaded.manifest)
          let untrusted = case labels {
            gate.Run(untrusted: u, ..) -> untrusted || u
            gate.NoRun -> untrusted
          }
          ask_approval(state, queued, verdict.rule, primitive.main, untrusted)
          state
        }
        gate.Deny(reason) -> {
          let _ =
            reply_done(
              state,
              queued,
              origin,
              Error("refused by the gate: " <> reason),
            )
          state
        }
      }
    }
  }
}

/// A core tool's arguments must match its definition before anyone is asked.
fn args_problem(command: Command) -> Result(Nil, String) {
  case command {
    primitive.UseTool(tool:, args:) ->
      case tools.find(tool) {
        Ok(t) ->
          json_schema.check(tools.schema(t.args), args)
          |> result.map_error(fn(e) { "bad arguments: " <> e })
        Error(Nil) -> Ok(Nil)
      }
    _ -> Ok(Nil)
  }
}

/// The labels of the run behind an event: a `ToolCalled` from a run's call
/// carries that run's labels into the plugin.
fn labels_behind(state: State, body: EventBody) -> gate.RunLabels {
  case body {
    primitive.ToolCalled(call:, ..) ->
      case is_run_call(call) {
        True -> {
          let run = run_of_call(call)
          case dict.get(state.runs, run) {
            Ok(running) -> gate.Run(running.private, running.untrusted)
            Error(Nil) -> {
              let #(p, u) = store.run_labels(state.store, run)
              gate.Run(p, u)
            }
          }
        }
        False -> gate.NoRun
      }
    _ -> gate.NoRun
  }
}

/// Write the `GateDecided` record and the command's new status.
fn gate_record(
  state: State,
  queued: store.QueuedCommand,
  verdict: gate.Verdict,
  answer: json.Json,
) -> Nil {
  use <- store.transaction(state.store)
  store.append(
    state.store,
    "GateDecided",
    Some(queued.event),
    Some(queued.plugin),
    Some(queued.id),
    json.object([
      #("command", json.string(queued.id)),
      #("rule", json.int(verdict.rule)),
      #("result", json.string(gate.decision_name(verdict.decision))),
      #("reason", case verdict.decision {
        gate.Deny(reason) -> json.string(reason)
        _ -> json.null()
      }),
      #("answer", answer),
    ]),
  )
  store.set_status(state.store, queued.id, case verdict.decision {
    gate.Allow -> store.Allowed
    gate.Ask -> store.Asked
    gate.Deny(_) -> store.Done
  })
}

// ------------------------------------------------------------------ cards

/// Make a card that asks the user to approve a tool, show it, and push it.
/// `conversation` is where the user's own words are looked up.
fn ask_approval(
  state: State,
  queued: store.QueuedCommand,
  rule: Int,
  conversation: String,
  untrusted: Bool,
) -> Nil {
  case queued.command {
    primitive.UseTool(tool:, args:) -> {
      let #(effect, key_args) = case tools.find(tool) {
        Ok(t) -> #(tools.effect_name(t.effect), t.key_args)
        Error(Nil) -> #("?", [])
      }
      cards.approval(
        queued.id,
        queued.plugin,
        tool,
        effect,
        rule,
        args,
        key_args,
        store.user_texts(state.store, conversation),
        untrusted,
      )
      |> show_card(state, _)
    }
    _ -> Nil
  }
}

/// Keep a card, tell the listeners and push one line. A card that exists
/// already (after a restart) is not shown twice.
fn show_card(state: State, card: cards.Card) -> Nil {
  case store.card(state.store, card.id) {
    Ok(_) -> Nil
    Error(Nil) -> {
      let stored = cards.to_stored(card)
      store.put_card(state.store, stored)
      notify(state, CardWaiting(card, stored.hash))
      send_push(state, cards.push_line(card))
    }
  }
}

fn send_push(state: State, line: String) -> Nil {
  case state.config.push {
    None -> Nil
    Some(settings) -> {
      let listeners = state.listeners
      process.spawn_unlinked(fn() {
        case push.send(settings, line) {
          Ok(Nil) -> Nil
          Error(reason) ->
            list.each(listeners, process.send(_, PushFailed(reason)))
        }
      })
      Nil
    }
  }
}

fn answer_card(
  state: State,
  id: String,
  choice: String,
  hash: String,
) -> #(State, Result(Nil, String)) {
  let checked = {
    use stored <- result.try(
      store.card(state.store, id) |> result.replace_error("no card " <> id),
    )
    use <- guard(stored.answer == None, "the card was answered already")
    use <- guard(
      crypto.secure_compare(
        bit_array.from_string(hash),
        bit_array.from_string(stored.hash),
      ),
      "this is not the card you saw; look at it again",
    )
    use card <- result.try(
      cards.from_stored(stored) |> result.replace_error("bad card " <> id),
    )
    use <- guard(
      list.contains(card.choices, choice),
      "not a choice: " <> choice,
    )
    use queued <- result.try(
      store.command(state.store, command_of(id))
      |> result.replace_error("no command for card " <> id),
    )
    Ok(#(card, queued))
  }
  case checked {
    Error(e) -> #(state, Error(e))
    Ok(#(card, queued)) -> {
      store.answer_card(state.store, id, choice)
      #(apply_answer(state, card, queued, choice, hash), Ok(Nil))
    }
  }
}

/// A card's id is its command's id; an `unsure` card adds `#unsure`, because
/// the command had an `approve` card already.
fn command_of(card: String) -> String {
  case string.split_once(card, "#") {
    Ok(#(command, _)) -> command
    Error(Nil) -> card
  }
}

fn unsure_id(command: String, n: Int) -> String {
  command <> "#unsure-" <> int.to_string(n)
}

/// The command's `unsure` card that waits for an answer, or the number of
/// the next one to make.
fn open_unsure(state: State, command: String, n: Int) -> Result(String, Int) {
  case store.card(state.store, unsure_id(command, n)) {
    Error(Nil) -> Error(n)
    Ok(store.StoredCard(answer: None, id:, ..)) -> Ok(id)
    Ok(_) -> open_unsure(state, command, n + 1)
  }
}

/// Do what an answer asks. The answer is saved first, so after a restart
/// `recover` can do this again for an answer whose effect was cut off.
fn apply_answer(
  state: State,
  card: cards.Card,
  queued: store.QueuedCommand,
  choice: String,
  hash: String,
) -> State {
  let origin = origin_of(state, queued)
  let answer =
    json.object([
      #("choice", json.string(choice)),
      #("by", json.string("user")),
      #("card", json.string(hash)),
    ])
  case card.kind {
    cards.Ask -> {
      finish(state, queued, origin, Ok(value.String(choice)), False)
      ingest(
        state,
        primitive.UserAction(primitive.FromCard(card.id), value.String(choice)),
        Some(queued.event),
        primitive.FromUser,
        To(queued.plugin),
      )
      state
    }
    cards.Approve | cards.Unsure -> {
      let rule = case card.details |> value.field("rule") {
        Ok(value.Int(r)) -> r
        _ -> 0
      }
      // The declaration may have changed since the card was made.
      let still_allowed = case dict.get(state.plugins, queued.plugin) {
        Ok(loaded) -> manifest.allows(loaded.manifest, queued.command)
        Error(Nil) -> Error(queued.plugin <> " is not loaded")
      }
      let verdict = case choice == cards.approve || choice == cards.redo {
        False -> gate.Verdict(rule, gate.Deny("the user said " <> choice))
        True ->
          case still_allowed {
            Ok(Nil) -> gate.Verdict(rule, gate.Allow)
            Error(reason) -> gate.Verdict(1, gate.Deny(reason))
          }
      }
      gate_record(state, queued, verdict, answer)
      case verdict.decision {
        gate.Allow -> execute(state, queued, origin)
        gate.Deny(reason) -> {
          finish(state, queued, origin, Error("not done: " <> reason), True)
          state
        }
        gate.Ask -> state
      }
    }
  }
}

fn guard(ok: Bool, message: String, next: fn() -> Result(a, String)) {
  case ok {
    True -> next()
    False -> Error(message)
  }
}

fn not_yet(what: String, step: Int) -> Result(Value, String) {
  Error(what <> " comes in step " <> int.to_string(step) <> " of the spec")
}

fn execute(state: State, queued: store.QueuedCommand, origin: Origin) -> State {
  case queued.command {
    primitive.Tell(conversation, text) -> {
      // A message the system started on its own counts against the daily
      // limit. Over it, the message waits until the user opens the
      // conversation, and it is not pushed. It is held before the command
      // is marked done, so a restart in between cannot lose it.
      let held = case origin {
        FromSystem ->
          store.count_proactive(state.store, today())
          > state.config.proactive_per_day
        primitive.FromUser -> False
      }
      case held {
        True -> store.hold(state.store, queued.id, conversation, text)
        False -> Nil
      }
      finish(state, queued, origin, Ok(value.Null), False)
      store.add_conversation_item(
        state.store,
        conversation,
        store.last_seq(state.store),
        queued.event,
        store.TellItem,
        queued.id,
      )
      case held, origin {
        True, _ -> Nil
        False, FromSystem -> {
          notify(state, Told(queued.id, conversation, text, origin))
          send_push(state, cards.first_line(text))
        }
        False, _ -> notify(state, Told(queued.id, conversation, text, origin))
      }
      state
    }

    primitive.SetTimer(name, at, payload) ->
      case timestamp.parse_rfc3339(at) {
        Error(Nil) -> {
          finish(state, queued, origin, Error("bad time: " <> at), True)
          state
        }
        Ok(_) -> {
          store.put_timer(
            state.store,
            store.Timer(
              plugin: queued.plugin,
              name:,
              at:,
              payload: value.to_string(payload),
              cause: queued.event,
            ),
          )
          finish(state, queued, origin, Ok(value.Null), False)
          schedule(state, queued.plugin, name, at)
        }
      }

    primitive.Emit(topic, payload) -> {
      finish(state, queued, origin, Ok(value.Null), False)
      ingest(
        state,
        Emitted(topic, payload),
        Some(queued.event),
        origin,
        Broadcast,
      )
      state
    }

    primitive.Query(plugin, name, args) ->
      case dict.get(state.plugins, plugin) {
        Error(Nil) -> {
          finish(
            state,
            queued,
            origin,
            Error("no plugin named " <> plugin),
            True,
          )
          state
        }
        Ok(target) ->
          case manifest.exposes_query(target.manifest, name) {
            False -> {
              finish(
                state,
                queued,
                origin,
                Error(plugin <> " does not expose " <> name),
                True,
              )
              state
            }
            True -> {
              // `query` is pure, so it reads the last committed state.
              let self = state.self
              let module = target.row.module
              let target_state = target.row.state
              process.spawn(fn() {
                let result = runtime.query(module, target_state, name, args)
                process.send(self, QueryDone(queued, origin, result))
              })
              state
            }
          }
      }

    primitive.Reply(call, result) ->
      case dict.get(state.calls, call) {
        Ok(#(target, waiter)) if target == queued.plugin -> {
          process.send(waiter, Ok(result))
          finish(state, queued, origin, Ok(value.Null), False)
          State(..state, calls: dict.delete(state.calls, call))
        }
        // The call went to another plugin; that one's answer still counts.
        Ok(_) -> {
          finish(
            state,
            queued,
            origin,
            Error("call " <> call <> " was not sent to " <> queued.plugin),
            False,
          )
          state
        }
        Error(Nil) -> {
          finish(
            state,
            queued,
            origin,
            Error("no assistant run waits for call " <> call),
            False,
          )
          state
        }
      }

    primitive.UseTool(tool, args) -> {
      run_tool(state, queued, origin, tool, args, None)
      state
    }
    primitive.RunAgent(run) -> start_or_wait(state, queued, origin, run)
    primitive.Infer(items, output, via) ->
      start_infer(state, queued, origin, items, output, via)
    primitive.AskUser(card) -> {
      // The answer comes back as a `UserAction`; the command waits until then.
      store.set_status(state.store, queued.id, store.Asked)
      show_card(
        state,
        cards.Card(
          id: queued.id,
          plugin: queued.plugin,
          kind: cards.Ask,
          title: card.title,
          body: card.body,
          choices: case card.choices {
            [] -> ["好"]
            choices -> choices
          },
          details: value.Null,
        ),
      )
      state
    }
  }
}

// ------------------------------------------------------------------ tools

/// Run a core tool in a process of its own. Its result comes back as
/// `ToolRan`.
fn run_tool(
  state: State,
  queued: store.QueuedCommand,
  origin: Origin,
  tool: String,
  args: Value,
  inline: Option(#(String, Subject(Result(Value, String)))),
) -> Nil {
  let self = state.self
  let ran = fn(result) {
    process.send(self, ToolRan(queued, origin, result, inline))
  }
  case tools.ready(tool, state.config.test_tools) {
    Error(Nil) -> ran(Error("tool " <> tool <> " cannot run now"))
    Ok(t) ->
      case json_schema.check(tools.schema(t.args), args) {
        Error(e) -> ran(Error("bad arguments: " <> e))
        Ok(Nil) -> {
          process.spawn_unlinked(fn() {
            ran(case rescue(fn() { tools.run(t, args) }) {
              Ok(result) -> result
              Error(crash) -> Error("the tool crashed: " <> crash)
            })
          })
          Nil
        }
      }
  }
}

fn tool_ran(
  state: State,
  queued: store.QueuedCommand,
  origin: Origin,
  result: Result(Value, String),
  inline: Option(#(String, Subject(Result(Value, String)))),
) -> State {
  let run_gone = case inline {
    Some(#(run, _)) -> !dict.has_key(state.runs, run)
    None -> False
  }
  case inline {
    // A run that ended while its allowed tool ran: the result is recorded,
    // but not sent to the plugin. Sending it would start a new run, which
    // could hit the same slow tool and loop without the user.
    Some(_) if run_gone -> {
      finish(state, queued, origin, result, False)
      state
    }
    // A plugin's `UseTool`, or a run's call that the user approved after the
    // run ended: the result goes to the plugin as an event.
    None -> {
      finish(state, queued, origin, result, True)
      state
    }
    Some(#(run, waiter)) -> {
      finish(state, queued, origin, result, False)
      process.send(waiter, result)
      case queued.command, result {
        primitive.UseTool(tool:, ..), Ok(_) ->
          case tools.find(tool) {
            Ok(t) ->
              turn_on(state, run, t.opens_private, t.opens_untrusted, tool)
            Error(Nil) -> state
          }
        _, _ -> state
      }
    }
  }
}

/// Turn on run labels after the run read something. Labels only turn on,
/// and the session keeps them. The step that turned them on is recorded.
fn turn_on(
  state: State,
  run: String,
  private: Bool,
  untrusted: Bool,
  by: String,
) -> State {
  case dict.get(state.runs, run) {
    Error(Nil) -> state
    Ok(running) -> {
      let new_private = running.private || private
      let new_untrusted = running.untrusted || untrusted
      case
        new_private == running.private && new_untrusted == running.untrusted
      {
        True -> state
        False -> {
          agent_step(
            state,
            running.queued,
            running.steps,
            "labels",
            json.object([
              #("private", json.bool(new_private)),
              #("untrusted", json.bool(new_untrusted)),
              #("by", json.string(by)),
            ]),
          )
          case running.session {
            Some(key) ->
              case store.session(state.store, key) {
                Ok(row) ->
                  store.put_session(
                    state.store,
                    store.Session(
                      ..row,
                      private: new_private,
                      untrusted: new_untrusted,
                    ),
                  )
                Error(Nil) -> Nil
              }
            None -> Nil
          }
          let running =
            Running(
              ..running,
              private: new_private,
              untrusted: new_untrusted,
              steps: running.steps + 1,
            )
          State(..state, runs: dict.insert(state.runs, run, running))
        }
      }
    }
  }
}

/// The run that has this address on the tool server, if the token is right.
fn find_run(
  state: State,
  key: String,
  token: String,
) -> Result(#(String, Running), String) {
  let refused = "this run has ended, or the token is wrong"
  use id <- result.try(
    dict.get(state.run_keys, key) |> result.replace_error(refused),
  )
  use running <- result.try(
    dict.get(state.runs, id) |> result.replace_error(refused),
  )
  case
    token != ""
    && crypto.secure_compare(
      bit_array.from_string(token),
      bit_array.from_string(running.token),
    )
  {
    True -> Ok(#(id, running))
    False -> Error(refused)
  }
}

fn list_tools(run_tools: Dict(String, RunTool)) -> List(toolserver.Listed) {
  dict.to_list(run_tools)
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  |> list.map(fn(pair) {
    case pair.1 {
      CoreToolOf(t) ->
        toolserver.Listed(pair.0, t.description, tools.schema(t.args))
      PluginToolOf(plugin, t) ->
        toolserver.Listed(
          pair.0,
          t.description <> " (from the plugin " <> plugin <> ")",
          tools.schema(t.args),
        )
    }
  })
}

/// The tools a run can call: never more than its plugin's declaration.
/// Core tools are those in `uses.tools` that can run now, narrowed to
/// `run.tools` if the run names any. Plugin tools need
/// `uses.all_plugin_tools`; then every tool any plugin provides is there.
fn tools_of_run(
  state: State,
  plugin: String,
  run: AgentRun,
) -> Dict(String, RunTool) {
  case dict.get(state.plugins, plugin) {
    Error(Nil) -> dict.new()
    Ok(loaded) -> {
      let uses = loaded.manifest.uses
      let core_tools =
        set.to_list(uses.tools)
        |> list.filter(fn(id) {
          run.tools == [] || list.contains(run.tools, id)
        })
        |> list.filter_map(fn(id) {
          tools.ready(id, state.config.test_tools)
          |> result.map(fn(t) { #(tool_name(id), CoreToolOf(t)) })
        })
      let plugin_tools = case uses.all_plugin_tools {
        False -> []
        True ->
          dict.values(state.plugins)
          |> list.flat_map(fn(other) {
            list.map(other.manifest.provides, fn(t) {
              #(
                other.row.name <> "__" <> t.name,
                PluginToolOf(other.row.name, t),
              )
            })
          })
      }
      // Core tools first: a name that two tools share goes to the first.
      list.fold(list.append(core_tools, plugin_tools), dict.new(), fn(d, pair) {
        case dict.has_key(d, pair.0) {
          True -> d
          False -> dict.insert(d, pair.0, pair.1)
        }
      })
    }
  }
}

/// MCP tool names allow letters, digits, `_` and `-`, so `web.open` becomes
/// `web__open`.
fn tool_name(id: String) -> String {
  string.replace(id, ".", "__")
}

const waiting_for_approval =
  "Not done yet: this call needs the user's approval, and Golem has asked them. Nothing has been sent or changed. End this turn now and tell the user that it waits for their approval. When they answer, you get the result in a new turn."

/// One call from a run. Each call is a command with its own id, and goes
/// through the gate.
fn tool_call(
  state: State,
  key: String,
  token: String,
  name: String,
  args: Value,
  reply: Subject(Result(Value, String)),
) -> State {
  case find_run(state, key, token) {
    Error(e) -> {
      process.send(reply, Error(e))
      state
    }
    Ok(#(run, running)) ->
      case dict.get(running.tools, name) {
        Error(Nil) -> {
          process.send(reply, Error("this run has no tool named " <> name))
          state
        }
        Ok(tool) -> {
          let n = running.calls + 1
          let call = run <> "/tool/" <> int.to_string(n)
          let queued = running.queued
          agent_step(
            state,
            queued,
            running.steps,
            "tool_call",
            json.object([
              #("call", json.string(call)),
              #("tool", json.string(name)),
              #("args", value.to_json(args)),
            ]),
          )
          let running = Running(..running, calls: n, steps: running.steps + 1)
          let state =
            State(..state, runs: dict.insert(state.runs, run, running))
          case tool {
            PluginToolOf(plugin, t) ->
              call_plugin(state, run, running, call, plugin, t, args, reply)
            CoreToolOf(t) ->
              call_core_tool(state, run, running, call, t, args, reply)
          }
        }
      }
  }
}

/// A plugin's tool: a `ToolCalled` event to that plugin, which answers with
/// `Reply`. The plugin's labels turn on in the run.
fn call_plugin(
  state: State,
  run: String,
  running: Running,
  call: String,
  plugin: String,
  tool: manifest.Tool,
  args: Value,
  reply: Subject(Result(Value, String)),
) -> State {
  case json_schema.check(tools.schema(tool.args), args) {
    Error(e) -> {
      process.send(reply, Error("bad arguments: " <> e))
      state
    }
    Ok(Nil) -> {
      let state =
        State(..state, calls: dict.insert(state.calls, call, #(plugin, reply)))
      let _ =
        ingest(
          state,
          primitive.ToolCalled(call, tool.name, args),
          Some(running.queued.event),
          running.origin,
          To(plugin),
        )
      let #(private, untrusted) = case dict.get(state.plugins, plugin) {
        Ok(loaded) -> manifest.labels(loaded.manifest)
        Error(Nil) -> #(False, False)
      }
      turn_on(state, run, private, untrusted, plugin <> "." <> tool.name)
    }
  }
}

/// A core tool: a `UseTool` command of the run's plugin, through the gate.
/// If the gate asks, the call returns at once and the run can end; the
/// result comes later as a `CommandDone` to the plugin.
fn call_core_tool(
  state: State,
  run: String,
  running: Running,
  call: String,
  tool: tools.CoreTool,
  args: Value,
  reply: Subject(Result(Value, String)),
) -> State {
  let queued =
    QueuedCommand(
      id: call,
      plugin: running.queued.plugin,
      event: running.queued.event,
      command: primitive.UseTool(tool.id, args),
    )
  store.add_command(state.store, queued)
  let verdict = case
    dict.get(state.plugins, queued.plugin),
    args_problem(queued.command)
  {
    _, Error(e) -> gate.Verdict(1, gate.Deny(e))
    Ok(loaded), Ok(Nil) ->
      gate.decide(
        loaded.manifest,
        queued.command,
        gate.Run(running.private, running.untrusted),
        state.config.test_tools,
      )
    Error(Nil), _ -> gate.Verdict(1, gate.Deny("the plugin is gone"))
  }
  gate_record(state, queued, verdict, json.null())
  case verdict.decision {
    gate.Allow -> {
      run_tool(
        state,
        queued,
        running.origin,
        tool.id,
        args,
        Some(#(run, reply)),
      )
      state
    }
    gate.Ask -> {
      ask_approval(
        state,
        queued,
        verdict.rule,
        option.unwrap(running.conversation, primitive.main),
        running.untrusted,
      )
      process.send(reply, Ok(value.String(waiting_for_approval)))
      state
    }
    gate.Deny(reason) -> {
      finish(state, queued, running.origin, Error(reason), False)
      process.send(reply, Error("refused by the gate: " <> reason))
      state
    }
  }
}

/// A call of a plugin tool that will get no `Reply`.
fn fail_call(state: State, call: String, reason: String) -> State {
  case dict.get(state.calls, call) {
    Ok(#(_, waiter)) -> {
      process.send(waiter, Error(reason))
      State(..state, calls: dict.delete(state.calls, call))
    }
    Error(Nil) -> state
  }
}

/// Today's date in the core's local time, for the daily limit.
fn today() -> String {
  let #(date, _) =
    timestamp.to_calendar(timestamp.system_time(), calendar.local_offset())
  int.to_string(date.year)
  <> "-"
  <> string.pad_start(int.to_string(calendar.month_to_int(date.month)), 2, "0")
  <> "-"
  <> string.pad_start(int.to_string(date.day), 2, "0")
}

/// Record that a command finished. If `reply` is true, send its result back
/// to the plugin as a `CommandDone` event.
fn finish(
  state: State,
  queued: store.QueuedCommand,
  origin: Origin,
  result: Result(Value, String),
  reply: Bool,
) -> Nil {
  let _ = finish_event(state, queued, origin, result, reply)
  Nil
}

/// Like `finish`, and returns the `CommandDone` event if there is one.
fn finish_event(
  state: State,
  queued: store.QueuedCommand,
  origin: Origin,
  result: Result(Value, String),
  reply: Bool,
) -> Option(Event) {
  {
    use <- store.transaction(state.store)
    store.append(
      state.store,
      "CommandExecuted",
      Some(queued.event),
      Some(queued.plugin),
      Some(queued.id),
      json.object([
        #("command", json.string(queued.id)),
        #("result", primitive.result_to_json(result)),
        #("undo", json.null()),
      ]),
    )
    store.set_status(state.store, queued.id, store.Done)
  }
  case reply {
    True -> Some(reply_done(state, queued, origin, result))
    False -> None
  }
}

fn reply_done(
  state: State,
  queued: store.QueuedCommand,
  origin: Origin,
  result: Result(Value, String),
) -> Event {
  ingest(
    state,
    CommandDone(queued.id, result),
    Some(queued.event),
    origin,
    To(queued.plugin),
  )
}

// -------------------------------------------------------------------- runs

/// Write one `AgentStep` record: one step of a run of the assistant.
fn agent_step(
  state: State,
  queued: store.QueuedCommand,
  step: Int,
  kind: String,
  data: json.Json,
) -> Nil {
  store.append(
    state.store,
    "AgentStep",
    Some(queued.event),
    Some(queued.plugin),
    Some(queued.id),
    json.object([
      #("command", json.string(queued.id)),
      #("step", json.int(step)),
      #("kind", json.string(kind)),
      #("data", data),
    ]),
  )
  Nil
}

fn fail_now(
  state: State,
  queued: store.QueuedCommand,
  origin: Origin,
  result: Result(Value, String),
) -> State {
  finish(state, queued, origin, result, True)
  state
}

fn session_busy(state: State, key: String) -> Bool {
  dict.values(state.runs) |> list.any(fn(r) { r.session == Some(key) })
}

/// Sessions belong to the plugin that names them: two plugins can use the same
/// name without sharing a backend session.
fn session_key(plugin: String, name: String) -> String {
  plugin <> "/" <> name
}

/// A session has one run at a time, so the backend session sees the turns in
/// order. A run for a busy session waits.
fn start_or_wait(
  state: State,
  queued: store.QueuedCommand,
  origin: Origin,
  run: AgentRun,
) -> State {
  case run.backend, run.place, run.session {
    primitive.Codex, _, _ ->
      fail_now(state, queued, origin, not_yet("the Codex backend", 8))
    _, primitive.OnNode(..), _ ->
      fail_now(state, queued, origin, not_yet("RunAgent on a node", 6))
    primitive.ClaudeCode, primitive.Sandbox, Some(name) ->
      case manifest.valid_name(name) {
        False ->
          fail_now(
            state,
            queued,
            origin,
            Error(
              "bad session name \""
              <> name
              <> "\": use lowercase letters, digits, _ or -",
            ),
          )
        True -> {
          let key = session_key(queued.plugin, name)
          case session_busy(state, key) {
            True -> {
              let queue = dict.get(state.waiting, key) |> result.unwrap([])
              let waiting =
                dict.insert(
                  state.waiting,
                  key,
                  list.append(queue, [#(queued, origin)]),
                )
              State(..state, waiting:)
            }
            False -> start_agent(state, queued, origin, run, False, 0, 0)
          }
        }
      }
    primitive.ClaudeCode, primitive.Sandbox, None ->
      start_agent(state, queued, origin, run, False, 0, 0)
  }
}

/// Run `body` in a new process and send its result to the core. If the
/// process crashes, the core still gets a `RunEnded`, so a session never
/// stays busy.
fn spawn_run(
  state: State,
  queued: store.QueuedCommand,
  origin: Origin,
  kind: RunKind,
  body: fn() -> Result(claude.Final, String),
) -> process.Pid {
  let self = state.self
  process.spawn_unlinked(fn() {
    let result = case rescue(body) {
      Ok(result) -> result
      Error(crash) -> Error("the run crashed: " <> crash)
    }
    process.send(self, RunEnded(queued, origin, kind, result))
  })
}

@external(erlang, "golem_port_ffi", "rescue")
fn rescue(body: fn() -> a) -> Result(a, String)

fn start_agent(
  state: State,
  queued: store.QueuedCommand,
  origin: Origin,
  run: AgentRun,
  rebuild: Bool,
  first_step: Int,
  first_call: Int,
) -> State {
  let key = option.map(run.session, session_key(queued.plugin, _))
  let saved = case key {
    Some(k) ->
      store.session(state.store, k)
      |> result.unwrap(store.Session(k, "", False, False, 0, 0))
    None -> store.Session("", "", False, False, 0, 0)
  }
  let live = !rebuild && saved.backend_session != "" && key != None
  let since = case live, run.session {
    True, Some(name) ->
      context.After(saved.sent_upto, saved.sent_anchor, queued.plugin, name)
    _, _ -> context.Everything
  }
  case context.resolve(state.store, queued.plugin, run.context, since) {
    Error(e) -> {
      let state = fail_now(state, queued, origin, Error(e))
      next_waiting(state, key)
    }
    Ok(resolved) -> {
      // The labels only turn on, and they stay with the session.
      let private = saved.private || resolved.private
      let untrusted = saved.untrusted || resolved.untrusted
      let session = case live {
        True -> claude.Resume(saved.backend_session)
        False -> claude.NewSession(agent.new_session_id())
      }
      // Everything in the log up to now is either sent in this run or already
      // in the backend session. It is saved only if the run succeeds.
      let sent_upto = store.last_seq(state.store)
      let sent_anchor = option.unwrap(resolved.until, sent_upto + 1)
      let run_tools = tools_of_run(state, queued.plugin, run)
      let tool_key = random_text(16)
      let token = random_text(32)
      {
        use <- store.transaction(state.store)
        agent_step(
          state,
          queued,
          first_step,
          "context",
          json.object([
            #("backend", json.string("ClaudeCode")),
            #("session", json.nullable(run.session, json.string)),
            #("backend_session", json.string(session.id)),
            #("resumed", json.bool(live)),
            #("private", json.bool(private)),
            #("untrusted", json.bool(untrusted)),
            #("refs", json.preprocessed_array(resolved.refs)),
            #("dropped_history", json.int(resolved.dropped)),
            #("asked_tools", json.array(run.tools, json.string)),
            #(
              "tools",
              json.array(
                dict.keys(run_tools) |> list.sort(string.compare),
                json.string,
              ),
            ),
          ]),
        )
        case key {
          Some(k) ->
            store.put_session(
              state.store,
              store.Session(
                ..saved,
                name: k,
                backend_session: case live {
                  True -> saved.backend_session
                  False -> ""
                },
                private:,
                untrusted:,
              ),
            )
          None -> Nil
        }
      }
      let self = state.self
      let backend = state.config.backend
      let id = queued.id
      // One folder per session of each plugin. The names are checked, so the
      // path cannot leave the workspaces folder.
      let workspace =
        queued.plugin
        <> "/"
        <> option.unwrap(run.session, ".run-" <> agent.new_session_id())
      let server =
        claude.ToolServer(
          url: "http://127.0.0.1:"
            <> int.to_string(state.tool_port)
            <> "/mcp/"
            <> tool_key,
          token:,
        )
      let pid =
        spawn_run(state, queued, origin, AgentKind(run, live), fn() {
          agent.run_agent(
            backend,
            resolved.system,
            resolved.prompt,
            run.output,
            session,
            server,
            workspace,
            fn(progress) { process.send(self, RunProgress(id, progress)) },
          )
        })
      let running =
        Running(
          queued:,
          origin:,
          key: tool_key,
          token:,
          tools: run_tools,
          calls: first_call,
          private:,
          untrusted:,
          conversation: run.stream_to,
          session: key,
          steps: first_step + 1,
          sent_upto:,
          sent_anchor:,
          pid:,
        )
      State(
        ..state,
        runs: dict.insert(state.runs, id, running),
        run_keys: dict.insert(state.run_keys, tool_key, id),
      )
    }
  }
}

/// Random text from strong random bytes, as hex.
fn random_text(bytes: Int) -> String {
  crypto.strong_random_bytes(bytes) |> bit_array.base16_encode
}

fn start_infer(
  state: State,
  queued: store.QueuedCommand,
  origin: Origin,
  items: List(primitive.ContextItem),
  output: Option(Value),
  via: primitive.Provider,
) -> State {
  case via {
    primitive.CodexCli ->
      fail_now(state, queued, origin, not_yet("Infer with CodexCli", 8))
    primitive.Api(_) ->
      fail_now(
        state,
        queued,
        origin,
        Error("Infer with Api is not in the first version; use ClaudeCli"),
      )
    primitive.ClaudeCli ->
      case
        context.resolve(state.store, queued.plugin, items, context.Everything)
      {
        Error(e) -> fail_now(state, queued, origin, Error(e))
        Ok(resolved) -> {
          agent_step(
            state,
            queued,
            0,
            "context",
            json.object([
              #("backend", json.string("ClaudeCli")),
              #("private", json.bool(resolved.private)),
              #("untrusted", json.bool(resolved.untrusted)),
              #("refs", json.preprocessed_array(resolved.refs)),
              #("dropped_history", json.int(resolved.dropped)),
            ]),
          )
          let backend = state.config.backend
          let pid =
            spawn_run(state, queued, origin, InferKind(output), fn() {
              agent.infer(backend, resolved.system, resolved.prompt, output)
            })
          let running =
            Running(
              queued:,
              origin:,
              key: "",
              token: "",
              tools: dict.new(),
              calls: 0,
              private: resolved.private,
              untrusted: resolved.untrusted,
              conversation: None,
              session: None,
              steps: 1,
              sent_upto: 0,
              sent_anchor: 0,
              pid:,
            )
          State(..state, runs: dict.insert(state.runs, queued.id, running))
        }
      }
  }
}

fn run_progress(state: State, id: String, progress: agent.Progress) -> State {
  case dict.get(state.runs, id), progress {
    Error(Nil), _ -> state
    Ok(Running(conversation: Some(c), ..)), agent.Delta(text) -> {
      notify(state, Streamed(id, c, text))
      state
    }
    Ok(_), agent.Delta(_) -> state
    Ok(running), agent.Step(kind, data) -> {
      case store.command(state.store, id) {
        Ok(queued) ->
          agent_step(state, queued, running.steps, kind, value.to_json(data))
        Error(Nil) -> Nil
      }
      let running = Running(..running, steps: running.steps + 1)
      State(..state, runs: dict.insert(state.runs, id, running))
    }
  }
}

fn run_ended(
  state: State,
  queued: store.QueuedCommand,
  origin: Origin,
  kind: RunKind,
  result: Result(claude.Final, String),
) -> State {
  let id = queued.id
  case dict.get(state.runs, id) {
    // Not a run of this core (it was cut off by a restart, and already
    // finished as interrupted).
    Error(Nil) -> state
    Ok(running) -> {
      // The run's token stops working, and its waiting calls end.
      let prefix = id <> "/tool/"
      let calls =
        dict.filter(state.calls, fn(call, pair) {
          let #(_, waiter) = pair
          case string.starts_with(call, prefix) {
            True -> {
              process.send(waiter, Error("the run ended"))
              False
            }
            False -> True
          }
        })
      let state =
        State(
          ..state,
          runs: dict.delete(state.runs, id),
          run_keys: dict.delete(state.run_keys, running.key),
          calls:,
        )
      case kind, result {
        // The backend lost the session. Build the whole context again from
        // the log and start a new session. The run keeps its place.
        AgentKind(run, True), Ok(final) if final.session_lost -> {
          agent_step(
            state,
            queued,
            running.steps,
            "session_lost",
            claude.final_to_json(final),
          )
          start_agent(
            state,
            queued,
            origin,
            run,
            True,
            running.steps + 1,
            running.calls,
          )
        }
        _, _ -> end_run(state, queued, origin, kind, result, running)
      }
    }
  }
}

fn end_run(
  state: State,
  queued: store.QueuedCommand,
  origin: Origin,
  kind: RunKind,
  result: Result(claude.Final, String),
  running: Running,
) -> State {
  let id = queued.id
  let #(output, session) = case kind {
    AgentKind(run, _) -> #(run.output, run.session)
    InferKind(output) -> #(output, None)
  }
  let outcome = case result {
    Error(e) -> Error(e)
    Ok(final) ->
      case final.is_error {
        True ->
          Error(case final.errors {
            // The text is the model's; it is not repeated in the error.
            [] -> "the backend reported an error"
            errors -> string.join(errors, "; ")
          })
        False -> reply_value(final, output, session)
      }
  }
  {
    use <- store.transaction(state.store)
    agent_step(state, queued, running.steps, "result", case result {
      Ok(final) -> claude.final_to_json(final)
      Error(e) -> json.object([#("error", json.string(e))])
    })
    case running.session {
      Some(key) ->
        case store.session(state.store, key) {
          Ok(row) ->
            store.put_session(state.store, case result {
              // The backend has everything up to the start of this run.
              Ok(final) if !final.is_error && final.session != "" ->
                store.Session(
                  ..row,
                  backend_session: final.session,
                  sent_upto: running.sent_upto,
                  sent_anchor: running.sent_anchor,
                )
              // We do not know what the backend session saw. The next run
              // builds the context again from the log.
              _ -> store.Session(..row, backend_session: "")
            })
          Error(Nil) -> Nil
        }
      None -> Nil
    }
  }
  let done = finish_event(state, queued, origin, outcome, True)
  case running.conversation, outcome, done {
    Some(c), Ok(_), Some(event) ->
      store.add_conversation_item(
        state.store,
        c,
        event.id,
        queued.event,
        store.ReplyItem,
        int.to_string(event.id),
      )
    _, _, _ -> Nil
  }
  notify(
    state,
    RunFinished(
      id,
      running.conversation,
      result.map(outcome, fn(v) {
        case value.field(v, "text") {
          Ok(value.String(text)) -> text
          _ -> ""
        }
      }),
    ),
  )
  next_waiting(state, running.session)
}

/// The value of `CommandDone` for a run: `{"text", "output", "session"}`.
/// With an `output` schema, the core checks the reply against it.
fn reply_value(
  final: claude.Final,
  output: Option(Value),
  session: Option(String),
) -> Result(Value, String) {
  let checked = case output {
    None -> Ok(value.Null)
    Some(schema) -> {
      use data <- result.try(case final.structured {
        Some(data) -> Ok(data)
        None ->
          value.parse(final.text)
          |> result.replace_error("the reply is not JSON")
      })
      json_schema.check(schema, data)
      |> result.map(fn(_) { data })
      |> result.map_error(fn(e) {
        "the reply does not match the output schema: " <> e
      })
    }
  }
  use data <- result.map(checked)
  value.Object([
    #("text", value.String(final.text)),
    #("output", data),
    #("session", case session {
      Some(s) -> value.String(s)
      None -> value.Null
    }),
  ])
}

fn next_waiting(state: State, key: Option(String)) -> State {
  case key {
    None -> state
    Some(key) ->
      case dict.get(state.waiting, key) {
        Ok([#(queued, origin), ..rest]) -> {
          let state =
            State(..state, waiting: dict.insert(state.waiting, key, rest))
          case queued.command {
            primitive.RunAgent(run) ->
              start_agent(state, queued, origin, run, False, 0, 0)
            _ -> state
          }
        }
        _ -> state
      }
  }
}

// ------------------------------------------------------------------ timers

/// Erlang timers cannot wait longer than about 49 days, so wait at most a day
/// and check again.
const max_wait_ms = 86_400_000

fn schedule(state: State, plugin: String, name: String, at: String) -> State {
  let key = #(plugin, name)
  case dict.get(state.timers, key) {
    Ok(old) -> {
      process.cancel_timer(old)
      Nil
    }
    Error(Nil) -> Nil
  }
  let wait = case timestamp.parse_rfc3339(at) {
    Ok(t) ->
      timestamp.difference(timestamp.system_time(), t)
      |> duration.to_milliseconds
      |> int.max(0)
      |> int.min(max_wait_ms)
    Error(Nil) -> 0
  }
  let timer = process.send_after(state.self, wait, TimerDue(plugin, name))
  State(..state, timers: dict.insert(state.timers, key, timer))
}

fn timer_due(state: State, plugin: String, name: String) -> State {
  let state = State(..state, timers: dict.delete(state.timers, #(plugin, name)))
  case store.timer(state.store, plugin, name) {
    Error(Nil) -> state
    Ok(timer) -> {
      let due = case timestamp.parse_rfc3339(timer.at) {
        Ok(t) -> timestamp.compare(t, timestamp.system_time()) != order.Gt
        Error(Nil) -> True
      }
      case due {
        False -> schedule(state, plugin, name, timer.at)
        True -> {
          store.delete_timer(state.store, plugin, name)
          let payload = value.parse(timer.payload) |> result.unwrap(value.Null)
          // A timer starts a new chain that the system began, so `origin`
          // is FromSystem. `cause` still points at the event that set it.
          ingest(
            state,
            TimerFired(name, payload),
            Some(timer.cause),
            FromSystem,
            To(plugin),
          )
          state
        }
      }
    }
  }
}

// ---------------------------------------------------------------- recovery

fn recover(state: State) -> State {
  // 1. Commands that passed the gate but did not finish. They may or may not
  //    have run. Redo those that are safe to redo; flag the rest. This comes
  //    before step 2, so runs that step 2 starts are not taken as cut off.
  let state =
    store.commands_with_status(state.store, store.Allowed)
    |> list.fold(state, fn(state, q) {
      case q.command, safe_to_redo(q.command) {
        // A run of the model is not redone: it costs quota and could reply
        // twice. The plugin gets an error and can start a new one.
        primitive.RunAgent(..), _ | primitive.Infer(..), _ -> {
          // We do not know what the backend session saw, so the next run
          // builds its context again from the log.
          case q.command {
            primitive.RunAgent(primitive.AgentRun(session: Some(name), ..)) ->
              case store.session(state.store, session_key(q.plugin, name)) {
                Ok(row) ->
                  store.put_session(
                    state.store,
                    store.Session(..row, backend_session: ""),
                  )
                Error(Nil) -> Nil
              }
            _ -> Nil
          }
          finish(state, q, origin_of(state, q), Error(interrupted), True)
          state
        }
        // A run's own call that nobody approved: the run is gone, and the
        // tool would answer no one.
        _, True ->
          case
            is_run_call(q.id) && store.card(state.store, q.id) == Error(Nil)
          {
            True -> {
              finish(state, q, origin_of(state, q), Error(interrupted), False)
              state
            }
            False -> execute(state, q, origin_of(state, q))
          }
        _, False -> {
          store.set_status(state.store, q.id, store.Uncertain)
          state
        }
      }
    })
  // 2. Commands that were committed but never went through the gate. A
  //    run's call that got no further ends with the run.
  let state =
    store.commands_with_status(state.store, store.New)
    |> list.fold(state, fn(state, q) {
      case is_run_call(q.id) {
        True -> {
          finish(state, q, origin_of(state, q), Error(interrupted), False)
          state
        }
        False -> {
          let labels = case store.event(state.store, q.event) {
            Ok(event) -> labels_behind(state, event.body)
            Error(Nil) -> gate.NoRun
          }
          dispatch(state, q, origin_of(state, q), labels)
        }
      }
    })
  // Commands that wait for the user (Asked). A card that was never saved
  // is made again; an answer whose effect was cut off is done again: the
  // command is still Asked, so nothing ran after the answer.
  let state =
    store.commands_with_status(state.store, store.Asked)
    |> list.fold(state, fn(state, q) {
      case store.card(state.store, q.id) {
        Ok(store.StoredCard(answer: Some(choice), hash:, ..) as stored) ->
          case cards.from_stored(stored) {
            Ok(card) -> apply_answer(state, card, q, choice, hash)
            Error(Nil) -> state
          }
        Ok(_) -> state
        Error(Nil) ->
          case q.command {
            primitive.UseTool(..) -> {
              let labels = case store.event(state.store, q.event) {
                Ok(event) -> labels_behind(state, event.body)
                Error(Nil) -> gate.NoRun
              }
              let #(_, untrusted) = case is_run_call(q.id) {
                True -> store.run_labels(state.store, run_of_call(q.id))
                False ->
                  case dict.get(state.plugins, q.plugin) {
                    Ok(loaded) -> manifest.labels(loaded.manifest)
                    Error(Nil) -> #(True, True)
                  }
              }
              let untrusted = case labels {
                gate.Run(untrusted: u, ..) -> untrusted || u
                gate.NoRun -> untrusted
              }
              ask_approval(state, q, 2, primitive.main, untrusted)
              state
            }
            primitive.AskUser(..) -> execute(state, q, origin_of(state, q))
            _ -> state
          }
      }
    })
  // Each External command that may or may not have run (Uncertain) asks the
  // user. An answered card is never used again: if a redo was cut off too,
  // that is a new uncertainty, and it gets a new card.
  store.commands_with_status(state.store, store.Uncertain)
  |> list.each(fn(q) {
    case q.command, open_unsure(state, q.id, 1) {
      _, Ok(_) -> Nil
      primitive.UseTool(tool:, args:), Error(n) ->
        show_card(state, cards.unsure(unsure_id(q.id, n), q.plugin, tool, args))
      _, _ -> Nil
    }
  })
  // 3. Events that plugins did not process.
  dict.each(state.plugins, fn(name, loaded) {
    store.pending_events(state.store, name, loaded.row.last_event)
    |> list.each(fn(event) { process.send(loaded.worker, Deliver(event)) })
  })
  // 4. Timers. Those that were missed fire now.
  store.timers(state.store)
  |> list.fold(state, fn(state, t) { schedule(state, t.plugin, t.name, t.at) })
}

const interrupted = "interrupted: the core restarted while this run was going"

/// The ids of a run's tool calls are `<run>/tool/<n>`.
fn is_run_call(id: String) -> Bool {
  string.contains(id, "/tool/")
}

fn run_of_call(id: String) -> String {
  case string.split_once(id, "/tool/") {
    Ok(#(run, _)) -> run
    Error(Nil) -> id
  }
}

fn origin_of(state: State, queued: store.QueuedCommand) -> Origin {
  case store.event(state.store, queued.event) {
    Ok(event) -> event.origin
    Error(Nil) -> FromSystem
  }
}

/// Commands that only change things inside the system, and tools marked
/// ReadOnly or Reversible, are safe to redo.
fn safe_to_redo(command: Command) -> Bool {
  case command {
    primitive.UseTool(tool:, ..) ->
      case tools.find(tool) {
        Ok(t) -> t.effect != tools.External
        Error(Nil) -> False
      }
    primitive.RunAgent(..) | primitive.Infer(..) -> False
    _ -> True
  }
}

// ----------------------------------------------------------------- workers

type WorkerMessage {
  Deliver(Event)
  Replace(module: String, manifest: Manifest)
  StopWorker
}

type Worker {
  Worker(
    core: Subject(Message),
    name: String,
    module: String,
    manifest: Manifest,
    state: String,
  )
}

fn start_worker(
  core: Subject(Message),
  row: store.Plugin,
  manifest: Manifest,
) -> Result(Subject(WorkerMessage), String) {
  actor.new(Worker(
    core:,
    name: row.name,
    module: row.module,
    manifest:,
    state: row.state,
  ))
  |> actor.on_message(worker_handle)
  |> actor.start
  |> result.map(fn(started) { started.data })
  |> result.map_error(string.inspect)
}

fn worker_handle(
  worker: Worker,
  message: WorkerMessage,
) -> actor.Next(Worker, WorkerMessage) {
  case message {
    Deliver(event) -> {
      let outcome =
        runtime.update(worker.module, worker.manifest, worker.state, event)
      process.send(
        worker.core,
        Computed(worker.name, worker.module, event, worker.state, outcome),
      )
      case outcome {
        runtime.Updated(state, _) -> actor.continue(Worker(..worker, state:))
        runtime.Failed(_) -> actor.continue(worker)
      }
    }
    Replace(module, manifest) ->
      actor.continue(Worker(..worker, module:, manifest:))
    StopWorker -> actor.stop()
  }
}
