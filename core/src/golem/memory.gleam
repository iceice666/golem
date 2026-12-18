//// Memory: statements about the user's world, each one sentence with where
//// it came from, under a subject (the user, a person or a project). It is
//// part of the core. The shape and the four write rules follow the
//// 「記憶」 section of the old design doc; see the README for what changed.
////
//// The rules, checked here in code:
//// 1. An entry from content the user did not write (`extracted`) cannot be
////    a preference: what the user wants comes only from them.
//// 2. Entry text has no email address and no link. Addresses are fields of
////    a person, set by the user; links are a pointer's target.
//// 3. A lower-trust entry cannot replace a higher one: an extracted entry
////    that would replace a said one is added beside it, marked as
////    contradicting it, for the user to decide.
//// 4. The gate does not read memory. A confirmed address only shows on a
////    card as 「記憶裡確認過的」; it never lets anything through.

import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import golem/store.{type MemEntry, type MemSubject, type Store}

pub const owner = "owner"

/// The longest an entry's text may be, in characters.
pub const entry_limit = 200

/// How long a draft waits for the user before it expires.
pub const draft_days = 14

/// A subject that no run loaded for this many days is archived.
pub const archive_days = 90

/// Past this many subjects, a model call picks which ones a run needs.
pub const pick_above = 20

pub fn subject_limit(kind: String) -> Int {
  case kind {
    "owner" -> 1500
    _ -> 2000
  }
}

pub fn today() -> String {
  string.slice(store.now(), 0, 10)
}

/// The day `days` from today, as YYYY-MM-DD.
pub fn day_after(days: Int) -> String {
  let #(y, m, d) = parse_day(today())
  let #(y, m, d) = add_days(y, m, d, days)
  format_day(y, m, d)
}

fn parse_day(day: String) -> #(Int, Int, Int) {
  case string.split(day, "-") {
    [y, m, d] -> #(
      int.parse(y) |> result.unwrap(1970),
      int.parse(m) |> result.unwrap(1),
      int.parse(d) |> result.unwrap(1),
    )
    _ -> #(1970, 1, 1)
  }
}

fn format_day(y: Int, m: Int, d: Int) -> String {
  int.to_string(y)
  <> "-"
  <> string.pad_start(int.to_string(m), 2, "0")
  <> "-"
  <> string.pad_start(int.to_string(d), 2, "0")
}

fn days_in(y: Int, m: Int) -> Int {
  case m {
    2 ->
      case { y % 4 == 0 && y % 100 != 0 } || y % 400 == 0 {
        True -> 29
        False -> 28
      }
    4 | 6 | 9 | 11 -> 30
    _ -> 31
  }
}

fn add_days(y: Int, m: Int, d: Int, n: Int) -> #(Int, Int, Int) {
  case n {
    0 -> #(y, m, d)
    n if n > 0 ->
      case d < days_in(y, m) {
        True -> add_days(y, m, d + 1, n - 1)
        False ->
          case m {
            12 -> add_days(y + 1, 1, 1, n - 1)
            _ -> add_days(y, m + 1, 1, n - 1)
          }
      }
    _ ->
      case d > 1 {
        True -> add_days(y, m, d - 1, n + 1)
        False ->
          case m {
            1 -> add_days(y - 1, 12, 31, n + 1)
            _ -> add_days(y, m - 1, days_in(y, m - 1), n + 1)
          }
      }
  }
}

/// Days as YYYY-MM-DD sort like strings.
pub fn earlier(a: String, b: String) -> Bool {
  string.compare(a, b) == order.Lt
}

pub fn valid_day(day: String) -> Bool {
  case string.split(day, "-") {
    [y, m, d] ->
      string.length(y) == 4
      && string.length(m) == 2
      && string.length(d) == 2
      && list.all(string.to_graphemes(y <> m <> d), fn(c) {
        string.contains("0123456789", c)
      })
      && {
        let #(y, m, d) = parse_day(day)
        m >= 1 && m <= 12 && d >= 1 && d <= days_in(y, m) && y > 1900
      }
    _ -> False
  }
}

// ------------------------------------------------------------------ rules

/// Rule 2 and the length: one line, at most 200 characters, no email
/// address, no link.
pub fn check_text(text: String) -> Result(Nil, String) {
  let lower = string.lowercase(text)
  case text {
    "" -> Error("the text is empty")
    _ ->
      case
        string.length(text) > entry_limit,
        has_control(text),
        has_link(lower),
        has_email(text)
      {
        True, _, _, _ ->
          Error(
            "an entry is one sentence of at most "
            <> int.to_string(entry_limit)
            <> " characters",
          )
        _, True, _, _ ->
          Error("an entry is one line, without control characters")
        _, _, True, _ ->
          Error(
            "an entry has no links; use a pointer whose `to` says where the thing is",
          )
        _, _, _, True ->
          Error(
            "an entry has no email addresses; the user adds a person's addresses on the memory page",
          )
        False, False, False, False -> Ok(Nil)
      }
  }
}

fn has_link(lower: String) -> Bool {
  string.contains(lower, "://")
  || string.contains(lower, "www.")
  || list.any(["http:", "https:", "mailto:"], fn(p) {
    string.contains(lower, p)
  })
}

/// Line breaks, other control characters and the bidi controls: what the
/// model writes is shown in the shell and on cards, and must show as it is.
pub fn has_control(text: String) -> Bool {
  string.to_utf_codepoints(text)
  |> list.any(fn(c) {
    let n = string.utf_codepoint_to_int(c)
    n < 32
    || { n >= 127 && n < 160 }
    || n == 0x200E
    || n == 0x200F
    || { n >= 0x202A && n <= 0x202E }
    || { n >= 0x2066 && n <= 0x2069 }
  })
}

fn has_email(text: String) -> Bool {
  string.split(text, " ")
  |> list.flat_map(fn(w) { string.split(w, "　") })
  |> list.any(fn(w) {
    case string.split_once(w, "@") {
      Ok(#(local, domain)) ->
        local != ""
        && string.contains(domain, ".")
        && !string.ends_with(domain, ".")
      Error(Nil) -> False
    }
  })
}

pub fn valid_kind(kind: String) -> Bool {
  kind == "fact" || kind == "preference" || kind == "pointer"
}

/// Rule 1, the kind, the pointer and the date.
pub fn check_entry(
  kind: String,
  pointer: String,
  text: String,
  origin: String,
  until: String,
) -> Result(Nil, String) {
  use <- bool_guard(
    valid_kind(kind),
    "kind must be fact, preference or pointer",
  )
  use <- bool_guard(
    !{ origin == "extracted" && kind == "preference" },
    "what the user wants comes only from them: an entry from content they did not write cannot be a preference",
  )
  use <- bool_guard(
    kind != "pointer" || string.trim(pointer) != "",
    "a pointer needs `to`: where the thing is",
  )
  use <- bool_guard(
    kind == "pointer" || pointer == "",
    "only a pointer has `to`",
  )
  use <- bool_guard(
    until == "" || valid_day(until),
    "until must be a date, YYYY-MM-DD",
  )
  use <- bool_guard(
    string.length(pointer) <= 300 && !has_control(pointer),
    "`to` is one line of at most 300 characters",
  )
  check_text(text)
}

fn bool_guard(ok: Bool, message: String, next: fn() -> Result(a, String)) {
  case ok {
    True -> next()
    False -> Error(message)
  }
}

/// The characters a subject uses, and whether one more entry fits.
pub fn used(store: Store, subject: String) -> Int {
  let today = today()
  store.mem_entries(store, subject, ["active"])
  |> list.filter(live(_, today))
  |> list.fold(0, fn(n, e) { n + string.length(e.text) })
}

pub fn fits(store: Store, subject: MemSubject, text: String) -> Bool {
  used(store, subject.id) + string.length(text) <= subject_limit(subject.kind)
}

/// Whether the subject is past 80% of its limit.
pub fn nearly_full(store: Store, subject: MemSubject) -> Bool {
  used(store, subject.id) * 10 > subject_limit(subject.kind) * 8
}

/// An entry is loaded while it is active and its day has not passed.
pub fn live(entry: MemEntry, today: String) -> Bool {
  entry.status == "active"
  && { entry.until == "" || !earlier(entry.until, today) }
}

// --------------------------------------------------------------- subjects

pub fn ensure_owner(store: Store) -> MemSubject {
  case store.mem_subject(store, owner) {
    Ok(s) -> s
    Error(Nil) -> {
      let s =
        store.MemSubject(
          id: owner,
          kind: "owner",
          name: "使用者",
          aliases: ["我", "me", "user"],
          addresses: [],
          archived: False,
          last_loaded: store.now(),
        )
      store.put_mem_subject(store, s)
      s
    }
  }
}

/// A subject by its id, name or an alias (case ignored).
pub fn find_subject(store: Store, name: String) -> Result(MemSubject, Nil) {
  let name = string.trim(name)
  let lower = string.lowercase(name)
  case store.mem_subject(store, name) {
    Ok(s) -> Ok(s)
    Error(Nil) ->
      list.find(store.mem_subjects(store), fn(s) {
        string.lowercase(s.name) == lower
        || list.any(s.aliases, fn(a) { string.lowercase(a) == lower })
      })
  }
}

/// A new subject. One that a run or a plugin proposes is `pending`: it is
/// in no index and no context until its first entry becomes active, so a
/// refused or expired proposal leaves nothing the model sees.
pub fn new_subject(
  store: Store,
  kind: String,
  name: String,
  pending: Bool,
) -> MemSubject {
  let prefix = case kind {
    "person" -> "people"
    _ -> "projects"
  }
  let s =
    store.MemSubject(
      id: store.next_mem_subject_id(store, prefix),
      kind:,
      name: string.trim(name),
      aliases: [],
      addresses: [],
      archived: pending,
      last_loaded: case pending {
        True -> ""
        False -> store.now()
      },
    )
  store.put_mem_subject(store, s)
  case pending {
    True -> Nil
    False -> log_subject(store, "created", s.id, [s.kind, s.name])
  }
  s
}

/// Proposed subjects whose drafts were all refused or expired are gone:
/// they hold no name and no place in `pending_limit`.
pub fn drop_pending(store: Store) -> Nil {
  store.mem_subjects(store)
  |> list.filter(pending)
  |> list.each(fn(s) {
    case store.mem_entries(store, s.id, ["draft", "active"]) {
      [] -> store.remove_mem_subject(store, s.id)
      _ -> Nil
    }
  })
}

/// A proposed subject with no active entry yet.
pub fn pending(s: MemSubject) -> Bool {
  s.archived && s.last_loaded == ""
}

/// How many proposed subjects wait: past `pending_limit`, a proposal
/// cannot make another.
pub fn pending_count(store: Store) -> Int {
  store.mem_subjects(store) |> list.filter(pending) |> list.length
}

pub const pending_limit = 20

/// Every address that the user confirmed, for the 「記憶裡確認過的」 source.
pub fn confirmed_addresses(store: Store) -> List(String) {
  store.mem_subjects(store)
  |> list.flat_map(fn(s) { s.addresses })
}

// ------------------------------------------------------------------ views

fn kind_tag(kind: String) -> String {
  case kind {
    "preference" -> "pref"
    "pointer" -> "ptr"
    _ -> "fact"
  }
}

fn origin_text(e: MemEntry) -> String {
  case e.origin, e.refs {
    "extracted", refs -> "extracted " <> string.join(refs, ", ")
    origin, [] -> origin
    origin, refs ->
      origin <> " " <> string.join(list.map(refs, fn(r) { "#" <> r }), ", ")
  }
}

/// One entry as a line of the Markdown view.
pub fn entry_line(e: MemEntry) -> String {
  "- ["
  <> kind_tag(e.kind)
  <> "] "
  <> e.text
  <> case e.pointer {
    "" -> ""
    to -> " → " <> to
  }
  <> " · "
  <> origin_text(e)
  <> " · "
  <> string.slice(e.at, 0, 10)
  <> case e.until {
    "" -> ""
    u -> " · 到 " <> u
  }
  <> case e.contradicts {
    True -> " · 和現有的條目矛盾"
    False -> ""
  }
  <> " ("
  <> e.id
  <> ")"
}

pub fn subject_title(s: MemSubject) -> String {
  s.name <> "（" <> s.id <> "）"
}

/// The Markdown view of a subject. With `drafts`, entries that wait for the
/// user are listed too, marked.
pub fn view(store: Store, s: MemSubject, drafts: Bool) -> String {
  let today = today()
  let active =
    store.mem_entries(store, s.id, ["active"])
    |> list.filter(live(_, today))
  let waiting = case drafts {
    True -> store.mem_entries(store, s.id, ["draft"])
    False -> []
  }
  [
    ["# " <> subject_title(s)],
    case s.aliases {
      [] -> []
      a -> ["別名：" <> string.join(a, "、")]
    },
    case s.addresses {
      [] -> []
      a -> ["地址：" <> string.join(a, "、")]
    },
    case s.archived {
      True -> ["（已封存）"]
      False -> []
    },
    [""],
    list.map(active, entry_line),
    list.map(waiting, fn(e) { entry_line(e) <> " [待確認]" }),
  ]
  |> list.flatten
  |> string.join("\n")
}

/// One line per subject that is not archived.
pub fn index(store: Store) -> String {
  let today = today()
  store.mem_subjects(store)
  |> list.filter(fn(s) { !s.archived })
  |> list.map(fn(s) {
    let n =
      store.mem_entries(store, s.id, ["active"])
      |> list.filter(live(_, today))
      |> list.length
    "- "
    <> s.id
    <> " "
    <> s.name
    <> case s.aliases {
      [] -> ""
      a -> "（別名：" <> string.join(a, "、") <> "）"
    }
    <> "："
    <> int.to_string(n)
    <> " 條"
  })
  |> string.join("\n")
}

// --------------------------------------------------------------- loading

/// A piece of memory for a run's context.
pub type Piece {
  Piece(ref: String, text: String)
}

/// Which subjects a run needs, when there are too many to match by name:
/// a model call picks them from the index and the run's input only.
pub type Pick {
  Pick(index: String, input: String, candidates: List(#(String, List(Piece))))
}

pub type Selection {
  Selection(
    /// What goes in the context now, in order.
    pieces: List(Piece),
    /// Every ref selected, including those the session was sent before.
    refs: List(String),
    subjects: List(String),
    /// Archived subjects that the input names: they come back.
    unarchive: List(String),
    pick: Option(Pick),
  )
}

/// The pieces of one subject: its addresses, then its live entries.
fn subject_pieces(store: Store, s: MemSubject, today: String) -> List(Piece) {
  let header = case s.addresses {
    [] -> []
    a -> {
      let text = "[" <> s.id <> " " <> s.name <> "] 地址：" <> string.join(a, "、")
      [Piece("addr:" <> s.id <> ":" <> store.hash(text), text)]
    }
  }
  let entries =
    store.mem_entries(store, s.id, ["active"])
    |> list.filter(live(_, today))
    |> list.map(fn(e) {
      Piece(
        e.id,
        "["
          <> s.id
          <> " "
          <> s.name
          <> "] "
          <> string.drop_start(entry_line(e), 2),
      )
    })
  list.append(header, entries)
}

fn names(s: MemSubject) -> List(String) {
  [s.name, ..s.aliases]
  |> list.map(string.lowercase)
  |> list.filter(fn(n) { string.length(n) >= 2 })
}

/// Always loaded: the index and everything about the user. Then the
/// subjects that `topics` names, or (for `Auto`) whose name or alias is in
/// the input. Past `pick_above` subjects, `Auto` also hands the others to a
/// model call (`pick`). Refs in `sent` were sent to the session before and
/// are left out of `pieces`.
pub fn select(
  store: Store,
  topics: Option(List(String)),
  input: String,
  sent: List(String),
) -> Selection {
  let today = today()
  let me = ensure_owner(store)
  let all = store.mem_subjects(store)
  let others = list.filter(all, fn(s) { s.id != owner && !pending(s) })
  let lower = string.lowercase(input)
  let chosen = case topics {
    Some(wanted) ->
      list.filter(others, fn(s) {
        list.contains(wanted, s.id)
        || list.any(wanted, fn(w) {
          [s.name, ..s.aliases]
          |> list.map(string.lowercase)
          |> list.contains(string.lowercase(string.trim(w)))
        })
      })
    None ->
      list.filter(others, fn(s) {
        list.any(names(s), fn(n) { string.contains(lower, n) })
      })
  }
  let index_text = index(store)
  let index_piece = case index_text {
    "" -> []
    text -> [Piece("index:" <> store.hash(text), "主題索引：\n" <> text)]
  }
  let all_pieces =
    list.flatten([
      index_piece,
      subject_pieces(store, me, today),
      list.flat_map(chosen, subject_pieces(store, _, today)),
    ])
  let active_others = list.filter(others, fn(s) { !s.archived })
  let pick = case topics, list.length(active_others) > pick_above {
    None, True ->
      Some(Pick(
        index: index_text,
        input:,
        candidates: active_others
          |> list.filter(fn(s) { !list.contains(chosen, s) })
          |> list.map(fn(s) {
            #(
              s.id,
              subject_pieces(store, s, today)
                |> list.filter(fn(p) { !list.contains(sent, p.ref) }),
            )
          }),
      ))
    _, _ -> None
  }
  Selection(
    pieces: list.filter(all_pieces, fn(p) { !list.contains(sent, p.ref) }),
    refs: list.map(all_pieces, fn(p) { p.ref }),
    subjects: [owner, ..list.map(chosen, fn(s) { s.id })],
    unarchive: chosen
      |> list.filter(fn(s) { s.archived })
      |> list.map(fn(s) { s.id }),
    pick:,
  )
}

/// Note that a run loaded these subjects, and bring archived ones back.
pub fn loaded(store: Store, subjects: List(String)) -> Nil {
  let now = store.now()
  list.each(subjects, fn(id) {
    case store.mem_subject(store, id) {
      Ok(s) ->
        store.put_mem_subject(
          store,
          store.MemSubject(..s, archived: False, last_loaded: now),
        )
      Error(Nil) -> Nil
    }
  })
}

/// Whether a session can go on: every entry it was sent is still live.
/// Otherwise the context is rebuilt, so the model does not keep a replaced
/// or expired entry.
pub fn session_still_true(store: Store, sent: List(String)) -> Bool {
  let today = today()
  list.all(sent, fn(r) {
    case string.starts_with(r, "index:"), string.split(r, ":") {
      // The index only grows a line or a count; it is sent again when it
      // changes, and an old one says nothing false about an entry.
      True, _ -> True
      // An address the user changed or removed: the session must lose it.
      _, ["addr", id, _] ->
        case store.mem_subject(store, id) {
          Ok(s) ->
            subject_pieces(store, s, today)
            |> list.any(fn(p) { p.ref == r })
          Error(Nil) -> False
        }
      _, _ ->
        case store.mem_entry(store, r) {
          Ok(e) -> live(e, today)
          Error(Nil) -> False
        }
    }
  })
}

// ------------------------------------------------------------ maintenance

/// What runs on its own, and loses nothing: drafts the user did not
/// confirm in `draft_days` expire (they never become active), and subjects
/// no run loaded for `archive_days` are archived. Returns the drafts that
/// expired.
pub fn tidy(store: Store) -> List(MemEntry) {
  let now = store.now()
  let draft_cutoff = day_after(0 - draft_days)
  let expired =
    store.mem_entries_with_status(store, "draft")
    |> list.filter(fn(e) { !earlier(draft_cutoff, string.slice(e.at, 0, 10)) })
  list.each(expired, fn(e) {
    store.put_mem_entry(store, store.MemEntry(..e, status: "expired"))
    log(store, "expired", e, "core")
  })
  drop_pending(store)
  let archive_cutoff = day_after(0 - archive_days)
  store.mem_subjects(store)
  |> list.each(fn(s) {
    case
      s.id != owner
      && !s.archived
      && earlier(string.slice(s.last_loaded, 0, 10), archive_cutoff)
      && s.last_loaded != ""
    {
      True ->
        store.put_mem_subject(store, store.MemSubject(..s, archived: True))
      False -> Nil
    }
  })
  let _ = now
  expired
}

// ---------------------------------------------------------------- writes

/// Record a memory change in the log: who, what, and the entry.
pub fn log(store: Store, action: String, e: MemEntry, by: String) -> Nil {
  let _ =
    store.append(
      store,
      "MemoryChanged",
      None,
      None,
      None,
      json.object([
        #("action", json.string(action)),
        #("by", json.string(by)),
        #("entry", json.string(e.id)),
        #("subject", json.string(e.subject)),
        #("kind", json.string(e.kind)),
        #("text", json.string(e.text)),
        #("origin", json.string(e.origin)),
        #("refs", json.array(e.refs, json.string)),
        #("replaces", json.string(e.replaces)),
      ]),
    )
  Nil
}

/// Make a draft active. Rule 3: if it replaces an entry of higher trust
/// and it is extracted, it is added beside it, marked as contradicting.
/// Fails if the subject is full.
pub fn activate(
  store: Store,
  e: MemEntry,
  by: String,
) -> Result(MemEntry, String) {
  use subject <- result.try(
    store.mem_subject(store, e.subject)
    |> result.replace_error("the subject is gone"),
  )
  let target = case e.replaces {
    "" -> Error(Nil)
    id -> store.mem_entry(store, id)
  }
  // What it replaces changed since it was proposed: the user approved
  // replacing that entry, not this state.
  use <- bool_guard(
    case e.replaces, target {
      "", _ -> True
      _, Ok(t) -> t.status == "active"
      _, Error(Nil) -> False
    },
    "the entry it replaces changed since it was proposed",
  )
  let replaces_it = case target {
    Ok(t) ->
      t.status == "active"
      && { e.origin != "extracted" || t.origin == "extracted" }
    Error(Nil) -> False
  }
  let room = case target, replaces_it {
    Ok(t), True ->
      used(store, subject.id)
      - case live(t, today()) {
        True -> string.length(t.text)
        False -> 0
      }
    _, _ -> used(store, subject.id)
  }
  use <- bool_guard(
    room + string.length(e.text) <= subject_limit(subject.kind),
    subject.name <> " is full: merge or remove entries on the memory page first",
  )
  {
    use <- store.transaction(store)
    case pending(subject) {
      True -> {
        store.put_mem_subject(
          store,
          store.MemSubject(..subject, archived: False, last_loaded: store.now()),
        )
        log_subject(store, "created", subject.id, [subject.kind, subject.name])
      }
      False -> Nil
    }
    case target, replaces_it {
      Ok(t), True -> {
        store.put_mem_entry(store, store.MemEntry(..t, status: "removed"))
        log(store, "replaced", t, by)
      }
      _, _ -> Nil
    }
    let e =
      store.MemEntry(
        ..e,
        status: "active",
        contradicts: case target, replaces_it {
          Ok(t), False -> t.status == "active"
          _, _ -> e.contradicts
        },
      )
    store.put_mem_entry(store, e)
    log(store, "activated", e, by)
    Ok(e)
  }
}

/// Activate a draft made just now; if it cannot be, it is dropped.
fn activate_now(
  store: Store,
  draft: MemEntry,
  by: String,
) -> Result(Nil, String) {
  case activate(store, draft, by) {
    Ok(_) -> Ok(Nil)
    Error(reason) -> {
      let e = store.MemEntry(..draft, status: "refused")
      store.put_mem_entry(store, e)
      log(store, "failed", e, "core")
      Error(reason)
    }
  }
}

/// A new draft. The caller has checked the entry.
pub fn add_draft(store: Store, e: MemEntry) -> MemEntry {
  let e =
    store.MemEntry(..e, id: store.next_mem_entry_id(store), status: "draft")
  store.put_mem_entry(store, e)
  log(store, "proposed", e, e.by)
  e
}

/// Remove an entry (the user, on the memory page).
pub fn remove(store: Store, id: String, by: String) -> Result(Nil, String) {
  use e <- result.try(
    store.mem_entry(store, id) |> result.replace_error("no entry " <> id),
  )
  store.put_mem_entry(store, store.MemEntry(..e, status: "removed"))
  log(store, "removed", e, by)
  Ok(Nil)
}

/// Merge entries into one (the user, on the memory page). They must be of
/// one subject, one kind and one class of origin; the new entry keeps all
/// their refs.
pub fn merge(
  store: Store,
  ids: List(String),
  text: String,
) -> Result(MemEntry, String) {
  use entries <- result.try(
    list.try_map(list.unique(ids), fn(id) {
      store.mem_entry(store, id) |> result.replace_error("no entry " <> id)
    }),
  )
  use first <- result.try(
    list.first(entries) |> result.replace_error("pick two or more entries"),
  )
  use <- bool_guard(list.length(entries) >= 2, "pick two or more entries")
  use <- bool_guard(
    list.all(entries, fn(e) {
      e.subject == first.subject
      && e.kind == first.kind
      && e.origin == first.origin
      && e.status == "active"
    }),
    "only active entries of one subject, one kind and one origin merge",
  )
  // It lasts as long as the longest of them; one without a day lasts.
  let until = case list.any(entries, fn(e) { e.until == "" }) {
    True -> ""
    False ->
      list.fold(entries, "", fn(u, e) {
        case earlier(u, e.until) {
          True -> e.until
          False -> u
        }
      })
  }
  use _ <- result.try(check_entry(
    first.kind,
    first.pointer,
    text,
    first.origin,
    until,
  ))
  use subject <- result.try(
    store.mem_subject(store, first.subject)
    |> result.replace_error("the subject is gone"),
  )
  let today = today()
  let freed =
    entries
    |> list.filter(live(_, today))
    |> list.fold(0, fn(n, e) { n + string.length(e.text) })
  use <- bool_guard(
    used(store, subject.id) - freed + string.length(text)
      <= subject_limit(subject.kind),
    subject.name <> " would be past its limit; make the merged entry shorter",
  )
  let merged =
    store.MemEntry(
      ..first,
      id: store.next_mem_entry_id(store),
      text:,
      refs: list.flat_map(entries, fn(e) { e.refs }) |> list.unique,
      status: "active",
      contradicts: list.any(entries, fn(e) { e.contradicts }),
      replaces: "",
      by: "user",
      at: store.now(),
      until:,
    )
  use <- store.transaction(store)
  list.each(entries, fn(e) {
    store.put_mem_entry(store, store.MemEntry(..e, status: "removed"))
    log(store, "merged", e, "user")
  })
  store.put_mem_entry(store, merged)
  log(store, "activated", merged, "user")
  Ok(merged)
}

// ------------------------------------------------------- the memory page

/// What the user changes on the memory page. Their edits are `said` and
/// take effect at once (the old doc's first row: the user, directly).
pub type Edit {
  AddSubject(kind: String, name: String)
  AddEntry(
    subject: String,
    kind: String,
    text: String,
    pointer: String,
    until: String,
  )
  /// Replace an entry's text with the user's own words.
  EditEntry(id: String, text: String)
  RemoveEntry(id: String)
  Merge(ids: List(String), text: String)
  /// One per line. Only the user sets addresses.
  SetAddresses(subject: String, addresses: List(String))
  SetAliases(subject: String, aliases: List(String))
  Unarchive(subject: String)
}

pub fn apply(store: Store, edit: Edit) -> Result(Nil, String) {
  let _ = ensure_owner(store)
  case edit {
    AddSubject(kind, name) -> {
      use <- bool_guard(
        kind == "person" || kind == "project",
        "a subject is a person or a project",
      )
      let name = string.trim(name)
      use <- bool_guard(
        name != "" && string.length(name) <= 60,
        "a name is 1 to 60 characters",
      )
      use _ <- result.try(check_text(name))
      drop_pending(store)
      case find_subject(store, name) {
        Error(Nil) -> {
          let _ = new_subject(store, kind, name, False)
          Ok(Nil)
        }
        // A proposed subject with this name waits on a card: the user makes
        // it real now (its drafts still wait for their cards).
        Ok(s) ->
          case pending(s) && s.kind == kind {
            True -> {
              store.put_mem_subject(
                store,
                store.MemSubject(..s, archived: False, last_loaded: store.now()),
              )
              log_subject(store, "created", s.id, [s.kind, s.name])
              Ok(Nil)
            }
            False -> Error("there is a subject named " <> name <> " already")
          }
      }
    }
    AddEntry(subject, kind, text, pointer, until) -> {
      use s <- result.try(
        store.mem_subject(store, subject) |> result.replace_error("no subject"),
      )
      let text = string.trim(text)
      use _ <- result.try(check_entry(
        kind,
        string.trim(pointer),
        text,
        "said",
        string.trim(until),
      ))
      let draft =
        add_draft(
          store,
          store.MemEntry(
            id: "",
            subject: s.id,
            kind:,
            pointer: string.trim(pointer),
            text:,
            origin: "said",
            refs: [],
            since: today(),
            until: string.trim(until),
            links: [],
            status: "draft",
            contradicts: False,
            replaces: "",
            by: "user",
            at: store.now(),
          ),
        )
      activate_now(store, draft, "user")
    }
    EditEntry(id, text) -> {
      use old <- result.try(
        store.mem_entry(store, id) |> result.replace_error("no entry " <> id),
      )
      use <- bool_guard(old.status == "active", "only an active entry changes")
      let text = string.trim(text)
      use _ <- result.try(check_entry(
        old.kind,
        old.pointer,
        text,
        "said",
        old.until,
      ))
      let draft =
        add_draft(
          store,
          store.MemEntry(
            ..old,
            origin: "said",
            refs: [],
            text:,
            replaces: id,
            contradicts: False,
            by: "user",
            at: store.now(),
          ),
        )
      activate_now(store, draft, "user")
    }
    RemoveEntry(id) -> remove(store, id, "user")
    Merge(ids, text) ->
      merge(store, ids, string.trim(text)) |> result.replace(Nil)
    SetAddresses(subject, addresses) -> {
      use s <- result.try(
        store.mem_subject(store, subject) |> result.replace_error("no subject"),
      )
      let addresses = clean_lines(addresses)
      use <- bool_guard(
        list.length(addresses) <= 10
          && list.all(addresses, fn(a) { string.length(a) <= 200 }),
        "at most 10 addresses, each at most 200 characters",
      )
      store.put_mem_subject(store, store.MemSubject(..s, addresses:))
      log_subject(store, "addresses", s.id, addresses)
      Ok(Nil)
    }
    SetAliases(subject, aliases) -> {
      use s <- result.try(
        store.mem_subject(store, subject) |> result.replace_error("no subject"),
      )
      let aliases = clean_lines(aliases)
      use <- bool_guard(
        list.length(aliases) <= 10
          && list.all(aliases, fn(a) {
          string.length(a) <= 60 && check_text(a) == Ok(Nil)
        }),
        "at most 10 aliases, each a name of at most 60 characters",
      )
      store.put_mem_subject(store, store.MemSubject(..s, aliases:))
      log_subject(store, "aliases", s.id, aliases)
      Ok(Nil)
    }
    Unarchive(subject) -> {
      use s <- result.try(
        store.mem_subject(store, subject) |> result.replace_error("no subject"),
      )
      store.put_mem_subject(
        store,
        store.MemSubject(..s, archived: False, last_loaded: store.now()),
      )
      Ok(Nil)
    }
  }
}

fn clean_lines(items: List(String)) -> List(String) {
  items
  |> list.flat_map(fn(i) { string.split(i, "\n") })
  |> list.map(string.trim)
  |> list.filter(fn(i) { i != "" })
  |> list.unique
}

fn log_subject(
  store: Store,
  field: String,
  subject: String,
  items: List(String),
) {
  let _ =
    store.append(
      store,
      "MemoryChanged",
      None,
      None,
      None,
      json.object([
        #("action", json.string(field)),
        #("by", json.string("user")),
        #("subject", json.string(subject)),
        #(field, json.array(items, json.string)),
      ]),
    )
  Nil
}

/// One subject as the memory page shows it.
pub type Shown {
  Shown(subject: MemSubject, entries: List(MemEntry), used: Int, limit: Int)
}

pub fn shown(store: Store) -> List(Shown) {
  let _ = ensure_owner(store)
  store.mem_subjects(store)
  |> list.filter(fn(s) { !pending(s) })
  |> list.map(fn(s) {
    Shown(
      subject: s,
      entries: store.mem_entries(store, s.id, ["active"]),
      used: used(store, s.id),
      limit: subject_limit(s.kind),
    )
  })
}
