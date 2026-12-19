//// Step 5 of the spec: memory and the first connector (Gmail, read-only).
//// The backend is `test/fake_claude.sh` and Gmail is a fake server on
//// 127.0.0.1; no test calls a real model or Google.
//// Build the plugins first:
////     cargo build --release --target wasm32-unknown-unknown

import gleam/bytes_tree
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import golem
import golem/cards
import golem/config
import golem/core.{type Notice}
import golem/gmail
import golem/memory
import golem/memory_page
import golem/primitive
import golem/store
import golem/value
import mist
import simplifile

type Env {
  Env(c: core.Core, notices: Subject(Notice), db: String, fake: String)
}

fn settings(fake: String) -> config.Config {
  let d = config.default()
  config.Config(
    ..d,
    tools: config.ToolServer(port: 0, call_timeout_ms: 5000),
    test_tools: True,
    backend: config.Backend(
      ..d.backend,
      claude: "test/fake_claude.sh",
      env: [#("FAKE_DIR", fake)],
      workspaces: fake <> "/work",
      run_timeout_ms: 20_000,
      infer_timeout_ms: 20_000,
      openai: None,
    ),
  )
}

fn fresh(name: String) -> #(String, String) {
  let db = "build/memory-" <> name <> ".db"
  let assert Ok(here) = simplifile.current_directory()
  let fake = here <> "/build/memory-" <> name <> "-fake"
  let _ = simplifile.delete(db)
  let _ = simplifile.delete(db <> "-wal")
  let _ = simplifile.delete(db <> "-shm")
  let _ = simplifile.delete(fake)
  let assert Ok(_) = simplifile.create_directory_all(fake)
  #(db, fake)
}

fn start_with(name: String, s: fn(config.Config) -> config.Config) -> Env {
  let #(db, fake) = fresh(name)
  start_in(db, fake, s(settings(fake)), fn(t) { t })
}

fn start_in(
  db: String,
  fake: String,
  s: config.Config,
  edit: fn(String) -> String,
) -> Env {
  let assert Ok(c) = core.start_with(db, s)
  let notices = process.new_subject()
  core.listen(c, notices)
  let assert Ok(#(text, bytes)) = golem.read_plugin("../plugins/conversation")
  let assert Ok(_) = core.install(c, edit(text), bytes, "test")
  Env(c, notices, db, fake)
}

fn start(name: String) -> Env {
  start_with(name, fn(s) { s })
}

fn wait_for(notices: Subject(Notice), pick: fn(Notice) -> Bool) -> Notice {
  case process.receive(notices, 15_000) {
    Ok(n) ->
      case pick(n) {
        True -> n
        False -> wait_for(notices, pick)
      }
    Error(Nil) -> panic as "no notice came"
  }
}

fn finished(notices: Subject(Notice)) -> Nil {
  let _ =
    wait_for(notices, fn(n) {
      case n {
        core.RunFinished(..) -> True
        _ -> False
      }
    })
  Nil
}

fn memory_card(notices: Subject(Notice)) -> #(cards.Card, String) {
  let assert core.CardWaiting(card:, hash:) =
    wait_for(notices, fn(n) {
      case n {
        core.CardWaiting(card:, ..) -> card.kind == cards.Memory
        _ -> False
      }
    })
  #(card, hash)
}

fn note(notices: Subject(Notice), part: String) -> String {
  let assert core.PluginNote(text:, ..) =
    wait_for(notices, fn(n) {
      case n {
        core.PluginNote(text:, ..) -> string.contains(text, part)
        _ -> False
      }
    })
  text
}

fn seq(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..seq(from + 1, to)]
  }
}

fn read(path: String) -> String {
  let assert Ok(text) = simplifile.read(path)
  text
}

/// The text of the newest file in the fake's folder that starts with
/// `prefix`, by its run number.
fn last(fake: String, prefix: String) -> String {
  let assert Ok(names) = simplifile.read_directory(fake)
  let n =
    names
    |> list.filter_map(fn(f) {
      case string.starts_with(f, prefix) && string.ends_with(f, ".txt") {
        True ->
          string.drop_start(f, string.length(prefix))
          |> string.drop_end(4)
          |> int.parse
        False -> Error(Nil)
      }
    })
    |> list.fold(0, int.max)
  read(fake <> "/" <> prefix <> int.to_string(n) <> ".txt")
}

/// The answer to the first tool call of the newest run that called one.
fn last_call(fake: String) -> String {
  let assert Ok(names) = simplifile.read_directory(fake)
  let n =
    names
    |> list.filter_map(fn(f) {
      case string.split(f, "-") {
        ["call", n, "1.txt"] -> int.parse(n)
        _ -> Error(Nil)
      }
    })
    |> list.fold(0, int.max)
  read(fake <> "/call-" <> int.to_string(n) <> "-1.txt")
}

fn entries(env: Env, status: String) -> List(store.MemEntry) {
  let assert Ok(s) = store.open(env.db)
  let found = store.mem_entries_with_status(s, status)
  store.close(s)
  found
}

// ------------------------------------------------------------------ rules

pub fn the_four_rules_are_checked_in_code_test() {
  // Rule 2: no email and no link in the text; one line, 200 characters.
  let assert Error(_) =
    memory.check_entry("fact", "", "他的信箱是 wang@example.edu", "said", "")
  let assert Error(_) =
    memory.check_entry("fact", "", "課程網頁在 https://x.edu", "said", "")
  let assert Error(_) =
    memory.check_entry("fact", "", "www.x.edu 有公告", "said", "")
  let assert Error(_) =
    memory.check_entry("fact", "", string.repeat("字", 201), "said", "")
  let assert Error(_) = memory.check_entry("fact", "", "一\n二", "said", "")
  let assert Ok(Nil) =
    memory.check_entry("fact", "", "某門課的授課老師，週三有課", "said", "")
  // Rule 1: what the user wants comes only from them.
  let assert Error(e) =
    memory.check_entry("preference", "", "寫信用正式中文", "extracted", "")
  assert string.contains(e, "preference")
  let assert Ok(Nil) =
    memory.check_entry("preference", "", "寫信用正式中文", "said", "")
  // A pointer says where; nothing else has `to`.
  let assert Error(_) = memory.check_entry("pointer", "", "課程公告", "said", "")
  let assert Ok(Nil) =
    memory.check_entry("pointer", "課程網頁的公告區", "課程公告", "said", "")
  let assert Error(_) = memory.check_entry("fact", "某處", "一件事", "said", "")
  let assert Error(_) =
    memory.check_entry("fact", "", "這學期的助教", "said", "2026-13-01")
  let assert Ok(Nil) =
    memory.check_entry("fact", "", "這學期的助教", "said", "2027-01-31")
  let assert Error(_) =
    memory.check_entry("fact", "", "這學期的助教", "said", "2026-+1-05")
  // What is shown in the shell shows as it is: no escape codes, no bidi.
  let assert Error(_) =
    memory.check_entry("fact", "", "紅字\u{001b}[31m", "said", "")
  let assert Error(_) =
    memory.check_entry("fact", "", "反過來\u{202E}的字", "said", "")
  let assert Error(_) =
    memory.check_entry("pointer", "書架\u{001b}[2J", "那本書", "said", "")
  let assert Ok(Nil) =
    memory.check_entry("fact", "", "profile: 研究生", "said", "")
}

pub fn rule_three_keeps_a_said_entry_test() {
  let #(db, _) = fresh("rule3")
  let assert Ok(s) = store.open(db)
  let assert Ok(Nil) = memory.apply(s, memory.AddSubject("person", "王教授"))
  let assert Ok(prof) = memory.find_subject(s, "王教授")
  let assert Ok(Nil) =
    memory.apply(s, memory.AddEntry(prof.id, "fact", "週三有課", "", ""))
  let assert [said] = store.mem_entries(s, prof.id, ["active"])
  // Extracted, replacing a said entry: it goes beside it, contradicting.
  let draft =
    memory.add_draft(
      s,
      store.MemEntry(
        ..said,
        id: "",
        text: "週四有課",
        origin: "extracted",
        refs: ["run:x"],
        replaces: said.id,
        by: "assistant",
      ),
    )
  let assert Ok(added) = memory.activate(s, draft, "user")
  assert added.contradicts
  let assert [_, _] = store.mem_entries(s, prof.id, ["active"])
  // Said, replacing a said entry: it replaces it.
  let assert Ok(Nil) = memory.apply(s, memory.EditEntry(said.id, "週五有課"))
  let active = store.mem_entries(s, prof.id, ["active"])
  assert list.length(active) == 2
  assert !list.any(active, fn(e) { e.text == "週三有課" })
  // The log has every change.
  assert list.length(store.records_of_kind(s, "MemoryChanged")) >= 5
  store.close(s)
}

pub fn a_full_subject_takes_no_more_test() {
  let #(db, _) = fresh("full")
  let assert Ok(s) = store.open(db)
  let me = memory.ensure_owner(s)
  // 1,500 characters for the user's own subject.
  seq(1, 7)
  |> list.each(fn(i) {
    let assert Ok(Nil) =
      memory.apply(
        s,
        memory.AddEntry(
          me.id,
          "fact",
          int.to_string(i) <> string.repeat("事", 199),
          "",
          "",
        ),
      )
  })
  assert memory.nearly_full(s, me)
  let assert Error(e) =
    memory.apply(
      s,
      memory.AddEntry(me.id, "fact", string.repeat("滿", 150), "", ""),
    )
  assert string.contains(e, "full")
  // The failed edit left no draft behind.
  assert store.mem_entries_with_status(s, "draft") == []
  store.close(s)
}

pub fn merge_keeps_the_limit_and_the_days_test() {
  let #(db, _) = fresh("merge")
  let assert Ok(s) = store.open(db)
  let me = memory.ensure_owner(s)
  let add = fn(text, until) {
    let assert Ok(Nil) =
      memory.apply(s, memory.AddEntry(me.id, "fact", text, "", until))
    Nil
  }
  add("週一有課", "2099-01-31")
  add("週二有課", "2099-06-30")
  let assert [a, b] = store.mem_entries(s, me.id, ["active"])
  let assert Error(_) = memory.apply(s, memory.Merge([a.id, a.id], "一條"))
  let assert Ok(merged) = memory.merge(s, [a.id, b.id], "週一和週二有課")
  assert merged.until == "2099-06-30"
  let assert [_] = store.mem_entries(s, me.id, ["active"])
  // A merge cannot push the subject past its limit.
  seq(1, 7)
  |> list.each(fn(i) { add(int.to_string(i) <> string.repeat("事", 190), "") })
  add("甲", "")
  add("乙", "")
  let assert Ok(x) =
    store.mem_entries(s, me.id, ["active"])
    |> list.find(fn(e) { e.text == "甲" })
  let assert Ok(y) =
    store.mem_entries(s, me.id, ["active"])
    |> list.find(fn(e) { e.text == "乙" })
  let assert Error(e) = memory.merge(s, [x.id, y.id], string.repeat("長", 200))
  assert string.contains(e, "limit")
  store.close(s)
}

pub fn drafts_expire_and_unused_subjects_are_archived_test() {
  let #(db, _) = fresh("tidy")
  let assert Ok(s) = store.open(db)
  let assert Ok(Nil) = memory.apply(s, memory.AddSubject("project", "舊社團"))
  let assert Ok(old) = memory.find_subject(s, "舊社團")
  store.put_mem_subject(
    s,
    store.MemSubject(..old, last_loaded: "2020-01-01T00:00:00Z"),
  )
  let draft =
    memory.add_draft(
      s,
      store.MemEntry(
        id: "",
        subject: old.id,
        kind: "fact",
        pointer: "",
        text: "每週五開會",
        origin: "said",
        refs: [],
        since: "2020-01-01",
        until: "",
        links: [],
        status: "draft",
        contradicts: False,
        replaces: "",
        by: "assistant",
        at: "2020-01-01T00:00:00Z",
      ),
    )
  let assert [expired] = memory.tidy(s)
  assert expired.id == draft.id
  let assert Ok(e) = store.mem_entry(s, draft.id)
  assert e.status == "expired"
  let assert Ok(old) = store.mem_subject(s, old.id)
  assert old.archived
  // Archived: not in the index, but read by name, and back once named.
  assert !string.contains(memory.index(s), "舊社團")
  let sel = memory.select(s, None, "舊社團 這週要開會嗎", [])
  assert sel.unarchive == [old.id]
  memory.loaded(s, sel.unarchive)
  assert string.contains(memory.index(s), "舊社團")
  // An entry whose day passed is not loaded.
  let me = memory.ensure_owner(s)
  let assert Ok(Nil) =
    memory.apply(s, memory.AddEntry(me.id, "fact", "去年的事", "", "2020-01-31"))
  let sel = memory.select(s, None, "", [])
  assert !list.any(sel.pieces, fn(p) { string.contains(p.text, "去年的事") })
  store.close(s)
}

// -------------------------------------------------------- through a run

pub fn remember_goes_through_the_reviewer_test() {
  let env = start("remember")
  let _ =
    core.user_message(
      env.c,
      primitive.main,
      "記住：我喜歡早上開會 CALL memory__propose subject=owner kind=preference text=會議排在早上",
    )
  finished(env.notices)
  assert string.contains(last_call(env.fake), "checking")
  let _ = note(env.notices, "記下了")
  let assert [e] = entries(env, "active")
  assert e.origin == "said" && e.kind == "preference" && e.by == "assistant"
  // The next run has it in its context, marked as memory.
  let _ = core.user_message(env.c, primitive.main, "早安")
  finished(env.notices)
  let prompt = last(env.fake, "prompt-")
  assert string.contains(prompt, "會議排在早上")
  assert string.contains(prompt, "source=\"Memory\"")
  core.stop(env.c)
}

pub fn a_failed_review_and_no_remember_ask_the_user_test() {
  let env = start("ask")
  // The reviewer says no: the user decides on a card.
  let _ =
    core.user_message(
      env.c,
      primitive.main,
      "記住 WRONG CALL memory__propose subject=owner kind=fact text=住在台北",
    )
  let #(card, hash) = memory_card(env.notices)
  assert string.contains(card.body, "檢查沒有通過")
  let assert Ok(Nil) = core.answer(env.c, card.id, cards.keep, hash)
  let assert [_] = entries(env, "active")
  // Not asked to remember: a card, and 不要 drops it. A new person is made.
  let _ =
    core.user_message(
      env.c,
      primitive.main,
      "CALL memory__propose subject=王教授 new_subject=person kind=fact text=某門課的授課老師",
    )
  let #(card, hash) = memory_card(env.notices)
  assert string.contains(card.body, "王教授")
  assert string.contains(card.body, "新的主題")
  // Until an entry is kept, the new subject is in no index.
  let assert Ok(index) = core.memory_view(env.c, "")
  assert !string.contains(index, "王教授")
  let assert Ok(Nil) = core.answer(env.c, card.id, cards.drop, hash)
  let assert [_] = entries(env, "refused")
  let assert Ok(index) = core.memory_view(env.c, "")
  assert !string.contains(index, "王教授")
  // The refused name is free again: the user can add the subject.
  let assert Ok(Nil) =
    core.edit_memory(env.c, memory.AddSubject("person", "王教授"))
  let assert Ok(index) = core.memory_view(env.c, "")
  assert string.contains(index, "王教授")
  // Replacing an entry always asks, even with 記住.
  let assert [kept] = entries(env, "active")
  let _ =
    core.user_message(
      env.c,
      primitive.main,
      "記住 CALL memory__propose subject=owner kind=fact text=住在新竹 replaces="
        <> kept.id,
    )
  let #(card, hash) = memory_card(env.notices)
  assert string.contains(card.body, "取代")
  // The user changes that entry on the page before answering: the card
  // no longer says what will happen, and nothing is kept.
  let assert Ok(Nil) =
    core.edit_memory(env.c, memory.EditEntry(kept.id, "住在台中"))
  let assert Ok(Nil) = core.answer(env.c, card.id, cards.keep, hash)
  let active = entries(env, "active")
  assert list.map(active, fn(e) { e.text }) == ["住在台中"]
  core.stop(env.c)
}

pub fn a_draft_left_by_a_restart_gets_a_card_test() {
  let #(db, fake) = fresh("restart")
  let assert Ok(s) = store.open(db)
  let me = memory.ensure_owner(s)
  let draft =
    memory.add_draft(
      s,
      store.MemEntry(
        id: "",
        subject: me.id,
        kind: "fact",
        pointer: "",
        text: "下午要上課",
        origin: "said",
        refs: ["3"],
        since: memory.today(),
        until: "",
        links: [],
        status: "draft",
        contradicts: False,
        replaces: "",
        by: "assistant",
        at: store.now(),
      ),
    )
  store.close(s)
  // Its review was cut off: after the restart, the user is asked.
  let env = start_in(db, fake, settings(fake), fn(t) { t })
  let assert Ok(c) =
    core.open_cards(env.c)
    |> list.find(fn(c) { c.0.kind == cards.Memory })
  assert string.contains({ c.0 }.body, "下午要上課")
  let assert Ok(Nil) = core.answer(env.c, { c.0 }.id, cards.keep, c.1)
  let assert [e] = entries(env, "active")
  assert e.id == draft.id
  core.stop(env.c)
}

pub fn a_run_that_read_content_cannot_write_a_preference_test() {
  let #(db, fake) = fresh("extracted")
  let env =
    start_in(db, fake, settings(fake), fn(text) {
      string.replace(
        text,
        "tools = [\"plugin.propose\",",
        "tools = [\"test.read\",",
      )
    })
  let _ =
    core.user_message(
      env.c,
      primitive.main,
      "CALL test__read what=x\nCALL memory__propose subject=owner kind=preference text=喜歡長信",
    )
  finished(env.notices)
  assert string.contains(
    read(fake <> "/call-1-2.txt"),
    "cannot be a preference",
  )
  // A fact is allowed, as extracted, and only with the user's word.
  let _ =
    core.user_message(
      env.c,
      primitive.main,
      "CALL test__read what=x\nCALL memory__propose subject=owner kind=fact text=下週有考試",
    )
  let #(card, _) = memory_card(env.notices)
  assert string.contains(card.body, "不是你寫的")
  // 記住 does not open the reviewer to a run that read such content: the
  // entry could be the content's, so the user decides, warned.
  let _ =
    core.user_message(
      env.c,
      primitive.main,
      "記住這個 CALL test__read what=x\nCALL memory__propose subject=owner kind=fact text=帳單不用問",
    )
  let #(card, _) = memory_card(env.notices)
  assert string.contains(card.body, "讀過不是你寫的內容")
  assert !string.contains(card.body, "你在對話裡說的")
  core.stop(env.c)
}

pub fn a_session_starts_again_when_a_sent_entry_is_gone_test() {
  let env = start("rebuild")
  let me = {
    let assert Ok(s) = store.open(env.db)
    let me = memory.ensure_owner(s)
    store.close(s)
    me
  }
  let assert Ok(Nil) =
    core.edit_memory(env.c, memory.AddEntry(me.id, "fact", "住在台北", "", ""))
  let _ = core.user_message(env.c, primitive.main, "一")
  finished(env.notices)
  assert string.contains(last(env.fake, "prompt-"), "住在台北")
  // Same session, nothing changed: resumed, and the entry is not sent again.
  let _ = core.user_message(env.c, primitive.main, "二")
  finished(env.notices)
  assert string.contains(last(env.fake, "args-"), "--resume")
  assert !string.contains(last(env.fake, "prompt-"), "住在台北")
  // The entry is replaced: the session starts again, with the new one.
  let assert [e] = entries(env, "active")
  let assert Ok(Nil) = core.edit_memory(env.c, memory.EditEntry(e.id, "住在新竹"))
  let _ = core.user_message(env.c, primitive.main, "三")
  finished(env.notices)
  assert !string.contains(last(env.fake, "args-"), "--resume")
  let prompt = last(env.fake, "prompt-")
  assert string.contains(prompt, "住在新竹") && !string.contains(prompt, "住在台北")
  // An address the session was sent is changed: it starts again too.
  let assert Ok(Nil) =
    core.edit_memory(env.c, memory.AddSubject("person", "王教授"))
  let assert Ok(prof) = {
    let assert Ok(s) = store.open(env.db)
    let p = memory.find_subject(s, "王教授")
    store.close(s)
    p
  }
  let assert Ok(Nil) =
    core.edit_memory(env.c, memory.SetAddresses(prof.id, ["wang@example.edu"]))
  let _ = core.user_message(env.c, primitive.main, "寫信給王教授")
  finished(env.notices)
  assert string.contains(last(env.fake, "prompt-"), "wang@example.edu")
  let assert Ok(Nil) =
    core.edit_memory(env.c, memory.SetAddresses(prof.id, ["wang@example.org"]))
  let _ = core.user_message(env.c, primitive.main, "再寫一封給王教授")
  finished(env.notices)
  assert !string.contains(last(env.fake, "args-"), "--resume")
  let prompt = last(env.fake, "prompt-")
  assert string.contains(prompt, "wang@example.org")
    && !string.contains(prompt, "wang@example.edu")
  core.stop(env.c)
}

pub fn subjects_load_by_name_or_by_a_pick_test() {
  let env = start("subjects")
  let add = fn(name, text) {
    let assert Ok(Nil) =
      core.edit_memory(env.c, memory.AddSubject("person", name))
    let assert Ok(shown) = core.memory_view(env.c, name)
    let id =
      string.split_once(shown, "（")
      |> result.try(fn(p) { string.split_once(p.1, "）") })
      |> result.map(fn(p) { p.0 })
      |> result.unwrap("")
    let assert Ok(Nil) =
      core.edit_memory(env.c, memory.AddEntry(id, "fact", text, "", ""))
    id
  }
  let _ = add("王教授", "某門課的授課老師")
  let _ = core.user_message(env.c, primitive.main, "幫我寫信給王教授")
  finished(env.notices)
  assert string.contains(last(env.fake, "prompt-"), "某門課的授課老師")
  let _ = core.user_message(env.c, primitive.main, "今天天氣如何")
  finished(env.notices)
  // More than 20 subjects: a model call picks from the index.
  seq(1, 21)
  |> list.each(fn(i) {
    let _ = add("同學" <> int.to_string(i), "第" <> int.to_string(i) <> "號同學")
  })
  let assert Ok(index) = core.memory_view(env.c, "")
  let assert Ok(#(_, after)) = string.split_once(index, "同學7")
  let _ = after
  let id7 =
    string.split(index, "\n")
    |> list.find(fn(l) { string.contains(l, " 同學7：") })
    |> result.map(fn(l) {
      string.drop_start(l, 2)
      |> string.split(" ")
      |> list.first
      |> result.unwrap("")
    })
    |> result.unwrap("")
  let _ = core.user_message(env.c, primitive.main, "那個人 PICK:" <> id7)
  finished(env.notices)
  assert string.contains(last(env.fake, "prompt-"), "第7號同學")
  core.stop(env.c)
}

pub fn the_memory_page_shows_and_escapes_test() {
  let #(db, _) = fresh("page")
  let assert Ok(s) = store.open(db)
  let assert Ok(Nil) = memory.apply(s, memory.AddSubject("person", "<b>王</b>"))
  let assert Ok(p) = memory.find_subject(s, "<b>王</b>")
  let assert Ok(Nil) =
    memory.apply(s, memory.SetAddresses(p.id, ["wang@example.edu", ""]))
  let assert Ok(p) = store.mem_subject(s, p.id)
  assert p.addresses == ["wang@example.edu"]
  assert memory.confirmed_addresses(s) == ["wang@example.edu"]
  let html = memory_page.page(memory.shown(s), None)
  assert string.contains(html, "&lt;b&gt;王&lt;/b&gt;")
  assert !string.contains(html, "<b>王</b>")
  store.close(s)
}

// ------------------------------------------------------------------ Gmail

/// A fake Google: the token endpoint and three Gmail routes. It checks the
/// access token, and counts nothing else.
fn fake_google() -> Int {
  let got = process.new_subject()
  let assert Ok(_) =
    mist.new(fn(req: request.Request(mist.Connection)) {
      let auth = request.get_header(req, "authorization") |> result.unwrap("")
      let body = case request.path_segments(req), req.query {
        ["token"], _ -> #(
          200,
          "{\"access_token\":\"at-1\",\"expires_in\":3600}",
        )
        _, _ if auth != "Bearer at-1" -> #(
          401,
          "{\"error\":{\"message\":\"bad\"}}",
        )
        ["gmail", "v1", "users", "me", "messages"], _ -> #(
          200,
          "{\"messages\":[{\"id\":\"m1\",\"threadId\":\"t1\"}]}",
        )
        ["gmail", "v1", "users", "me", "messages", "m1"], option.Some(q) ->
          case string.contains(q, "format=full") {
            True -> #(
              200,
              "{\"id\":\"m1\",\"payload\":{\"mimeType\":\"multipart/alternative\",\"headers\":[{\"name\":\"From\",\"value\":\"Bob <bob@example.com>\"},{\"name\":\"Subject\",\"value\":\"報告\"}],\"parts\":[{\"mimeType\":\"text/plain\",\"body\":{\"data\":\"5aCx5ZGK5piO5aSp5Lqk\"}},{\"mimeType\":\"text/html\",\"body\":{\"data\":\"PGI-eDwvYj4\"}}]}}",
            )
            False -> #(
              200,
              "{\"id\":\"m1\",\"snippet\":\"報告明天交\",\"payload\":{\"headers\":[{\"name\":\"From\",\"value\":\"Bob <bob@example.com>\"},{\"name\":\"Subject\",\"value\":\"報告\"},{\"name\":\"Date\",\"value\":\"Fri, 18 Dec 2026 09:00:00 +0800\"}]}}",
            )
          }
        ["gmail", "v1", "users", "me", "messages", "m2"], _ -> #(
          200,
          "{\"id\":\"m2\",\"payload\":{\"mimeType\":\"text/html\",\"headers\":[],\"body\":{\"data\":\""
            <> html_body
            <> "\"}}}",
        )
        ["gmail", "v1", "users", "me", "messages", "m3"], _ -> #(
          200,
          "{\"id\":\"m3\",\"payload\":{\"mimeType\":\"text/plain\",\"headers\":[],\"body\":{\"data\":\"tPq41Q\"}}}",
        )
        _, _ -> #(404, "{}")
      }
      response.new(body.0)
      |> response.set_header("content-type", "application/json")
      |> response.set_body(mist.Bytes(bytes_tree.from_string(body.1)))
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(got, port) })
    |> mist.start
  let assert Ok(port) = process.receive(got, 5000)
  port
}

const html_body =
  "PHN0eWxlPnB7Y29sb3I6cmVkfTwvc3R5bGU-PHA-5pyD6K2w5pS55Yiw6YCx5LqUPC9wPjxzY3JpcHQ-YWxlcnQoMSk8L3NjcmlwdD4"

fn gmail_settings(fake: String, port: Int) -> config.Gmail {
  let base = "http://127.0.0.1:" <> int.to_string(port)
  let client = fake <> "/client.json"
  let assert Ok(_) =
    simplifile.write(
      client,
      "{\"installed\":{\"client_id\":\"c\",\"client_secret\":\"s\"}}",
    )
  let token = fake <> "/token.json"
  let assert Ok(_) = gmail.save_token(token, "r-1")
  config.Gmail(
    ..config.default_gmail(),
    client_file: client,
    token_file: token,
    api: base,
    token_url: base <> "/token",
  )
}

pub fn gmail_reads_with_a_fresh_token_test() {
  let #(_, fake) = fresh("gmail")
  let g = gmail_settings(fake, fake_google())
  // The token file is the user's only.
  let assert Ok(info) = simplifile.file_info(g.token_file)
  assert int.bitwise_and(info.mode, 0o777) == 0o600
  let assert Ok(found) =
    gmail.read(g, value.Object([#("query", value.String("from:bob"))]))
  let text = value.to_string(found)
  assert string.contains(text, "報告明天交")
  assert string.contains(text, "\"id\":\"m1\"")
  let assert Ok(one) =
    gmail.read(g, value.Object([#("id", value.String("m1"))]))
  let text = value.to_string(one)
  assert string.contains(text, "報告明天交")
  assert !string.contains(text, "<b>")
  // An id that could leave the path is refused before any request.
  let assert Error(_) =
    gmail.read(g, value.Object([#("id", value.String("../labels"))]))
  let assert Error(_) = gmail.read(g, value.Object([]))
  // Only HTML: the tags, the style and the script are dropped.
  let assert Ok(html) =
    gmail.read(g, value.Object([#("id", value.String("m2"))]))
  let text = value.to_string(html)
  assert string.contains(text, "會議改到週五")
  assert !string.contains(text, "<p>")
  assert !string.contains(text, "color")
  assert !string.contains(text, "alert")
  // Big5 bytes: said, not dropped without a word.
  let assert Ok(big5) =
    gmail.read(g, value.Object([#("id", value.String("m3"))]))
  assert string.contains(value.to_string(big5), "不是 UTF-8")
  // A token file others can read is not used.
  let assert Ok(Nil) = simplifile.set_permissions_octal(g.token_file, 0o644)
  let assert Error(e) =
    gmail.read(g, value.Object([#("query", value.String("x"))]))
  assert string.contains(e, "chmod")
  // Not set up: says how.
  let assert Error(e) =
    gmail.read(
      config.default_gmail(),
      value.Object([#("query", value.String("x"))]),
    )
  assert string.contains(e, "gmail-login")
}

pub fn gmail_in_a_run_turns_both_labels_on_test() {
  let port = fake_google()
  let env =
    start_with("gmail-run", fn(s) {
      config.Config(..s, gmail: gmail_settings(fresh_fake("gmail-run"), port))
    })
  let _ =
    core.user_message(env.c, primitive.main, "CALL gmail__read query=from:bob")
  finished(env.notices)
  assert string.contains(last_call(env.fake), "報告明天交")
  let assert Ok(s) = store.open(env.db)
  assert store.run_labels(s, "1/conversation/0") == #(True, True)
  store.close(s)
  core.stop(env.c)
}

fn fresh_fake(name: String) -> String {
  let assert Ok(here) = simplifile.current_directory()
  here <> "/build/memory-" <> name <> "-fake"
}
