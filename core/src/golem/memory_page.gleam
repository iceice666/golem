//// The memory page: the user reads memory here, and changes it directly
//// (their edits take effect at once). Merging and replacing by hand stand
//// in for the old design's manager, which the first version does not have.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import golem/cards.{escape, hidden}
import golem/memory
import golem/store

pub fn page(shown: List(memory.Shown), error: Option(String)) -> String {
  let error_html = case error {
    Some(e) -> "<p class=error>" <> escape(e) <> "</p>"
    None -> ""
  }
  let subjects =
    list.map(shown, subject_html)
    |> string.concat
  cards.shell(
    "Golem 記憶",
    error_html
      <> "<p><a href=/>卡片</a> · <a href=/sessions>工作階段</a> · <a href=/views>畫面</a></p><h2>記憶</h2><p class=meta>你在這裡改的立刻生效。條目一句話、200 字以內，不放 email 和網址；人的地址放在「地址」。合併：勾選同一個主題、同一種、同一個來源的條目，寫一句新的。</p>"
      <> subjects
      <> "<h3>新的主題</h3><form method=post action=/memory/subject>"
      <> "<select name=kind><option value=person>人</option><option value=project>專案</option></select> "
      <> "<input name=name placeholder=名字 maxlength=60> <button>新增</button></form>",
  )
}

fn kind_name(kind: String) -> String {
  case kind {
    "preference" -> "偏好"
    "pointer" -> "位置"
    _ -> "事實"
  }
}

fn subject_html(s: memory.Shown) -> String {
  let subject = s.subject
  let full = s.used * 10 > s.limit * 8
  "<section><h3>"
  <> escape(memory.subject_title(subject))
  <> case subject.archived {
    True -> "（已封存）"
    False -> ""
  }
  <> "</h3><p class=meta>"
  <> int.to_string(s.used)
  <> " / "
  <> int.to_string(s.limit)
  <> " 字"
  <> case full {
    True -> " · 快滿了：合併或刪掉一些"
    False -> ""
  }
  <> "</p>"
  <> case subject.archived {
    True ->
      "<form method=post action=/memory/unarchive>"
      <> hidden("subject", subject.id)
      <> "<button>拿回來</button></form>"
    False -> ""
  }
  // The remove buttons belong to their own forms (`form=`), so Enter in
  // the merge box can only merge.
  <> string.concat(
    list.map(s.entries, fn(e) {
      "<form id=\"rm-"
      <> escape(e.id)
      <> "\" method=post action=/memory/remove>"
      <> hidden("id", e.id)
      <> "</form>"
    }),
  )
  <> "<form method=post action=/memory/merge><ul>"
  <> string.concat(list.map(s.entries, entry_html))
  <> "</ul>"
  <> case s.entries {
    [_, _, ..] ->
      "<input name=text placeholder=合併後的一句 maxlength=200> <button>合併勾選的</button>"
    _ -> ""
  }
  <> "</form>"
  <> "<details><summary>新增一條</summary><form method=post action=/memory/add>"
  <> hidden("subject", subject.id)
  <> "<select name=kind><option value=fact>事實</option><option value=preference>偏好</option><option value=pointer>位置</option></select> "
  <> "<input name=text placeholder=一句話 maxlength=200> "
  <> "<input name=to placeholder=在哪裡（位置才填）> "
  <> "<input name=until placeholder=到期日 YYYY-MM-DD maxlength=10> "
  <> "<button>新增</button></form></details>"
  <> case subject.kind {
    "owner" -> ""
    _ ->
      "<details><summary>別名和地址</summary><form method=post action=/memory/aliases>"
      <> hidden("subject", subject.id)
      <> "<textarea name=lines rows=2 placeholder=一行一個別名>"
      <> escape(string.join(subject.aliases, "\n"))
      <> "</textarea><button>存別名</button></form>"
      <> "<form method=post action=/memory/addresses>"
      <> hidden("subject", subject.id)
      <> "<textarea name=lines rows=2 placeholder=一行一個你確認過的地址>"
      <> escape(string.join(subject.addresses, "\n"))
      <> "</textarea><button>存地址</button></form></details>"
  }
  <> "</section>"
}

fn entry_html(e: store.MemEntry) -> String {
  "<li><label><input type=checkbox name=ids value=\""
  <> escape(e.id)
  <> "\"> ["
  <> kind_name(e.kind)
  <> "] "
  <> escape(e.text)
  <> case e.pointer {
    "" -> ""
    to -> " → " <> escape(to)
  }
  <> "</label> <span class=meta>"
  <> escape(
    e.origin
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
    <> " · "
    <> e.id,
  )
  <> "</span> <button type=submit form=\"rm-"
  <> escape(e.id)
  <> "\">刪掉</button></li>"
}
