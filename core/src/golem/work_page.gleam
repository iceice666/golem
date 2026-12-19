//// The work sessions page: the user starts a task, gives a session its next
//// task, stops one, and sets the topics. These are the user's own actions;
//// nothing here goes through the gate.

import gleam/option.{type Option, None, Some}
import golem/cards.{escape}

pub fn page(overview: String, error: Option(String)) -> String {
  let error_html = case error {
    Some(e) -> "<p class=error>" <> escape(e) <> "</p>"
    None -> ""
  }
  cards.shell(
    "Golem 工作階段",
    error_html
      <> "<p><a href=/>卡片</a> · <a href=/memory>記憶</a> · <a href=/views>畫面</a></p><h2>工作階段</h2>"
      <> "<pre>"
      <> escape(overview)
      <> "</pre>"
      <> "<h3>開一個新的</h3><form method=post action=/sessions/start>"
      <> "<input name=node placeholder=機器 maxlength=40> "
      <> "<input name=folder placeholder=資料夾（絕對路徑） maxlength=1000> "
      <> "<input name=topic placeholder=主題（可以不填） maxlength=60><br>"
      <> "<textarea name=task rows=3 placeholder=要做的事></textarea><br>"
      <> "<button>開始</button></form>"
      <> "<h3>在一個主題開新的</h3><form method=post action=/sessions/start>"
      <> "<input name=topic placeholder=主題 maxlength=60><br>"
      <> "<textarea name=task rows=3 placeholder=要做的事></textarea><br>"
      <> "<button>用主題的機器和資料夾開始</button></form>"
      <> "<h3>接著做</h3><form method=post action=/sessions/continue>"
      <> "<input name=session placeholder=工作階段（例如 s1） maxlength=20><br>"
      <> "<textarea name=task rows=3 placeholder=下一件事></textarea><br>"
      <> "<button>交代</button></form>"
      <> "<h3>停掉</h3><form method=post action=/sessions/stop>"
      <> "<input name=run placeholder=工作（例如 s1/2） maxlength=30> <button>停掉</button></form>"
      <> "<h3>主題</h3><form method=post action=/sessions/topic>"
      <> "<input name=name placeholder=名字 maxlength=60> "
      <> "<input name=node placeholder=機器 maxlength=40> "
      <> "<input name=folder placeholder=資料夾 maxlength=1000> <button>存</button></form>",
  )
}
