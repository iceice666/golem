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
import golem/gate
import golem/manifest.{type Manifest}
import golem/primitive.{
  type Command, type Event, type EventBody, type Origin, CommandDone, Emitted,
  FeedItem, FromSystem, TimerFired, UserMessage,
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
  Listen(Subject(Notice))
  Shutdown(reply: Subject(Nil))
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
  )
}

pub type Core =
  Subject(Message)

// -------------------------------------------------------------------- API

/// Open the store at `path`, load every installed plugin, and recover from
/// the last run: commands that did not finish, events that were not processed,
/// and timers.
pub fn start(path: String) -> Result(Core, String) {
  actor.new_with_initialiser(30_000, fn(self) {
    use store <- result.try(store.open(path))
    let state =
      State(
        self:,
        store:,
        plugins: dict.new(),
        listeners: [],
        timers: dict.new(),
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
  process.call(core, 10_000, fn(reply) {
    Ingest(
      UserMessage(conversation, text),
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

    Shutdown(reply) -> {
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
    primitive.RunAgent(..) -> {
      finish(state, queued, origin, not_yet("RunAgent", 2), True)
      state
    }
    primitive.Infer(..) -> {
      finish(state, queued, origin, not_yet("Infer", 2), True)
      state
    }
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
    True -> reply_done(state, queued, origin, result)
    False -> Nil
  }
}

fn reply_done(
  state: State,
  queued: store.QueuedCommand,
  origin: Origin,
  result: Result(Value, String),
) -> Nil {
  ingest(
    state,
    CommandDone(queued.id, result),
    Some(queued.event),
    origin,
    To(queued.plugin),
  )
  Nil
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
  // 1. Commands that were committed but never went through the gate.
  let state =
    store.commands_with_status(state.store, store.New)
    |> list.fold(state, fn(state, q) { dispatch(state, q, origin_of(state, q)) })
  // 2. Commands that passed the gate but did not finish. They may or may not
  //    have run. Redo those that are safe to redo; flag the rest.
  let state =
    store.commands_with_status(state.store, store.Allowed)
    |> list.fold(state, fn(state, q) {
      case safe_to_redo(q.command) {
        True -> execute(state, q, origin_of(state, q))
        False -> {
          store.set_status(state.store, q.id, store.Uncertain)
          notify(state, Uncertain(q.id, q.plugin, summary(q.command)))
          state
        }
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
