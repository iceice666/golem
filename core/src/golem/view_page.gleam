//// Plugin views. A view is HTML and CSS from the plugin's `view`, with no
//// script. It is shown in an iframe with `sandbox="allow-same-origin
//// allow-forms"`: the same origin as Golem's page, but nothing in it can
//// run. `allow-forms` is there only so that a form fires its `submit` event
//// for the script below to catch; the frame's CSP (`form-action 'none'`)
//// still keeps any form from being sent.
////
//// The view cannot tell the core what was pressed, so the outer page does.
//// It has one script, the core's own (`script` below), allowed by a nonce.
//// It listens in the frame's document:
////
//// - a click on an element with `data-action` (not a submit button of a
////   form) sends that action, with `data-value` as the value: parsed as JSON
////   if it is JSON, else the text, `null` if there is none;
//// - a form sent with `data-action` on the form or on the button that sent
////   it sends that action, with the form's fields as an object (a name used
////   more than once gives a list). Password fields are never sent.
////
//// The core turns each into a `UserAction` for the plugin, waits until the
//// plugin ran it, and the page loads the view again. The script reaches the
//// view only through its own page's prototypes, so a view cannot shadow what
//// it calls, and it listens only when the frame shows this plugin's view.
////
//// What keeps a view in, without the script:
////
//// - the frame's CSP loads nothing but `data:` images and its own inline
////   style, sends no form, and sandboxes the document again;
//// - the outer page's `frame-src 'self'` keeps the frame on Golem's origin;
//// - `<a>`, `<area>`, `<meta>`, `<link>`, `<base>`, `<template>`, `<math>` and the
////   tags that embed another document are turned into text (`frame`), so a
////   view has no link, no refresh, no shadow root and no inner frame;
//// - the frame route answers only a request for an iframe
////   (`Sec-Fetch-Dest`), so the view is not opened on its own. Browsers
////   send that header only to HTTPS or localhost; over plain HTTP to
////   another name the check does nothing.

import gleam/list
import gleam/string
import golem/cards.{escape}

pub fn list_page(plugins: List(String)) -> String {
  cards.shell(
    "Golem 畫面",
    nav()
      <> "<h2>畫面</h2>"
      <> case plugins {
      [] -> "<p>沒有 plugin 有畫面。</p>"
      _ ->
        "<ul>"
        <> string.concat(
          list.map(plugins, fn(p) {
            "<li><a href=\"/view/"
            <> escape(p)
            <> "\">"
            <> escape(p)
            <> "</a></li>"
          }),
        )
        <> "</ul>"
    },
  )
}

/// The outer page of one view. `nonce` allows its one script.
pub fn page(plugin: String, nonce: String) -> String {
  let base = "/view/" <> plugin
  cards.shell(
    "Golem · " <> plugin,
    "<p><a href=/views>畫面</a> · <a href=/>卡片</a></p><h2>"
      <> escape(plugin)
      <> "</h2><p id=status class=meta role=status></p>"
      <> "<iframe id=view sandbox=\"allow-same-origin allow-forms\" style=\"width:100%;height:70vh;border:1px solid #ccc;border-radius:8px\" title=\""
      <> escape(plugin)
      <> "\" src=\""
      <> escape(base <> "/frame")
      <> "\" data-frame=\""
      <> escape(base <> "/frame")
      <> "\" data-act=\""
      <> escape(base <> "/act")
      <> "\"></iframe><script nonce=\""
      <> escape(nonce)
      <> "\">"
      <> script
      <> "</script>",
  )
}

/// The document inside the frame: the plugin's HTML, or why there is none.
pub fn frame(html: Result(String, String)) -> String {
  let body = case html {
    Ok(html) -> neuter_tags(html)
    Error(e) -> "<p class=error>畫不出來：" <> escape(e) <> "</p>"
  }
  "<!doctype html><html lang=zh-Hant><head><meta charset=utf-8><style>body{font:16px/1.5 system-ui,sans-serif;margin:.5rem}.error{color:#b00}button{font-size:1rem}</style></head><body>"
  <> body
  <> "</body></html>"
}

/// See the module's doc for which tags.
@external(erlang, "golem_ffi", "neuter_tags")
fn neuter_tags(html: String) -> String

fn nav() -> String {
  "<p><a href=/>卡片</a> · <a href=/memory>記憶</a> · <a href=/sessions>工作階段</a></p>"
}

/// The outer page's script. It only reads the frame's document and posts to
/// the core; it never puts anything from the view into its own page except
/// as text.
const script =
  "(() => {
  const frame = document.getElementById('view');
  const status = document.getElementById('status');
  const act = frame.dataset.act;
  const path = frame.dataset.frame;
  // Everything in the view is reached through this page's own prototypes:
  // a named element in the view can shadow a property of its document or
  // form (DOM clobbering), never these.
  const E = Element.prototype;
  const getter = (proto, name) => Object.getOwnPropertyDescriptor(proto, name).get;
  const listen = EventTarget.prototype.addEventListener;
  const closest = E.closest;
  const attr = E.getAttribute;
  const all = E.querySelectorAll;
  const tagOf = getter(E, 'tagName');
  const rootOf = getter(Document.prototype, 'documentElement');
  const heightOf = getter(E, 'scrollHeight');
  const tag = (t) => { try { return tagOf.call(t); } catch (e) { return null; } };
  const lower = (v) => (v || '').toLowerCase();
  let busy = true;
  const reload = () => { busy = true; frame.src = path; };
  const valueOf = (el) => {
    const v = attr.call(el, 'data-value');
    if (v === null) return null;
    try { return JSON.parse(v); } catch (e) { return v; }
  };
  // A browser may fill a password field with the saved Golem token: no
  // password field is ever sent.
  const fieldsOf = (doc, form, by) => {
    const secret = new Set();
    for (const el of all.call(rootOf.call(doc), 'input')) {
      if (lower(attr.call(el, 'type')) === 'password') secret.add(attr.call(el, 'name'));
    }
    const out = Object.create(null);
    let data;
    try { data = new FormData(form, by || undefined); } catch (e) { data = new FormData(form); }
    for (const [k, v] of data) {
      if (typeof v !== 'string' || secret.has(k)) continue;
      out[k] = Object.hasOwn(out, k) ? [].concat(out[k], v) : v;
    }
    return out;
  };
  const send = async (action, value) => {
    if (busy || !action) return;
    busy = true;
    status.textContent = '送出中…';
    try {
      const body = new URLSearchParams({ action, value: JSON.stringify(value) });
      const r = await fetch(act, { method: 'POST', body, credentials: 'same-origin' });
      const answer = await r.json().catch(() => ({}));
      if (!r.ok) {
        status.textContent = answer.error || ('錯誤 ' + r.status);
        busy = false;
        return;
      }
      status.textContent = answer.ran ? '' : '還在處理，稍後重新整理';
    } catch (e) {
      status.textContent = '不知道送出了沒有；畫面重新載入了，先看看再按';
    }
    reload();
  };
  const B = HTMLButtonElement.prototype;
  const I = HTMLInputElement.prototype;
  // A submit button that belongs to a form (maybe by `form=`): its click
  // sends the form, which the submit listener takes.
  const submits = (el) => {
    const t = tag(el);
    if (t === 'BUTTON') return getter(B, 'type').call(el) === 'submit' && getter(B, 'form').call(el) !== null;
    if (t !== 'INPUT') return false;
    const type = getter(I, 'type').call(el);
    return (type === 'submit' || type === 'image') && getter(I, 'form').call(el) !== null;
  };
  const hook = () => {
    const doc = frame.contentDocument;
    if (!doc) return;
    // Only the view this page is for: a view that moved its frame to
    // another page gets put back, and nothing there is listened to.
    if (doc.location.pathname !== path) {
      if (doc.location.href !== 'about:blank') reload();
      return;
    }
    try {
      frame.style.height = '0px';
      frame.style.height = Math.max(200, heightOf.call(rootOf.call(doc)) + 24) + 'px';
      listen.call(doc, 'click', (e) => {
        const t = e.target;
        if (tag(t) === null) return;
        if (closest.call(t, 'a, area')) e.preventDefault();
        const el = closest.call(t, '[data-action]');
        if (!el || tag(el) === 'FORM') return;
        if (submits(el)) return;
        e.preventDefault();
        send(attr.call(el, 'data-action'), valueOf(el));
      }, true);
      listen.call(doc, 'auxclick', (e) => e.preventDefault(), true);
      listen.call(doc, 'submit', (e) => {
        e.preventDefault();
        const form = e.target;
        if (tag(form) !== 'FORM') return;
        const by = e.submitter;
        const action = (by && attr.call(by, 'data-action')) || attr.call(form, 'data-action');
        send(action, fieldsOf(doc, form, by));
      }, true);
      busy = false;
    } catch (e) {
      status.textContent = '這個畫面有問題，按鈕不能用';
      frame.src = 'about:blank';
    }
  };
  listen.call(frame, 'load', hook);
})();"
