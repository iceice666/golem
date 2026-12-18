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
import gleam/time/duration
import gleam/time/timestamp
import golem/agent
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
import golem/runtime
import golem/store.{type Store, QueuedCommand}
import golem/tools
import golem/value.{type Value}
import golem/wasm

// ------------------------------------------------------------------ types

/// What the core tells the user interface. The web interface and the
/// development shell listen to these.
pub type Notice {
  Told(command: String, conversation: String, text: String, origin: Origin)
  UpdateFailed(plugin: String, event: Int, reason: String)
  /// The gate asked the user. Cards come in step 3.
  Waiting(command: String, plugin: String, summary: String)
  Uncertain(command: String, plugin: String, summary: String)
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
  Listen(Subject(Notice))
  Shutdown(reply: Subject(Nil))
}

type RunKind {
  /// `resumed` is true when the run continued a live backend session.
  AgentKind(run: AgentRun, resumed: Bool)
  InferKind(output: Option(Value))
}

/// A `RunAgent` or `Infer` that is going on.
type Running {
  Running(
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
  )
}

pub type Core =
  Subject(Message)

// -------------------------------------------------------------------- API

/// Open the store at `path`, load every installed plugin, and recover from
/// the last run: commands that did not finish, events that were not processed,
/// and timers.
pub fn start(path: String) -> Result(Core, String) {
  start_with(path, config.default())
}

pub fn start_with(path: String, config: Config) -> Result(Core, String) {
  actor.new_with_initialiser(30_000, fn(self) {
    use store <- result.try(store.open(path))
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
    UserMessage(conversation:, ..) ->
      store.add_conversation_item(
        state.store,
        conversation,
        event.id,
        event.id,
        store.UserItem,
        int.to_string(event.id),
      )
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
      list.fold(queued, state, fn(state, q) { dispatch(state, q, event.origin) })
    }
  }
}

pub fn command_id(event: Int, plugin: String, index: Int) -> String {
  int.to_string(event) <> "/" <> plugin <> "/" <> int.to_string(index)
}

// --------------------------------------------------------- gate and execute

fn dispatch(
  state: State,
  queued: store.QueuedCommand,
  origin: Origin,
) -> State {
  case dict.get(state.plugins, queued.plugin) {
    Error(Nil) -> state
    Ok(loaded) -> {
      let verdict = gate.decide(loaded.manifest, queued.command, gate.NoRun)
      let status = case verdict.decision {
        gate.Allow -> store.Allowed
        gate.Ask -> store.Asked
        gate.Deny(_) -> store.Done
      }
      {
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
            #("answer", json.null()),
          ]),
        )
        store.set_status(state.store, queued.id, status)
      }
      case verdict.decision {
        gate.Allow -> execute(state, queued, origin)
        gate.Ask -> {
          notify(
            state,
            Waiting(queued.id, queued.plugin, summary(queued.command)),
          )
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

fn summary(command: Command) -> String {
  json.to_string(primitive.command_to_json(command))
}

fn not_yet(what: String, step: Int) -> Result(Value, String) {
  Error(what <> " comes in step " <> int.to_string(step) <> " of the spec")
}

fn execute(state: State, queued: store.QueuedCommand, origin: Origin) -> State {
  case queued.command {
    primitive.Tell(conversation, text) -> {
      finish(state, queued, origin, Ok(value.Null), False)
      store.add_conversation_item(
        state.store,
        conversation,
        store.last_seq(state.store),
        queued.event,
        store.TellItem,
        queued.id,
      )
      notify(state, Told(queued.id, conversation, text, origin))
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

    primitive.Reply(call, _) -> {
      // The tool server, which waits for replies, comes in step 3.
      finish(
        state,
        queued,
        origin,
        Error("no assistant run waits for call " <> call <> " (step 3)"),
        False,
      )
      state
    }

    primitive.UseTool(tool, _) -> {
      let step = case tools.find(tool) {
        Ok(t) -> t.step
        Error(Nil) -> 3
      }
      finish(state, queued, origin, not_yet("tool " <> tool, step), True)
      state
    }
    primitive.RunAgent(run) -> start_or_wait(state, queued, origin, run)
    primitive.Infer(items, output, via) ->
      start_infer(state, queued, origin, items, output, via)
    primitive.AskUser(..) -> {
      finish(state, queued, origin, not_yet("AskUser", 3), True)
      state
    }
  }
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
            False -> start_agent(state, queued, origin, run, False, 0)
          }
        }
      }
    primitive.ClaudeCode, primitive.Sandbox, None ->
      start_agent(state, queued, origin, run, False, 0)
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
            #("tools", json.array(run.tools, json.string)),
            #(
              "tools_note",
              json.string("Golem tools come with the tool server in step 3"),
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
      let pid =
        spawn_run(state, queued, origin, AgentKind(run, live), fn() {
          agent.run_agent(
            backend,
            resolved.system,
            resolved.prompt,
            run.output,
            session,
            workspace,
            fn(progress) { process.send(self, RunProgress(id, progress)) },
          )
        })
      let running =
        Running(
          conversation: run.stream_to,
          session: key,
          steps: first_step + 1,
          sent_upto:,
          sent_anchor:,
          pid:,
        )
      State(..state, runs: dict.insert(state.runs, id, running))
    }
  }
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
      let state = State(..state, runs: dict.delete(state.runs, id))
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
          start_agent(state, queued, origin, run, True, running.steps + 1)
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
              start_agent(state, queued, origin, run, False, 0)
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
        _, True -> execute(state, q, origin_of(state, q))
        _, False -> {
          store.set_status(state.store, q.id, store.Uncertain)
          notify(state, Uncertain(q.id, q.plugin, summary(q.command)))
          state
        }
      }
    })
  // 2. Commands that were committed but never went through the gate.
  let state =
    store.commands_with_status(state.store, store.New)
    |> list.fold(state, fn(state, q) { dispatch(state, q, origin_of(state, q)) })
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
