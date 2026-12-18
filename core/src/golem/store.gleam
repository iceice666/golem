//// Everything the core keeps, in one SQLite file in WAL mode.
////
//// - `log` is the event log. It is the only source of truth and only grows.
//// - `plugins` holds each plugin's approved declaration, version and latest state.
//// - `snapshots` holds a plugin's state from before each new version was loaded.
//// - `event_targets`, `commands`, `timers` and `conversation_items` are
////   indexes that the core can rebuild from the log. They make restart,
////   timers and history simple.
//// - `sessions` maps a session name to the backend's session id and the run
////   labels that carry over. The backend session is only a cache.
//// - `cards` holds what each card showed the user, its hash, and the answer.
//// - `held` holds proactive messages over the daily limit, until the user
////   opens the conversation; `proactive` counts them per day.
////
//// Only the core process writes, so writes never interleave.

import gleam/bit_array
import gleam/crypto
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/calendar
import gleam/time/timestamp
import golem/primitive.{type Command, type Event, type EventBody, type Origin}
import sqlight

pub type Store {
  Store(db: sqlight.Connection)
}

const schema =
  "
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;
CREATE TABLE IF NOT EXISTS log (
  seq INTEGER PRIMARY KEY,
  kind TEXT NOT NULL,
  at TEXT NOT NULL,
  event INTEGER,
  plugin TEXT,
  command TEXT,
  data TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS log_event ON log(event);
CREATE INDEX IF NOT EXISTS log_command ON log(command);
CREATE TABLE IF NOT EXISTS event_targets (
  event INTEGER NOT NULL,
  plugin TEXT NOT NULL,
  PRIMARY KEY (plugin, event)
);
CREATE TABLE IF NOT EXISTS modules (
  hash TEXT PRIMARY KEY,
  bytes BLOB NOT NULL
);
CREATE TABLE IF NOT EXISTS plugins (
  name TEXT PRIMARY KEY,
  manifest TEXT NOT NULL,
  module TEXT NOT NULL,
  source TEXT NOT NULL,
  state TEXT NOT NULL,
  last_event INTEGER NOT NULL,
  updates INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS snapshots (
  id INTEGER PRIMARY KEY,
  plugin TEXT NOT NULL,
  manifest TEXT NOT NULL,
  module TEXT NOT NULL,
  source TEXT NOT NULL,
  state TEXT NOT NULL,
  last_event INTEGER NOT NULL,
  updates INTEGER NOT NULL,
  at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS commands (
  id TEXT PRIMARY KEY,
  plugin TEXT NOT NULL,
  event INTEGER NOT NULL,
  body TEXT NOT NULL,
  status TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS commands_status ON commands(status);
CREATE TABLE IF NOT EXISTS timers (
  plugin TEXT NOT NULL,
  name TEXT NOT NULL,
  at TEXT NOT NULL,
  payload TEXT NOT NULL,
  cause INTEGER NOT NULL,
  PRIMARY KEY (plugin, name)
);
CREATE TABLE IF NOT EXISTS conversation_items (
  conversation TEXT NOT NULL,
  seq INTEGER NOT NULL,
  anchor INTEGER NOT NULL,
  kind TEXT NOT NULL,
  ref TEXT NOT NULL,
  PRIMARY KEY (conversation, seq)
);
CREATE TABLE IF NOT EXISTS sessions (
  name TEXT PRIMARY KEY,
  backend_session TEXT NOT NULL,
  private INTEGER NOT NULL,
  untrusted INTEGER NOT NULL,
  sent_upto INTEGER NOT NULL,
  sent_anchor INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS cards (
  id TEXT PRIMARY KEY,
  plugin TEXT NOT NULL,
  kind TEXT NOT NULL,
  content TEXT NOT NULL,
  hash TEXT NOT NULL,
  answer TEXT,
  at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS held (
  command TEXT PRIMARY KEY,
  conversation TEXT NOT NULL,
  text TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS proactive (
  day TEXT PRIMARY KEY,
  n INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS proposals (
  id INTEGER PRIMARY KEY,
  plugin TEXT NOT NULL,
  command TEXT NOT NULL,
  conversation TEXT NOT NULL,
  base_module TEXT NOT NULL,
  status TEXT NOT NULL,
  sha TEXT NOT NULL,
  module TEXT NOT NULL,
  manifest TEXT NOT NULL,
  message TEXT NOT NULL,
  at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS trials (
  plugin TEXT PRIMARY KEY,
  seen INTEGER NOT NULL,
  failed INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS start_snapshots (
  id INTEGER PRIMARY KEY
);
CREATE TABLE IF NOT EXISTS memory_subjects (
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL,
  name TEXT NOT NULL,
  aliases TEXT NOT NULL,
  addresses TEXT NOT NULL,
  archived INTEGER NOT NULL,
  last_loaded TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS memory_entries (
  id TEXT PRIMARY KEY,
  subject TEXT NOT NULL,
  kind TEXT NOT NULL,
  pointer TEXT NOT NULL,
  text TEXT NOT NULL,
  origin TEXT NOT NULL,
  refs TEXT NOT NULL,
  since TEXT NOT NULL,
  until TEXT NOT NULL,
  links TEXT NOT NULL,
  status TEXT NOT NULL,
  contradicts INTEGER NOT NULL,
  replaces TEXT NOT NULL,
  by TEXT NOT NULL,
  at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS work_topics (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL UNIQUE,
  node TEXT NOT NULL,
  folder TEXT NOT NULL,
  created TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS work_sessions (
  id TEXT PRIMARY KEY,
  topic TEXT NOT NULL,
  node TEXT NOT NULL,
  folder TEXT NOT NULL,
  backend_session TEXT NOT NULL,
  status TEXT NOT NULL,
  created TEXT NOT NULL,
  updated TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS work_runs (
  id TEXT PRIMARY KEY,
  session TEXT NOT NULL,
  task TEXT NOT NULL,
  by TEXT NOT NULL,
  command TEXT NOT NULL,
  status TEXT NOT NULL,
  started TEXT NOT NULL,
  ended TEXT NOT NULL,
  result TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS session_memory (
  session TEXT NOT NULL,
  ref TEXT NOT NULL,
  PRIMARY KEY (session, ref)
);
"

pub fn open(path: String) -> Result(Store, String) {
  use db <- result.try(sqlight.open(path) |> result.map_error(db_error))
  use _ <- result.try(sqlight.exec(schema, db) |> result.map_error(db_error))
  Ok(Store(db))
}

pub fn close(store: Store) -> Nil {
  let _ = sqlight.close(store.db)
  Nil
}

pub fn db_error(e: sqlight.Error) -> String {
  "sqlite: " <> e.message
}

fn exec(store: Store, sql: String, args: List(sqlight.Value)) -> Nil {
  let assert Ok(_) = sqlight.query(sql, store.db, args, decode.success(Nil))
  Nil
}

fn query(store: Store, sql: String, args: List(sqlight.Value), decoder) {
  let assert Ok(rows) = sqlight.query(sql, store.db, args, decoder)
  rows
}

/// Run `f` in one SQLite transaction. A crash inside rolls everything back.
pub fn transaction(store: Store, f: fn() -> a) -> a {
  let assert Ok(_) = sqlight.exec("BEGIN IMMEDIATE", store.db)
  let out = f()
  let assert Ok(_) = sqlight.exec("COMMIT", store.db)
  out
}

/// The current time in RFC 3339, UTC, whole seconds.
pub fn now() -> String {
  let #(seconds, _) =
    timestamp.system_time() |> timestamp.to_unix_seconds_and_nanoseconds
  timestamp.from_unix_seconds(seconds)
  |> timestamp.to_rfc3339(calendar.utc_offset)
}

pub fn hash(text: String) -> String {
  crypto.hash(crypto.Sha256, bit_array.from_string(text))
  |> bit_array.base16_encode
  |> string.lowercase
}

// ------------------------------------------------------------------- log

pub type Record {
  Record(
    seq: Int,
    kind: String,
    at: String,
    event: Option(Int),
    plugin: Option(String),
    command: Option(String),
    data: String,
  )
}

fn record_decoder() {
  use seq <- decode.field(0, decode.int)
  use kind <- decode.field(1, decode.string)
  use at <- decode.field(2, decode.string)
  use event <- decode.field(3, decode.optional(decode.int))
  use plugin <- decode.field(4, decode.optional(decode.string))
  use command <- decode.field(5, decode.optional(decode.string))
  use data <- decode.field(6, decode.string)
  decode.success(Record(seq:, kind:, at:, event:, plugin:, command:, data:))
}

const record_columns = "seq, kind, at, event, plugin, command, data"

fn next_seq(store: Store) -> Int {
  let assert [seq] =
    query(store, "SELECT IFNULL(MAX(seq), 0) + 1 FROM log", [], {
      use n <- decode.field(0, decode.int)
      decode.success(n)
    })
  seq
}

/// Append one record to the log and return its sequence number.
pub fn append(
  store: Store,
  kind: String,
  event: Option(Int),
  plugin: Option(String),
  command: Option(String),
  data: Json,
) -> Int {
  let seq = next_seq(store)
  exec(
    store,
    "INSERT INTO log (seq, kind, at, event, plugin, command, data) VALUES (?, ?, ?, ?, ?, ?, ?)",
    [
      sqlight.int(seq),
      sqlight.text(kind),
      sqlight.text(now()),
      sqlight.nullable(sqlight.int, event),
      sqlight.nullable(sqlight.text, plugin),
      sqlight.nullable(sqlight.text, command),
      sqlight.text(json.to_string(data)),
    ],
  )
  seq
}

/// The sequence number of the last record in the log.
pub fn last_seq(store: Store) -> Int {
  next_seq(store) - 1
}

pub fn records(store: Store, after: Int, limit: Int) -> List(Record) {
  query(
    store,
    "SELECT "
      <> record_columns
      <> " FROM log WHERE seq > ? ORDER BY seq LIMIT ?",
    [sqlight.int(after), sqlight.int(limit)],
    record_decoder(),
  )
}

pub fn records_about_event(store: Store, event: Int) -> List(Record) {
  query(
    store,
    "SELECT " <> record_columns <> " FROM log WHERE event = ? ORDER BY seq",
    [sqlight.int(event)],
    record_decoder(),
  )
}

pub fn records_about_command(store: Store, command: String) -> List(Record) {
  query(
    store,
    "SELECT " <> record_columns <> " FROM log WHERE command = ? ORDER BY seq",
    [sqlight.text(command)],
    record_decoder(),
  )
}

pub fn records_of_kind(store: Store, kind: String) -> List(Record) {
  query(
    store,
    "SELECT " <> record_columns <> " FROM log WHERE kind = ? ORDER BY seq",
    [sqlight.text(kind)],
    record_decoder(),
  )
}

// ---------------------------------------------------------------- events

/// Write an `EventReceived` record. The event's id is the record's sequence number.
pub fn add_event(
  store: Store,
  cause: Option(Int),
  origin: Origin,
  body: EventBody,
  targets: List(String),
) -> Event {
  use <- transaction(store)
  let id = next_seq(store)
  let event = primitive.Event(id:, cause:, origin:, at: now(), body:)
  let seq =
    append(
      store,
      "EventReceived",
      Some(id),
      None,
      None,
      json.object([
        #("event", primitive.event_to_json(event)),
        #("targets", json.array(targets, json.string)),
      ]),
    )
  let assert True = seq == id
  list.each(targets, fn(plugin) {
    exec(store, "INSERT INTO event_targets (event, plugin) VALUES (?, ?)", [
      sqlight.int(id),
      sqlight.text(plugin),
    ])
  })
  event
}

fn event_from_record() {
  use data <- decode.field(0, decode.string)
  let assert Ok(event) =
    json.parse(data, decode.at(["event"], primitive.event_decoder()))
  decode.success(event)
}

pub fn event(store: Store, id: Int) -> Result(Event, Nil) {
  query(
    store,
    "SELECT data FROM log WHERE seq = ? AND kind = 'EventReceived'",
    [sqlight.int(id)],
    event_from_record(),
  )
  |> list.first
}

/// Events sent to `plugin` that it has not processed yet, in order.
pub fn pending_events(store: Store, plugin: String, after: Int) -> List(Event) {
  query(
    store,
    "SELECT l.data FROM event_targets t JOIN log l ON l.seq = t.event
     WHERE t.plugin = ? AND t.event > ? ORDER BY t.event",
    [sqlight.text(plugin), sqlight.int(after)],
    event_from_record(),
  )
}

/// Events sent to `plugin` after `after` and up to `until`, for replay.
pub fn events_between(
  store: Store,
  plugin: String,
  after: Int,
  until: Int,
) -> List(Event) {
  query(
    store,
    "SELECT l.data FROM event_targets t JOIN log l ON l.seq = t.event
     WHERE t.plugin = ? AND t.event > ? AND t.event <= ? ORDER BY t.event",
    [sqlight.text(plugin), sqlight.int(after), sqlight.int(until)],
    event_from_record(),
  )
}

// --------------------------------------------------------------- plugins

pub type Plugin {
  Plugin(
    name: String,
    manifest: String,
    module: String,
    source: String,
    state: String,
    last_event: Int,
    updates: Int,
  )
}

/// A plugin's version: the hash of its module and where its source came from.
pub fn version(plugin: Plugin) -> String {
  string.slice(plugin.module, 0, 16) <> "@" <> plugin.source
}

fn plugin_decoder() {
  use name <- decode.field(0, decode.string)
  use manifest <- decode.field(1, decode.string)
  use module <- decode.field(2, decode.string)
  use source <- decode.field(3, decode.string)
  use state <- decode.field(4, decode.string)
  use last_event <- decode.field(5, decode.int)
  use updates <- decode.field(6, decode.int)
  decode.success(Plugin(
    name:,
    manifest:,
    module:,
    source:,
    state:,
    last_event:,
    updates:,
  ))
}

const plugin_columns =
  "name, manifest, module, source, state, last_event, updates"

pub fn plugins(store: Store) -> List(Plugin) {
  query(
    store,
    "SELECT " <> plugin_columns <> " FROM plugins ORDER BY name",
    [],
    plugin_decoder(),
  )
}

pub fn plugin(store: Store, name: String) -> Result(Plugin, Nil) {
  query(
    store,
    "SELECT " <> plugin_columns <> " FROM plugins WHERE name = ?",
    [sqlight.text(name)],
    plugin_decoder(),
  )
  |> list.first
}

pub fn save_module(store: Store, hash: String, bytes: BitArray) -> Nil {
  exec(store, "INSERT OR IGNORE INTO modules (hash, bytes) VALUES (?, ?)", [
    sqlight.text(hash),
    sqlight.blob(bytes),
  ])
}

pub fn module_bytes(store: Store, hash: String) -> Result(BitArray, Nil) {
  query(
    store,
    "SELECT bytes FROM modules WHERE hash = ?",
    [sqlight.text(hash)],
    {
      use b <- decode.field(0, decode.bit_array)
      decode.success(b)
    },
  )
  |> list.first
}

/// Save a snapshot of a plugin as it is now. Returns the snapshot id.
pub fn snapshot(store: Store, plugin: Plugin) -> Int {
  let assert [id] =
    query(
      store,
      "INSERT INTO snapshots (plugin, manifest, module, source, state, last_event, updates, at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?) RETURNING id",
      [
        sqlight.text(plugin.name),
        sqlight.text(plugin.manifest),
        sqlight.text(plugin.module),
        sqlight.text(plugin.source),
        sqlight.text(plugin.state),
        sqlight.int(plugin.last_event),
        sqlight.int(plugin.updates),
        sqlight.text(now()),
      ],
      {
        use id <- decode.field(0, decode.int)
        decode.success(id)
      },
    )
  id
}

/// The latest snapshot of a plugin, as a `Plugin` row.
pub fn latest_snapshot(store: Store, name: String) -> Result(Plugin, Nil) {
  query(
    store,
    "SELECT plugin, manifest, module, source, state, last_event, updates
     FROM snapshots WHERE plugin = ? ORDER BY id DESC LIMIT 1",
    [sqlight.text(name)],
    plugin_decoder(),
  )
  |> list.first
}

pub fn put_plugin(store: Store, plugin: Plugin) -> Nil {
  exec(
    store,
    "INSERT INTO plugins (name, manifest, module, source, state, last_event, updates)
     VALUES (?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(name) DO UPDATE SET manifest = excluded.manifest,
       module = excluded.module, source = excluded.source, state = excluded.state,
       last_event = excluded.last_event, updates = excluded.updates",
    [
      sqlight.text(plugin.name),
      sqlight.text(plugin.manifest),
      sqlight.text(plugin.module),
      sqlight.text(plugin.source),
      sqlight.text(plugin.state),
      sqlight.int(plugin.last_event),
      sqlight.int(plugin.updates),
    ],
  )
}

/// The newest event id in the log, or 0.
pub fn last_event(store: Store) -> Int {
  let assert [n] =
    query(
      store,
      "SELECT IFNULL(MAX(seq), 0) FROM log WHERE kind = 'EventReceived'",
      [],
      {
        use n <- decode.field(0, decode.int)
        decode.success(n)
      },
    )
  n
}

// -------------------------------------------------------------- commands

pub type CommandStatus {
  /// Committed with its update, not yet through the gate.
  New
  /// The gate let it through; it has not finished.
  Allowed
  /// Waiting for the user.
  Asked
  /// Finished, or refused, or failed.
  Done
  /// The core restarted while it ran, and it may have had an effect.
  Uncertain
}

pub fn status_name(status: CommandStatus) -> String {
  case status {
    New -> "new"
    Allowed -> "allowed"
    Asked -> "asked"
    Done -> "done"
    Uncertain -> "uncertain"
  }
}

pub type QueuedCommand {
  QueuedCommand(id: String, plugin: String, event: Int, command: Command)
}

pub fn add_command(store: Store, queued: QueuedCommand) -> Nil {
  exec(
    store,
    "INSERT OR IGNORE INTO commands (id, plugin, event, body, status) VALUES (?, ?, ?, ?, 'new')",
    [
      sqlight.text(queued.id),
      sqlight.text(queued.plugin),
      sqlight.int(queued.event),
      sqlight.text(json.to_string(primitive.command_to_json(queued.command))),
    ],
  )
}

pub fn set_status(store: Store, id: String, status: CommandStatus) -> Nil {
  exec(store, "UPDATE commands SET status = ? WHERE id = ?", [
    sqlight.text(status_name(status)),
    sqlight.text(id),
  ])
}

pub fn commands_with_status(
  store: Store,
  status: CommandStatus,
) -> List(QueuedCommand) {
  query(
    store,
    "SELECT id, plugin, event, body FROM commands WHERE status = ? ORDER BY event, id",
    [sqlight.text(status_name(status))],
    {
      use id <- decode.field(0, decode.string)
      use plugin <- decode.field(1, decode.string)
      use event <- decode.field(2, decode.int)
      use body <- decode.field(3, decode.string)
      let assert Ok(command) = json.parse(body, primitive.command_decoder())
      decode.success(QueuedCommand(id:, plugin:, event:, command:))
    },
  )
}

pub fn command_status(store: Store, id: String) -> Result(String, Nil) {
  query(store, "SELECT status FROM commands WHERE id = ?", [sqlight.text(id)], {
    use s <- decode.field(0, decode.string)
    decode.success(s)
  })
  |> list.first
}

// ---------------------------------------------------------------- timers

pub type Timer {
  Timer(plugin: String, name: String, at: String, payload: String, cause: Int)
}

pub fn put_timer(store: Store, timer: Timer) -> Nil {
  exec(
    store,
    "INSERT INTO timers (plugin, name, at, payload, cause) VALUES (?, ?, ?, ?, ?)
     ON CONFLICT(plugin, name) DO UPDATE SET at = excluded.at,
       payload = excluded.payload, cause = excluded.cause",
    [
      sqlight.text(timer.plugin),
      sqlight.text(timer.name),
      sqlight.text(timer.at),
      sqlight.text(timer.payload),
      sqlight.int(timer.cause),
    ],
  )
}

pub fn timer(store: Store, plugin: String, name: String) -> Result(Timer, Nil) {
  timers_where(store, "WHERE plugin = ? AND name = ?", [
    sqlight.text(plugin),
    sqlight.text(name),
  ])
  |> list.first
}

pub fn timers(store: Store) -> List(Timer) {
  timers_where(store, "", [])
}

fn timers_where(store: Store, where: String, args) -> List(Timer) {
  query(
    store,
    "SELECT plugin, name, at, payload, cause FROM timers "
      <> where
      <> " ORDER BY at",
    args,
    {
      use plugin <- decode.field(0, decode.string)
      use name <- decode.field(1, decode.string)
      use at <- decode.field(2, decode.string)
      use payload <- decode.field(3, decode.string)
      use cause <- decode.field(4, decode.int)
      decode.success(Timer(plugin:, name:, at:, payload:, cause:))
    },
  )
}

pub fn delete_timer(store: Store, plugin: String, name: String) -> Nil {
  exec(store, "DELETE FROM timers WHERE plugin = ? AND name = ?", [
    sqlight.text(plugin),
    sqlight.text(name),
  ])
}

pub fn command(store: Store, id: String) -> Result(QueuedCommand, Nil) {
  query(
    store,
    "SELECT id, plugin, event, body FROM commands WHERE id = ?",
    [sqlight.text(id)],
    {
      use id <- decode.field(0, decode.string)
      use plugin <- decode.field(1, decode.string)
      use event <- decode.field(2, decode.int)
      use body <- decode.field(3, decode.string)
      let assert Ok(command) = json.parse(body, primitive.command_decoder())
      decode.success(QueuedCommand(id:, plugin:, event:, command:))
    },
  )
  |> list.first
}

// ---------------------------------------------------------- conversations

/// One entry in a conversation's history. The text stays in the log; `ref`
/// says where.
pub type ItemKind {
  /// A `UserMessage`. `ref` is its event id.
  UserItem
  /// The reply of a run that streamed to the conversation. `ref` is the id of
  /// its `CommandDone` event.
  ReplyItem
  /// A `Tell`. `ref` is the command id.
  TellItem
}

/// `seq` is where the item is in the log. `anchor` is the event that the item
/// answers: the message itself for a `UserItem`, the event whose update
/// returned the command for the others. History is in `anchor` order, so a
/// reply comes right after the message it answers.
pub type ConversationItem {
  ConversationItem(seq: Int, anchor: Int, kind: ItemKind, ref: String)
}

fn kind_name(kind: ItemKind) -> String {
  case kind {
    UserItem -> "user"
    ReplyItem -> "reply"
    TellItem -> "tell"
  }
}

pub fn add_conversation_item(
  store: Store,
  conversation: String,
  seq: Int,
  anchor: Int,
  kind: ItemKind,
  ref: String,
) -> Nil {
  exec(
    store,
    "INSERT OR IGNORE INTO conversation_items (conversation, seq, anchor, kind, ref) VALUES (?, ?, ?, ?, ?)",
    [
      sqlight.text(conversation),
      sqlight.int(seq),
      sqlight.int(anchor),
      sqlight.text(kind_name(kind)),
      sqlight.text(ref),
    ],
  )
}

/// The items of a conversation, oldest first.
pub fn conversation_items(
  store: Store,
  conversation: String,
) -> List(ConversationItem) {
  query(
    store,
    "SELECT seq, anchor, kind, ref FROM conversation_items WHERE conversation = ? ORDER BY anchor, seq",
    [sqlight.text(conversation)],
    {
      use seq <- decode.field(0, decode.int)
      use anchor <- decode.field(1, decode.int)
      use kind <- decode.field(2, decode.string)
      use ref <- decode.field(3, decode.string)
      let kind = case kind {
        "reply" -> ReplyItem
        "tell" -> TellItem
        _ -> UserItem
      }
      decode.success(ConversationItem(seq:, anchor:, kind:, ref:))
    },
  )
}

/// Whether `event` was sent to `plugin`.
pub fn sent_to(store: Store, event: Int, plugin: String) -> Bool {
  query(
    store,
    "SELECT 1 FROM event_targets WHERE event = ? AND plugin = ?",
    [sqlight.int(event), sqlight.text(plugin)],
    decode.success(Nil),
  )
  != []
}

/// The labels of a run (`RunAgent` or `Infer`): its first `AgentStep` gives
/// the labels it started with, and later `labels` steps turn more on.
/// `#(private, untrusted)`. A run that has no record counts as both.
pub fn run_labels(store: Store, command: String) -> #(Bool, Bool) {
  let steps =
    query(
      store,
      "SELECT data FROM log WHERE command = ? AND kind = 'AgentStep' ORDER BY seq",
      [sqlight.text(command)],
      {
        use data <- decode.field(0, decode.string)
        decode.success(data)
      },
    )
    |> list.filter_map(fn(data) {
      json.parse(data, {
        use private <- decode.subfield(["data", "private"], decode.bool)
        use untrusted <- decode.subfield(["data", "untrusted"], decode.bool)
        decode.success(#(private, untrusted))
      })
      |> result.replace_error(Nil)
    })
  case steps {
    [] -> #(True, True)
    _ ->
      list.fold(steps, #(False, False), fn(acc, s) {
        #(acc.0 || s.0, acc.1 || s.1)
      })
  }
}

/// What the user typed in a conversation, oldest first. Shared content is
/// not in it: the user did not write it.
pub fn user_texts(store: Store, conversation: String) -> List(String) {
  conversation_items(store, conversation)
  |> list.filter(fn(item) { item.kind == UserItem })
  |> list.filter_map(fn(item) {
    case event(store, item.seq) {
      Ok(primitive.Event(body: primitive.UserMessage(text:, ..), ..)) ->
        Ok(text)
      _ -> Error(Nil)
    }
  })
}

// --------------------------------------------------------------- sessions

pub type Session {
  Session(
    name: String,
    /// The backend's session id. Empty when there is none yet, or it was lost.
    backend_session: String,
    /// The run labels. They only turn on, and the next run starts with them.
    private: Bool,
    untrusted: Bool,
    /// The backend session has seen the history items logged up to
    /// `sent_upto`, except those whose anchor is `sent_anchor` or later: the
    /// last run left those out, because they came with or after its input.
    sent_upto: Int,
    sent_anchor: Int,
  )
}

pub fn session(store: Store, name: String) -> Result(Session, Nil) {
  query(
    store,
    "SELECT name, backend_session, private, untrusted, sent_upto, sent_anchor FROM sessions WHERE name = ?",
    [sqlight.text(name)],
    {
      use name <- decode.field(0, decode.string)
      use backend_session <- decode.field(1, decode.string)
      use private <- decode.field(2, decode.int)
      use untrusted <- decode.field(3, decode.int)
      use sent_upto <- decode.field(4, decode.int)
      use sent_anchor <- decode.field(5, decode.int)
      decode.success(Session(
        name:,
        backend_session:,
        private: private == 1,
        untrusted: untrusted == 1,
        sent_upto:,
        sent_anchor:,
      ))
    },
  )
  |> list.first
}

pub fn put_session(store: Store, session: Session) -> Nil {
  let flag = fn(b) {
    case b {
      True -> sqlight.int(1)
      False -> sqlight.int(0)
    }
  }
  exec(
    store,
    "INSERT INTO sessions (name, backend_session, private, untrusted, sent_upto, sent_anchor) VALUES (?, ?, ?, ?, ?, ?)
     ON CONFLICT(name) DO UPDATE SET backend_session = excluded.backend_session,
       private = excluded.private, untrusted = excluded.untrusted,
       sent_upto = excluded.sent_upto, sent_anchor = excluded.sent_anchor",
    [
      sqlight.text(session.name),
      sqlight.text(session.backend_session),
      flag(session.private),
      flag(session.untrusted),
      sqlight.int(session.sent_upto),
      sqlight.int(session.sent_anchor),
    ],
  )
}

// ------------------------------------------------------------------ cards

pub type StoredCard {
  StoredCard(
    id: String,
    plugin: String,
    kind: String,
    /// What the card showed, as JSON.
    content: String,
    hash: String,
    answer: Option(String),
  )
}

pub fn put_card(store: Store, card: StoredCard) -> Nil {
  exec(
    store,
    "INSERT OR IGNORE INTO cards (id, plugin, kind, content, hash, answer, at) VALUES (?, ?, ?, ?, ?, NULL, ?)",
    [
      sqlight.text(card.id),
      sqlight.text(card.plugin),
      sqlight.text(card.kind),
      sqlight.text(card.content),
      sqlight.text(card.hash),
      sqlight.text(now()),
    ],
  )
}

fn card_decoder() {
  use id <- decode.field(0, decode.string)
  use plugin <- decode.field(1, decode.string)
  use kind <- decode.field(2, decode.string)
  use content <- decode.field(3, decode.string)
  use hash <- decode.field(4, decode.string)
  use answer <- decode.field(5, decode.optional(decode.string))
  decode.success(StoredCard(id:, plugin:, kind:, content:, hash:, answer:))
}

pub fn card(store: Store, id: String) -> Result(StoredCard, Nil) {
  query(
    store,
    "SELECT id, plugin, kind, content, hash, answer FROM cards WHERE id = ?",
    [sqlight.text(id)],
    card_decoder(),
  )
  |> list.first
}

/// Cards that wait for an answer, oldest first.
pub fn open_cards(store: Store) -> List(StoredCard) {
  query(
    store,
    "SELECT id, plugin, kind, content, hash, answer FROM cards WHERE answer IS NULL ORDER BY at, id",
    [],
    card_decoder(),
  )
}

pub fn answer_card(store: Store, id: String, answer: String) -> Nil {
  exec(store, "UPDATE cards SET answer = ? WHERE id = ?", [
    sqlight.text(answer),
    sqlight.text(id),
  ])
}

// ---------------------------------------------------- proactive messages

/// Count one proactive message on `day`; returns the count with it.
pub fn count_proactive(store: Store, day: String) -> Int {
  exec(
    store,
    "INSERT INTO proactive (day, n) VALUES (?, 1) ON CONFLICT(day) DO UPDATE SET n = n + 1",
    [sqlight.text(day)],
  )
  let assert [n] =
    query(store, "SELECT n FROM proactive WHERE day = ?", [sqlight.text(day)], {
      use n <- decode.field(0, decode.int)
      decode.success(n)
    })
  n
}

pub fn hold(store: Store, command: String, conversation: String, text: String) {
  exec(
    store,
    "INSERT OR IGNORE INTO held (command, conversation, text) VALUES (?, ?, ?)",
    [sqlight.text(command), sqlight.text(conversation), sqlight.text(text)],
  )
}

/// All held messages, oldest first, as `#(command, conversation, text)`.
pub fn held(store: Store) -> List(#(String, String, String)) {
  query(
    store,
    "SELECT command, conversation, text FROM held ORDER BY rowid",
    [],
    {
      use command <- decode.field(0, decode.string)
      use c <- decode.field(1, decode.string)
      use text <- decode.field(2, decode.string)
      decode.success(#(command, c, text))
    },
  )
}

pub fn release_one(store: Store, command: String) -> Nil {
  exec(store, "DELETE FROM held WHERE command = ?", [sqlight.text(command)])
}

/// Take the held messages of a conversation (all of them, for ""), oldest
/// first. They are removed.
pub fn release_held(
  store: Store,
  conversation: String,
) -> List(#(String, String, String)) {
  let rows =
    query(
      store,
      "SELECT command, conversation, text FROM held WHERE ? = '' OR conversation = ? ORDER BY rowid",
      [sqlight.text(conversation), sqlight.text(conversation)],
      {
        use command <- decode.field(0, decode.string)
        use c <- decode.field(1, decode.string)
        use text <- decode.field(2, decode.string)
        decode.success(#(command, c, text))
      },
    )
  list.each(rows, fn(row) {
    exec(store, "DELETE FROM held WHERE command = ?", [sqlight.text(row.0)])
  })
  rows
}

pub fn count(store: Store, table: String) -> Int {
  let assert [n] =
    query(store, "SELECT COUNT(*) FROM " <> table, [], {
      use n <- decode.field(0, decode.int)
      decode.success(n)
    })
  n
}

pub fn int_text(n: Int) -> String {
  int.to_string(n)
}

// -------------------------------------------------------------- proposals

pub type Proposal {
  Proposal(
    id: Int,
    plugin: String,
    /// The `plugin.propose` call.
    command: String,
    conversation: String,
    /// The loaded version (`store.version`) when it was proposed; "" for a
    /// new plugin.
    base_module: String,
    /// checking, failed, concern, waiting, approved, refused, stale
    status: String,
    sha: String,
    module: String,
    manifest: String,
    /// The user's message that the change is based on, as an event id.
    message: Int,
  )
}

pub fn add_proposal(
  store: Store,
  plugin: String,
  command: String,
  conversation: String,
  base_module: String,
  message: Int,
) -> Int {
  let assert [id] =
    query(
      store,
      "INSERT INTO proposals (plugin, command, conversation, base_module, status, sha, module, manifest, message, at)
       VALUES (?, ?, ?, ?, 'checking', '', '', '', ?, ?) RETURNING id",
      [
        sqlight.text(plugin),
        sqlight.text(command),
        sqlight.text(conversation),
        sqlight.text(base_module),
        sqlight.text(int_text(message)),
        sqlight.text(now()),
      ],
      {
        use id <- decode.field(0, decode.int)
        decode.success(id)
      },
    )
  id
}

pub fn set_proposal(
  store: Store,
  id: Int,
  status: String,
  sha: String,
  module: String,
  manifest: String,
) -> Nil {
  exec(
    store,
    "UPDATE proposals SET status = ?, sha = ?, module = ?, manifest = ? WHERE id = ?",
    [
      sqlight.text(status),
      sqlight.text(sha),
      sqlight.text(module),
      sqlight.text(manifest),
      sqlight.int(id),
    ],
  )
}

pub fn set_proposal_status(store: Store, id: Int, status: String) -> Nil {
  exec(store, "UPDATE proposals SET status = ? WHERE id = ?", [
    sqlight.text(status),
    sqlight.int(id),
  ])
}

const proposal_columns =
  "id, plugin, command, conversation, base_module, status, sha, module, manifest, message"

fn proposal_decoder() {
  use id <- decode.field(0, decode.int)
  use plugin <- decode.field(1, decode.string)
  use command <- decode.field(2, decode.string)
  use conversation <- decode.field(3, decode.string)
  use base_module <- decode.field(4, decode.string)
  use status <- decode.field(5, decode.string)
  use sha <- decode.field(6, decode.string)
  use module <- decode.field(7, decode.string)
  use manifest <- decode.field(8, decode.string)
  use message <- decode.field(9, decode.string)
  decode.success(Proposal(
    id:,
    plugin:,
    command:,
    conversation:,
    base_module:,
    status:,
    sha:,
    module:,
    manifest:,
    message: int.parse(message) |> result.unwrap(0),
  ))
}

pub fn proposal(store: Store, id: Int) -> Result(Proposal, Nil) {
  query(
    store,
    "SELECT " <> proposal_columns <> " FROM proposals WHERE id = ?",
    [sqlight.int(id)],
    proposal_decoder(),
  )
  |> list.first
}

pub fn proposals_with_status(store: Store, status: String) -> List(Proposal) {
  query(
    store,
    "SELECT "
      <> proposal_columns
      <> " FROM proposals WHERE status = ? ORDER BY id",
    [sqlight.text(status)],
    proposal_decoder(),
  )
}

/// Whether a proposal for this plugin, from this conversation, went back to
/// the assistant with a concern.
pub fn had_concern(store: Store, plugin: String, conversation: String) -> Bool {
  let n =
    query(
      store,
      "SELECT COUNT(*) FROM proposals WHERE plugin = ? AND conversation = ? AND status = 'concern'",
      [sqlight.text(plugin), sqlight.text(conversation)],
      {
        use n <- decode.field(0, decode.int)
        decode.success(n)
      },
    )
  n != [0]
}

// ------------------------------------------------------- trial and rollback

/// A plugin version in its trial: of its first events, how many it saw and
/// how many failed.
pub fn trial(store: Store, plugin: String) -> Result(#(Int, Int), Nil) {
  query(
    store,
    "SELECT seen, failed FROM trials WHERE plugin = ?",
    [sqlight.text(plugin)],
    {
      use seen <- decode.field(0, decode.int)
      use failed <- decode.field(1, decode.int)
      decode.success(#(seen, failed))
    },
  )
  |> list.first
}

pub fn put_trial(store: Store, plugin: String, seen: Int, failed: Int) -> Nil {
  exec(
    store,
    "INSERT INTO trials (plugin, seen, failed) VALUES (?, ?, ?)
     ON CONFLICT(plugin) DO UPDATE SET seen = excluded.seen, failed = excluded.failed",
    [sqlight.text(plugin), sqlight.int(seen), sqlight.int(failed)],
  )
}

pub fn end_trial(store: Store, plugin: String) -> Nil {
  exec(store, "DELETE FROM trials WHERE plugin = ?", [sqlight.text(plugin)])
}

/// The version to roll back to: the latest snapshot taken when a version
/// was replaced, that no rollback used yet. Snapshots of where a version
/// starts (for replay) are not targets. Each rollback uses one, so
/// rolling back again goes one further back, never forward.
pub fn rollback_target(
  store: Store,
  name: String,
) -> Result(#(Int, Plugin), Nil) {
  query(
    store,
    "SELECT id, plugin, manifest, module, source, state, last_event, updates
     FROM snapshots WHERE plugin = ?
       AND id NOT IN (SELECT id FROM start_snapshots)
     ORDER BY id DESC LIMIT 1",
    [sqlight.text(name)],
    {
      use id <- decode.field(0, decode.int)
      use name <- decode.field(1, decode.string)
      use manifest <- decode.field(2, decode.string)
      use module <- decode.field(3, decode.string)
      use source <- decode.field(4, decode.string)
      use state <- decode.field(5, decode.string)
      use last_event <- decode.field(6, decode.int)
      use updates <- decode.field(7, decode.int)
      decode.success(#(
        id,
        Plugin(
          name:,
          manifest:,
          module:,
          source:,
          state:,
          last_event:,
          updates:,
        ),
      ))
    },
  )
  |> list.first
}

/// A snapshot that is no rollback target (any more).
pub fn not_a_target(store: Store, id: Int) -> Nil {
  exec(store, "INSERT OR IGNORE INTO start_snapshots (id) VALUES (?)", [
    sqlight.int(id),
  ])
}

/// A snapshot of where a version starts, so replay starts from it. It is
/// no rollback target.
pub fn start_snapshot(store: Store, plugin: Plugin) -> Nil {
  not_a_target(store, snapshot(store, plugin))
}

/// Other proposals for a plugin that waited for the user: their base is
/// gone once one is loaded.
pub fn stale_proposals(store: Store, plugin: String, except: Int) -> Nil {
  exec(
    store,
    "UPDATE proposals SET status = 'stale' WHERE plugin = ? AND status = 'waiting' AND id != ?",
    [sqlight.text(plugin), sqlight.int(except)],
  )
}

/// Failed proposals (or ones that went back with a concern) for a plugin,
/// based on one user message.
pub fn failed_proposals(store: Store, plugin: String, message: Int) -> Int {
  let n =
    query(
      store,
      "SELECT COUNT(*) FROM proposals WHERE plugin = ? AND message = ? AND status IN ('failed', 'concern', 'stale')",
      [sqlight.text(plugin), sqlight.text(int_text(message))],
      {
        use n <- decode.field(0, decode.int)
        decode.success(n)
      },
    )
  case n {
    [n] -> n
    _ -> 0
  }
}

/// A proposal is being built and checked. One at a time, for any plugin:
/// each is a long build and a model call.
pub fn proposal_checking(store: Store) -> Bool {
  let n =
    query(
      store,
      "SELECT COUNT(*) FROM proposals WHERE status = 'checking'",
      [],
      {
        use n <- decode.field(0, decode.int)
        decode.success(n)
      },
    )
  n != [0]
}

pub fn remove_plugin(store: Store, name: String) -> Nil {
  exec(store, "DELETE FROM plugins WHERE name = ?", [sqlight.text(name)])
}

// ------------------------------------------------------------------ memory

/// A memory subject: the owner, a person or a project. `addresses` are the
/// person's confirmed addresses; only the user sets them, on the memory page.
pub type MemSubject {
  MemSubject(
    id: String,
    /// owner, person, project
    kind: String,
    name: String,
    aliases: List(String),
    addresses: List(String),
    archived: Bool,
    last_loaded: String,
  )
}

/// A memory entry. `memory.gleam` gives the strings their meaning.
pub type MemEntry {
  MemEntry(
    id: String,
    subject: String,
    /// fact, preference, pointer
    kind: String,
    /// What a pointer points to; "" otherwise.
    pointer: String,
    text: String,
    /// said, acted, extracted
    origin: String,
    /// Event ids (said, acted) or source names (extracted).
    refs: List(String),
    since: String,
    /// A date (YYYY-MM-DD) after which it is not loaded; "" for none.
    until: String,
    links: List(String),
    /// draft, active, removed, expired, refused
    status: String,
    /// Added beside an entry it contradicts (it could not replace it).
    contradicts: Bool,
    /// The entry it replaces when it becomes active; "".
    replaces: String,
    /// user, reviewer, assistant, plugin:<name>
    by: String,
    at: String,
  )
}

fn strings(text: String) -> List(String) {
  json.parse(text, decode.list(decode.string)) |> result.unwrap([])
}

fn strings_json(items: List(String)) -> String {
  json.to_string(json.array(items, json.string))
}

fn subject_decoder() {
  use id <- decode.field(0, decode.string)
  use kind <- decode.field(1, decode.string)
  use name <- decode.field(2, decode.string)
  use aliases <- decode.field(3, decode.string)
  use addresses <- decode.field(4, decode.string)
  use archived <- decode.field(5, decode.int)
  use last_loaded <- decode.field(6, decode.string)
  decode.success(MemSubject(
    id:,
    kind:,
    name:,
    aliases: strings(aliases),
    addresses: strings(addresses),
    archived: archived != 0,
    last_loaded:,
  ))
}

const subject_columns =
  "id, kind, name, aliases, addresses, archived, last_loaded"

pub fn mem_subjects(store: Store) -> List(MemSubject) {
  query(
    store,
    "SELECT " <> subject_columns <> " FROM memory_subjects ORDER BY kind, name",
    [],
    subject_decoder(),
  )
}

pub fn mem_subject(store: Store, id: String) -> Result(MemSubject, Nil) {
  query(
    store,
    "SELECT " <> subject_columns <> " FROM memory_subjects WHERE id = ?",
    [sqlight.text(id)],
    subject_decoder(),
  )
  |> list.first
}

pub fn put_mem_subject(store: Store, s: MemSubject) -> Nil {
  exec(
    store,
    "INSERT INTO memory_subjects (id, kind, name, aliases, addresses, archived, last_loaded)
     VALUES (?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(id) DO UPDATE SET kind = excluded.kind, name = excluded.name,
       aliases = excluded.aliases, addresses = excluded.addresses,
       archived = excluded.archived, last_loaded = excluded.last_loaded",
    [
      sqlight.text(s.id),
      sqlight.text(s.kind),
      sqlight.text(s.name),
      sqlight.text(strings_json(s.aliases)),
      sqlight.text(strings_json(s.addresses)),
      sqlight.bool(s.archived),
      sqlight.text(s.last_loaded),
    ],
  )
}

pub fn remove_mem_subject(store: Store, id: String) -> Nil {
  exec(store, "DELETE FROM memory_subjects WHERE id = ?", [sqlight.text(id)])
}

/// A new subject id for a kind: `people/<n>` or `projects/<n>`.
pub fn next_mem_subject_id(store: Store, prefix: String) -> String {
  let n =
    query(
      store,
      "SELECT COUNT(*) FROM memory_subjects WHERE id LIKE ?",
      [sqlight.text(prefix <> "/%")],
      {
        use n <- decode.field(0, decode.int)
        decode.success(n)
      },
    )
  let start = case n {
    [n] -> n + 1
    _ -> 1
  }
  free_id(store, prefix, start)
}

fn free_id(store: Store, prefix: String, n: Int) -> String {
  let id = prefix <> "/" <> int.to_string(n)
  case mem_subject(store, id) {
    Ok(_) -> free_id(store, prefix, n + 1)
    Error(Nil) -> id
  }
}

fn entry_decoder() {
  use id <- decode.field(0, decode.string)
  use subject <- decode.field(1, decode.string)
  use kind <- decode.field(2, decode.string)
  use pointer <- decode.field(3, decode.string)
  use text <- decode.field(4, decode.string)
  use origin <- decode.field(5, decode.string)
  use refs <- decode.field(6, decode.string)
  use since <- decode.field(7, decode.string)
  use until <- decode.field(8, decode.string)
  use links <- decode.field(9, decode.string)
  use status <- decode.field(10, decode.string)
  use contradicts <- decode.field(11, decode.int)
  use replaces <- decode.field(12, decode.string)
  use by <- decode.field(13, decode.string)
  use at <- decode.field(14, decode.string)
  decode.success(MemEntry(
    id:,
    subject:,
    kind:,
    pointer:,
    text:,
    origin:,
    refs: strings(refs),
    since:,
    until:,
    links: strings(links),
    status:,
    contradicts: contradicts != 0,
    replaces:,
    by:,
    at:,
  ))
}

const entry_columns =
  "id, subject, kind, pointer, text, origin, refs, since, until, links, status, contradicts, replaces, by, at"

/// The entries of a subject with one of these statuses, oldest first.
pub fn mem_entries(
  store: Store,
  subject: String,
  statuses: List(String),
) -> List(MemEntry) {
  query(
    store,
    "SELECT "
      <> entry_columns
      <> " FROM memory_entries WHERE subject = ? ORDER BY at, id",
    [sqlight.text(subject)],
    entry_decoder(),
  )
  |> list.filter(fn(e) { list.contains(statuses, e.status) })
}

pub fn mem_entries_with_status(store: Store, status: String) -> List(MemEntry) {
  query(
    store,
    "SELECT "
      <> entry_columns
      <> " FROM memory_entries WHERE status = ? ORDER BY at, id",
    [sqlight.text(status)],
    entry_decoder(),
  )
}

pub fn mem_entry(store: Store, id: String) -> Result(MemEntry, Nil) {
  query(
    store,
    "SELECT " <> entry_columns <> " FROM memory_entries WHERE id = ?",
    [sqlight.text(id)],
    entry_decoder(),
  )
  |> list.first
}

pub fn put_mem_entry(store: Store, e: MemEntry) -> Nil {
  exec(store, "INSERT INTO memory_entries (" <> entry_columns <> ")
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(id) DO UPDATE SET status = excluded.status,
       contradicts = excluded.contradicts, subject = excluded.subject", [
    sqlight.text(e.id),
    sqlight.text(e.subject),
    sqlight.text(e.kind),
    sqlight.text(e.pointer),
    sqlight.text(e.text),
    sqlight.text(e.origin),
    sqlight.text(strings_json(e.refs)),
    sqlight.text(e.since),
    sqlight.text(e.until),
    sqlight.text(strings_json(e.links)),
    sqlight.text(e.status),
    sqlight.bool(e.contradicts),
    sqlight.text(e.replaces),
    sqlight.text(e.by),
    sqlight.text(e.at),
  ])
}

pub fn next_mem_entry_id(store: Store) -> String {
  let n =
    query(store, "SELECT COUNT(*) FROM memory_entries", [], {
      use n <- decode.field(0, decode.int)
      decode.success(n)
    })
  case n {
    [n] -> free_entry_id(store, n + 1)
    _ -> free_entry_id(store, 1)
  }
}

fn free_entry_id(store: Store, n: Int) -> String {
  let id = "m" <> int.to_string(n)
  case mem_entry(store, id) {
    Ok(_) -> free_entry_id(store, n + 1)
    Error(Nil) -> id
  }
}

/// What a backend session was sent from memory: entry ids and index hashes.
pub fn session_memory(store: Store, session: String) -> List(String) {
  query(
    store,
    "SELECT ref FROM session_memory WHERE session = ?",
    [sqlight.text(session)],
    {
      use r <- decode.field(0, decode.string)
      decode.success(r)
    },
  )
}

pub fn add_session_memory(
  store: Store,
  session: String,
  refs: List(String),
) -> Nil {
  list.each(refs, fn(r) {
    exec(
      store,
      "INSERT OR IGNORE INTO session_memory (session, ref) VALUES (?, ?)",
      [sqlight.text(session), sqlight.text(r)],
    )
  })
}

pub fn clear_session_memory(store: Store, session: String) -> Nil {
  exec(store, "DELETE FROM session_memory WHERE session = ?", [
    sqlight.text(session),
  ])
}

/// The seq of the latest memory change: the version of memory.
pub fn memory_version(store: Store) -> Int {
  let n =
    query(
      store,
      "SELECT COALESCE(MAX(seq), 0) FROM log WHERE kind = 'MemoryChanged'",
      [],
      {
        use n <- decode.field(0, decode.int)
        decode.success(n)
      },
    )
  case n {
    [n] -> n
    _ -> 0
  }
}

// ------------------------------------------------- topics and work sessions

/// A topic groups work sessions. It holds the machine and folder its
/// sessions usually use; only the user makes and changes one.
pub type Topic {
  Topic(id: String, name: String, node: String, folder: String, created: String)
}

/// A work session: the assistant's work on a node, in one folder, with one
/// backend session that each new task resumes. `status` is idle, running or
/// failed.
pub type WorkSession {
  WorkSession(
    id: String,
    topic: String,
    node: String,
    folder: String,
    backend_session: String,
    status: String,
    created: String,
    updated: String,
  )
}

/// One task given to a work session. `status` is running, done, failed or
/// interrupted; `result` is the backend's last text, or the error.
pub type WorkRun {
  WorkRun(
    id: String,
    session: String,
    task: String,
    by: String,
    command: String,
    status: String,
    started: String,
    ended: String,
    result: String,
  )
}

fn topic_decoder() -> decode.Decoder(Topic) {
  use id <- decode.field(0, decode.string)
  use name <- decode.field(1, decode.string)
  use node <- decode.field(2, decode.string)
  use folder <- decode.field(3, decode.string)
  use created <- decode.field(4, decode.string)
  decode.success(Topic(id:, name:, node:, folder:, created:))
}

pub fn topics(store: Store) -> List(Topic) {
  query(
    store,
    "SELECT id, name, node, folder, created FROM work_topics ORDER BY created, id",
    [],
    topic_decoder(),
  )
}

pub fn topic(store: Store, id_or_name: String) -> Result(Topic, Nil) {
  query(
    store,
    "SELECT id, name, node, folder, created FROM work_topics"
      <> " WHERE id = ? OR name = ? ORDER BY id = ? DESC",
    [
      sqlight.text(id_or_name),
      sqlight.text(id_or_name),
      sqlight.text(id_or_name),
    ],
    topic_decoder(),
  )
  |> list.first
}

pub fn put_topic(store: Store, t: Topic) -> Nil {
  exec(
    store,
    "INSERT INTO work_topics (id, name, node, folder, created) VALUES (?, ?, ?, ?, ?)
     ON CONFLICT(id) DO UPDATE SET name = excluded.name, node = excluded.node,
       folder = excluded.folder",
    [
      sqlight.text(t.id),
      sqlight.text(t.name),
      sqlight.text(t.node),
      sqlight.text(t.folder),
      sqlight.text(t.created),
    ],
  )
}

/// A new id: `<prefix><n>`, the first not taken in `table`.
fn next_id(store: Store, table: String, prefix: String) -> String {
  let count =
    query(store, "SELECT COUNT(*) FROM " <> table, [], {
      use n <- decode.field(0, decode.int)
      decode.success(n)
    })
    |> list.first
    |> result.unwrap(0)
  free_work_id(store, table, prefix, count + 1)
}

fn free_work_id(store: Store, table: String, prefix: String, n: Int) -> String {
  let id = prefix <> int.to_string(n)
  case
    query(
      store,
      "SELECT id FROM " <> table <> " WHERE id = ?",
      [sqlight.text(id)],
      {
        use i <- decode.field(0, decode.string)
        decode.success(i)
      },
    )
  {
    [] -> id
    _ -> free_work_id(store, table, prefix, n + 1)
  }
}

pub fn next_topic_id(store: Store) -> String {
  next_id(store, "work_topics", "t")
}

pub fn next_work_session_id(store: Store) -> String {
  next_id(store, "work_sessions", "s")
}

const work_session_columns =
  "id, topic, node, folder, backend_session, status, created, updated"

fn work_session_decoder() -> decode.Decoder(WorkSession) {
  use id <- decode.field(0, decode.string)
  use topic <- decode.field(1, decode.string)
  use node <- decode.field(2, decode.string)
  use folder <- decode.field(3, decode.string)
  use backend_session <- decode.field(4, decode.string)
  use status <- decode.field(5, decode.string)
  use created <- decode.field(6, decode.string)
  use updated <- decode.field(7, decode.string)
  decode.success(WorkSession(
    id:,
    topic:,
    node:,
    folder:,
    backend_session:,
    status:,
    created:,
    updated:,
  ))
}

pub fn work_sessions(store: Store) -> List(WorkSession) {
  query(
    store,
    "SELECT "
      <> work_session_columns
      <> " FROM work_sessions ORDER BY created, id",
    [],
    work_session_decoder(),
  )
}

pub fn work_session(store: Store, id: String) -> Result(WorkSession, Nil) {
  query(
    store,
    "SELECT " <> work_session_columns <> " FROM work_sessions WHERE id = ?",
    [sqlight.text(id)],
    work_session_decoder(),
  )
  |> list.first
}

pub fn put_work_session(store: Store, w: WorkSession) -> Nil {
  exec(store, "INSERT INTO work_sessions (" <> work_session_columns <> ")
     VALUES (?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(id) DO UPDATE SET backend_session = excluded.backend_session,
       status = excluded.status, updated = excluded.updated", [
    sqlight.text(w.id),
    sqlight.text(w.topic),
    sqlight.text(w.node),
    sqlight.text(w.folder),
    sqlight.text(w.backend_session),
    sqlight.text(w.status),
    sqlight.text(w.created),
    sqlight.text(w.updated),
  ])
}

const work_run_columns =
  "id, session, task, by, command, status, started, ended, result"

fn work_run_decoder() -> decode.Decoder(WorkRun) {
  use id <- decode.field(0, decode.string)
  use session <- decode.field(1, decode.string)
  use task <- decode.field(2, decode.string)
  use by <- decode.field(3, decode.string)
  use command <- decode.field(4, decode.string)
  use status <- decode.field(5, decode.string)
  use started <- decode.field(6, decode.string)
  use ended <- decode.field(7, decode.string)
  use result <- decode.field(8, decode.string)
  decode.success(WorkRun(
    id:,
    session:,
    task:,
    by:,
    command:,
    status:,
    started:,
    ended:,
    result:,
  ))
}

/// The runs of a session, oldest first.
pub fn work_runs(store: Store, session: String) -> List(WorkRun) {
  query(
    store,
    "SELECT "
      <> work_run_columns
      <> " FROM work_runs WHERE session = ?"
      <> " ORDER BY CAST(substr(id, instr(id, '/') + 1) AS INTEGER)",
    [sqlight.text(session)],
    work_run_decoder(),
  )
}

pub fn work_runs_with_status(store: Store, status: String) -> List(WorkRun) {
  query(
    store,
    "SELECT "
      <> work_run_columns
      <> " FROM work_runs WHERE status = ? ORDER BY started, id",
    [sqlight.text(status)],
    work_run_decoder(),
  )
}

pub fn work_run(store: Store, id: String) -> Result(WorkRun, Nil) {
  query(
    store,
    "SELECT " <> work_run_columns <> " FROM work_runs WHERE id = ?",
    [sqlight.text(id)],
    work_run_decoder(),
  )
  |> list.first
}

pub fn put_work_run(store: Store, r: WorkRun) -> Nil {
  exec(store, "INSERT INTO work_runs (" <> work_run_columns <> ")
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(id) DO UPDATE SET status = excluded.status,
       ended = excluded.ended, result = excluded.result", [
    sqlight.text(r.id),
    sqlight.text(r.session),
    sqlight.text(r.task),
    sqlight.text(r.by),
    sqlight.text(r.command),
    sqlight.text(r.status),
    sqlight.text(r.started),
    sqlight.text(r.ended),
    sqlight.text(r.result),
  ])
}
