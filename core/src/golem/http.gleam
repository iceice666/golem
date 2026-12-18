//// The user's HTTP endpoints: `POST /share` for sharing from the phone, and
//// a minimal cards page. The PWA manifest (with `share_target`) comes later.
////
//// | Route          | What it does                                         |
//// |----------------|------------------------------------------------------|
//// | `GET /`        | the cards that wait, and held messages; or log in     |
//// | `POST /login`  | form `token`; sets an HttpOnly, SameSite=Strict cookie |
//// | `POST /answer` | form `card`, `choice`, `hash`; answers one card       |
//// | `POST /seen`   | the held messages were read; they are no longer held  |
//// | `POST /share`  | see below                                            |
//// | `GET /memory`  | the memory page                                      |
//// | `POST /memory/<what>` | the user's own change to memory (takes effect) |
////
//// The page has no script, escapes every text, and sends a CSP that loads
//// nothing from anywhere. A POST with an `Origin` from another site is
//// refused.
////
//// The body is `application/x-www-form-urlencoded`, with the fields of the Web
//// Share Target API plus one of Golem's own:
////
//// | Field   | What it is                                   | Source       |
//// |---------|----------------------------------------------|--------------|
//// | `note`  | the line the user typed while sharing        | ByUser       |
//// | `title` | the shared title                             | SharedByUser |
//// | `text`  | the shared text                              | SharedByUser |
//// | `url`   | the shared address                           | SharedByUser |
////
//// It becomes one `UserMessage` in the main conversation. The request needs
//// the token from the core's config, as `Authorization: Bearer <token>` or as
//// a `token` field (a share target cannot set headers). The server listens on
//// 127.0.0.1 only; put it behind a reverse proxy with HTTPS to reach it from
//// the phone.

import gleam/bit_array
import gleam/bytes_tree
import gleam/crypto
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import golem/cards
import golem/config
import golem/core
import golem/memory
import golem/memory_page
import golem/primitive
import mist

/// 64 KiB is plenty for a shared link and a line of text.
const max_body = 65_536

pub fn start(c: core.Core, settings: config.Http) -> Result(Nil, String) {
  mist.new(fn(req) {
    let reply = case mist.read_body(req, max_body) {
      Ok(req) -> handle(c, settings.token, req)
      Error(_) -> answer(413, "the body is too large or malformed")
    }
    response.map(reply, fn(body) { mist.Bytes(bytes_tree.from_string(body)) })
  })
  |> mist.bind("127.0.0.1")
  |> mist.port(settings.port)
  |> mist.start
  |> result.map(fn(_) { Nil })
  |> result.map_error(string.inspect)
}

/// Handle one request whose body has been read. Kept apart from the server so
/// tests can call it.
pub fn handle(
  c: core.Core,
  token: String,
  req: Request(BitArray),
) -> Response(String) {
  case req.method, request.path_segments(req) {
    http.Post, ["share"] -> share(c, token, req)
    _, ["share"] -> answer(405, "use POST")
    _, _ ->
      case same_site(req) {
        False -> html(403, cards.login_page(Some("請從 Golem 自己的頁面送出")))
        True -> page_route(c, token, req)
      }
  }
}

fn page_route(
  c: core.Core,
  token: String,
  req: Request(BitArray),
) -> Response(String) {
  let form = form_of(req)
  case req.method, request.path_segments(req) {
    http.Get, [] ->
      case logged_in(req, token) {
        False -> html(200, cards.login_page(None))
        True -> cards_page(c, None, 200)
      }
    http.Post, ["login"] ->
      case same_token(field(form, "token"), token) {
        False -> html(401, cards.login_page(Some("token 不對")))
        True ->
          response.new(303)
          |> response.set_header("location", "/")
          |> response.set_header(
            "set-cookie",
            cookie_name
              <> "="
              <> cookie_value(token)
              <> "; HttpOnly; SameSite=Strict; Path=/",
          )
          |> response.set_body("")
      }
    http.Post, ["answer"] ->
      case logged_in(req, token) {
        False -> html(401, cards.login_page(Some("請先登入")))
        True ->
          case
            core.answer(
              c,
              field(form, "card"),
              field(form, "choice"),
              field(form, "hash"),
            )
          {
            Ok(Nil) ->
              response.new(303)
              |> response.set_header("location", "/")
              |> response.set_body("")
            Error(e) -> cards_page(c, Some(e), 409)
          }
      }
    http.Post, ["seen"] ->
      case logged_in(req, token) {
        False -> html(401, cards.login_page(Some("請先登入")))
        True -> {
          // Only those the page showed: one that came later stays held.
          form
          |> list.filter(fn(pair) { pair.0 == "seen" })
          |> list.map(fn(pair) { pair.1 })
          |> core.seen(c, _)
          response.new(303)
          |> response.set_header("location", "/")
          |> response.set_body("")
        }
      }
    http.Post, ["rollback"] ->
      case logged_in(req, token) {
        False -> html(401, cards.login_page(Some("請先登入")))
        True ->
          // The version the page showed: a second click does not roll back
          // twice.
          case
            core.roll_back(c, field(form, "plugin"), field(form, "version"))
          {
            Ok(_) ->
              response.new(303)
              |> response.set_header("location", "/")
              |> response.set_body("")
            Error(e) -> cards_page(c, Some(e), 409)
          }
      }
    http.Get, ["memory"] ->
      case logged_in(req, token) {
        False -> html(401, cards.login_page(Some("請先登入")))
        True -> memory_page(c, None, 200)
      }
    http.Post, ["memory", what] ->
      case logged_in(req, token) {
        False -> html(401, cards.login_page(Some("請先登入")))
        True -> {
          let f = field(form, _)
          let lines = string.split(f("lines"), "\n")
          let edit = case what {
            "subject" -> Ok(memory.AddSubject(f("kind"), f("name")))
            "add" ->
              Ok(memory.AddEntry(
                f("subject"),
                f("kind"),
                f("text"),
                f("to"),
                f("until"),
              ))
            "edit" -> Ok(memory.EditEntry(f("id"), f("text")))
            "remove" -> Ok(memory.RemoveEntry(f("id")))
            "merge" ->
              Ok(memory.Merge(
                form
                  |> list.filter(fn(p) { p.0 == "ids" })
                  |> list.map(fn(p) { p.1 }),
                f("text"),
              ))
            "addresses" -> Ok(memory.SetAddresses(f("subject"), lines))
            "aliases" -> Ok(memory.SetAliases(f("subject"), lines))
            "unarchive" -> Ok(memory.Unarchive(f("subject")))
            _ -> Error(Nil)
          }
          case edit {
            Error(Nil) -> answer(404, "not found")
            Ok(edit) ->
              case core.edit_memory(c, edit) {
                Ok(Nil) ->
                  response.new(303)
                  |> response.set_header("location", "/memory")
                  |> response.set_body("")
                Error(e) -> memory_page(c, Some(e), 409)
              }
          }
        }
      }
    _, _ -> answer(404, "not found")
  }
}

fn memory_page(
  c: core.Core,
  error: Option(String),
  status: Int,
) -> Response(String) {
  html(status, memory_page.page(core.memory_shown(c), error))
}

const cookie_name = "golem_token"

fn cards_page(
  c: core.Core,
  error: Option(String),
  status: Int,
) -> Response(String) {
  // Looking at the page does not clear the held messages: a reload or a
  // prefetch would lose them. The user clears them with POST /seen.
  html(
    status,
    cards.page(
      core.open_cards(c),
      core.held(c),
      core.live(c),
      core.versions(c),
      error,
    ),
  )
}

fn html(status: Int, body: String) -> Response(String) {
  response.new(status)
  |> response.set_header("content-type", "text/html; charset=utf-8")
  |> response.set_header(
    "content-security-policy",
    "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'",
  )
  |> response.set_header("cache-control", "no-store")
  |> response.set_header("referrer-policy", "no-referrer")
  |> response.set_body(body)
}

fn form_of(req: Request(BitArray)) -> List(#(String, String)) {
  bit_array.to_string(req.body)
  |> result.try(uri.parse_query)
  |> result.unwrap([])
}

fn field(form: List(#(String, String)), name: String) -> String {
  list.key_find(form, name) |> result.unwrap("")
}

fn same_token(given: String, token: String) -> Bool {
  given != ""
  && crypto.secure_compare(
    bit_array.from_string(given),
    bit_array.from_string(token),
  )
}

/// The cookie holds a hash of the token, not the token: it stays a plain
/// value whatever the token's characters are.
fn cookie_value(token: String) -> String {
  crypto.hash(crypto.Sha256, bit_array.from_string("golem-cookie:" <> token))
  |> bit_array.base16_encode
}

fn logged_in(req: Request(BitArray), token: String) -> Bool {
  request.get_cookies(req)
  |> list.key_find(cookie_name)
  |> result.map(same_token(_, cookie_value(token)))
  |> result.unwrap(False)
}

/// A request from a page of another site carries its `Origin`. Requests
/// without one (curl, the share target's first load) pass.
fn same_site(req: Request(BitArray)) -> Bool {
  case req.method, request.get_header(req, "origin") {
    http.Get, _ -> True
    _, Error(Nil) -> True
    _, Ok(origin) ->
      case request.get_header(req, "host") {
        Ok(host) -> origin == "http://" <> host || origin == "https://" <> host
        Error(Nil) -> False
      }
  }
}

fn share(
  c: core.Core,
  token: String,
  req: Request(BitArray),
) -> Response(String) {
  let form = form_of(req)
  let given = case request.get_header(req, "authorization") {
    Ok("Bearer " <> t) -> t
    _ -> list.key_find(form, "token") |> result.unwrap("")
  }
  case
    crypto.secure_compare(
      bit_array.from_string(given),
      bit_array.from_string(token),
    )
  {
    False -> answer(401, "wrong or missing token")
    True -> {
      let field = fn(name) -> Option(String) {
        case list.key_find(form, name) |> result.map(string.trim) {
          Ok("") | Error(Nil) -> None
          Ok(v) -> Some(v)
        }
      }
      let shared =
        primitive.Shared(
          title: field("title"),
          text: field("text"),
          url: field("url"),
        )
      let note = field("note") |> option.unwrap("")
      case shared, note {
        primitive.Shared(None, None, None), "" ->
          answer(400, "nothing to share: send note, title, text or url")
        _, _ -> {
          let shared = case shared {
            primitive.Shared(None, None, None) -> None
            s -> Some(s)
          }
          let id = core.share(c, primitive.main, note, shared)
          response.new(200)
          |> response.set_header("content-type", "application/json")
          |> response.set_body(
            json.to_string(json.object([#("event", json.int(id))])),
          )
        }
      }
    }
  }
}

fn answer(status: Int, message: String) -> Response(String) {
  response.new(status)
  |> response.set_header("content-type", "application/json")
  |> response.set_body(
    json.to_string(
      json.object([
        #("error", json.string(message)),
        #("status", json.string(int.to_string(status))),
      ]),
    ),
  )
}
