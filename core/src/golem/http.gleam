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
//// | `GET /sessions` | topics, work sessions and nodes                      |
//// | `POST /sessions/<what>` | the user starts or stops a task, sets a topic  |
//// | `GET /node`    | a node's WebSocket (`golem/work`); its own token      |
//// | `GET /views`   | the plugins that have a view                          |
//// | `GET /view/<plugin>` | its view in a sandboxed iframe (see `view_page`) |
//// | `GET /view/<plugin>/frame` | the view itself, inside the iframe       |
//// | `POST /view/<plugin>/act` | form `action`, `value` (JSON): a `UserAction` |
////
//// The pages have no script, escape every text, and send a CSP that loads
//// nothing from anywhere. The one exception is a view's outer page: it has
//// the core's own script, allowed by a nonce, which reports what was pressed
//// in the view. A POST with an `Origin` from another site is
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
import gleam/erlang/process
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
import golem/value
import golem/view_page
import golem/work
import golem/work_page
import mist
import simplifile

/// 64 KiB is plenty for a shared link and a line of text.
const max_body = 65_536

pub fn start(
  c: core.Core,
  settings: config.Http,
  nodes: config.Nodes,
) -> Result(Int, String) {
  use tokens <- result.try(node_tokens(nodes))
  let bound = process.new_subject()
  mist.new(fn(req) {
    case req.method, request.path_segments(req) {
      http.Get, ["node"] -> node_socket(c, tokens, req)
      _, _ -> {
        let reply = case mist.read_body(req, max_body) {
          Ok(req) -> handle(c, settings.token, req)
          Error(_) -> answer(413, "the body is too large or malformed")
        }
        response.map(reply, fn(body) {
          mist.Bytes(bytes_tree.from_string(body))
        })
      }
    }
  })
  |> mist.bind("127.0.0.1")
  |> mist.port(settings.port)
  |> mist.after_start(fn(port, _, _) { process.send(bound, port) })
  |> mist.start
  |> result.map_error(string.inspect)
  |> result.try(fn(_) {
    process.receive(bound, 5000)
    |> result.replace_error("the HTTP server did not start")
  })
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
    http.Get, ["sessions"] ->
      case logged_in(req, token) {
        False -> html(401, cards.login_page(Some("請先登入")))
        True -> work_page(c, None, 200)
      }
    http.Post, ["sessions", what] ->
      case logged_in(req, token) {
        False -> html(401, cards.login_page(Some("請先登入")))
        True -> {
          let f = field(form, _)
          let some = fn(k) {
            case string.trim(f(k)) {
              "" -> None
              v -> Some(v)
            }
          }
          let done = case what {
            "start" ->
              case f("node"), f("folder"), some("topic") {
                // Only a topic: its machine and folder.
                "", "", Some(name) ->
                  case core.topic(c, name) {
                    Error(Nil) -> Error("沒有叫 " <> name <> " 的主題")
                    Ok(t) ->
                      core.start_work(
                        c,
                        core.WorkRequest(
                          node: t.node,
                          folder: t.folder,
                          task: f("task"),
                          topic: Some(t.name),
                          session: None,
                          by: "user",
                        ),
                      )
                      |> result.replace(Nil)
                  }
                node, folder, topic ->
                  core.start_work(
                    c,
                    core.WorkRequest(
                      node:,
                      folder:,
                      task: f("task"),
                      topic:,
                      session: None,
                      by: "user",
                    ),
                  )
                  |> result.replace(Nil)
              }
            "continue" ->
              core.start_work(
                c,
                core.WorkRequest(
                  node: "",
                  folder: "",
                  task: f("task"),
                  topic: None,
                  session: some("session"),
                  by: "user",
                ),
              )
              |> result.replace(Nil)
            "stop" -> core.stop_work(c, string.trim(f("run")))
            "topic" ->
              core.set_topic(c, f("name"), string.trim(f("node")), f("folder"))
              |> result.replace(Nil)
            _ -> Error("not found")
          }
          case done {
            Ok(Nil) ->
              response.new(303)
              |> response.set_header("location", "/sessions")
              |> response.set_body("")
            Error(e) -> work_page(c, Some(e), 409)
          }
        }
      }
    http.Get, ["views"] ->
      case logged_in(req, token) {
        False -> html(401, cards.login_page(Some("請先登入")))
        True -> html(200, view_page.list_page(core.views(c)))
      }
    http.Get, ["view", plugin] ->
      case logged_in(req, token) {
        False -> html(401, cards.login_page(Some("請先登入")))
        True ->
          case list.contains(core.views(c), plugin) {
            False -> answer(404, "no such view")
            True -> {
              let nonce = random_id()
              html(200, view_page.page(plugin, nonce))
              |> response.set_header(
                "content-security-policy",
                "default-src 'none'; script-src 'nonce-"
                  <> nonce
                  <> "'; style-src 'unsafe-inline'; connect-src 'self'; frame-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'",
              )
            }
          }
      }
    http.Get, ["view", plugin, "frame"] ->
      case logged_in(req, token), request.get_header(req, "sec-fetch-dest") {
        False, _ -> answer(401, "log in first")
        // A browser says what the request is for. The view is only shown
        // inside its page's iframe, where the page's CSP keeps it in.
        True, Ok(dest) if dest != "iframe" ->
          answer(403, "a view is only shown in its page")
        True, _ ->
          case list.contains(core.views(c), plugin) {
            False -> answer(404, "no such view")
            True ->
              html(200, view_page.frame(core.view(c, plugin)))
              |> response.set_header(
                "content-security-policy",
                "sandbox allow-same-origin allow-forms; default-src 'none'; style-src 'unsafe-inline'; img-src data:; form-action 'none'; frame-ancestors 'self'; base-uri 'none'",
              )
              |> response.set_header("x-dns-prefetch-control", "off")
          }
      }
    http.Post, ["view", plugin, "act"] ->
      case logged_in(req, token) {
        False -> answer(401, "log in first")
        True ->
          case
            list.contains(core.views(c), plugin),
            json.parse(field(form, "value"), value.decoder())
          {
            False, _ -> answer(404, "no such view")
            True, Error(_) -> answer(400, "value must be JSON")
            True, Ok(v) ->
              case core.view_action(c, plugin, field(form, "action"), v) {
                Error(e) -> answer(409, e)
                Ok(event) -> {
                  let ran = core.wait_ran(c, plugin, event, 5000)
                  response.new(200)
                  |> response.set_header("content-type", "application/json")
                  |> response.set_header("cache-control", "no-store")
                  |> response.set_body(
                    json.to_string(
                      json.object([
                        #("event", json.int(event)),
                        #("ran", json.bool(ran)),
                      ]),
                    ),
                  )
                }
              }
          }
      }
    _, _ -> answer(404, "not found")
  }
}

fn work_page(
  c: core.Core,
  error: Option(String),
  status: Int,
) -> Response(String) {
  html(status, work_page.page(core.work_overview(c), error))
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
  // With `no-referrer` a browser sends `Origin: null` with a form, which
  // `same_site` refuses. `same-origin` keeps the origin on Golem's own
  // forms and sends no referrer anywhere else.
  |> response.set_header("referrer-policy", "same-origin")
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

// ------------------------------------------------------------------ nodes

/// Each node's token, read once at start, kept as its SHA-256.
pub fn node_tokens(
  nodes: config.Nodes,
) -> Result(List(#(String, BitArray)), String) {
  list.try_map(nodes.nodes, fn(n) {
    case simplifile.read(n.token_file) {
      Error(_) -> Error("nodes." <> n.name <> ": cannot read " <> n.token_file)
      Ok(text) -> {
        let token = string.trim(text)
        case string.length(token) >= 32 {
          True -> Ok(#(n.name, token_hash(token)))
          False ->
            Error(
              "nodes." <> n.name <> ": the token must be 32 characters or more",
            )
        }
      }
    }
  })
}

fn token_hash(token: String) -> BitArray {
  crypto.hash(crypto.Sha256, bit_array.from_string("golem-node:" <> token))
}

/// The node a token belongs to. Every token is compared, in constant time.
pub fn node_of(
  tokens: List(#(String, BitArray)),
  given: String,
) -> Result(String, Nil) {
  let hash = token_hash(given)
  list.fold(tokens, Error(Nil), fn(found, pair) {
    case crypto.secure_compare(hash, pair.1), found {
      True, Error(Nil) if given != "" -> Ok(pair.0)
      _, _ -> found
    }
  })
}

type Socket {
  Socket(
    node: String,
    conn: String,
    out: process.Subject(work.ToNode),
    hello: Bool,
    checks: process.Subject(Nil),
    /// Checks in a row with nothing from the node.
    quiet: Int,
  )
}

/// What the socket's process receives besides frames.
type SocketIn {
  ToNode(work.ToNode)
  Check
}

/// How often the socket checks that the node still talks, and how many
/// quiet checks close it.
const check_ms = 30_000

const quiet_checks = 3

/// A node's connection. The node is the one whose token it gave; nothing it
/// says about itself changes that.
fn node_socket(
  c: core.Core,
  tokens: List(#(String, BitArray)),
  req: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let given = case request.get_header(req, "authorization") {
    Ok("Bearer " <> t) -> t
    _ -> ""
  }
  case node_of(tokens, given) {
    Error(Nil) ->
      response.new(401)
      |> response.set_body(mist.Bytes(bytes_tree.from_string("unknown node")))
    Ok(node) -> {
      let conn = random_id()
      mist.websocket(
        request: req,
        on_init: fn(_) {
          let out = process.new_subject()
          let checks = process.new_subject()
          process.send_after(checks, check_ms, Nil)
          #(
            Socket(node:, conn:, out:, hello: False, checks:, quiet: 0),
            Some(
              process.new_selector()
              |> process.select_map(out, ToNode)
              |> process.select_map(checks, fn(_) { Check }),
            ),
          )
        },
        on_close: fn(socket: Socket) {
          core.node_gone(c, socket.node, socket.conn)
        },
        handler: fn(
          socket: Socket,
          message: mist.WebsocketMessage(SocketIn),
          connection: mist.WebsocketConnection,
        ) {
          case message {
            mist.Text(text) -> {
              let socket = Socket(..socket, quiet: 0)
              case work.decode(text), socket.hello {
                Ok(work.Hello(folders:, ..)), False -> {
                  core.node_hello(
                    c,
                    socket.node,
                    socket.conn,
                    socket.out,
                    folders,
                  )
                  mist.continue(Socket(..socket, hello: True))
                }
                Ok(work.Hello(..)), True | Ok(work.Beat), _ ->
                  mist.continue(socket)
                Ok(said), True -> {
                  core.node_said(c, socket.node, socket.conn, said)
                  mist.continue(socket)
                }
                _, _ -> mist.continue(socket)
              }
            }
            mist.Custom(Check) ->
              case socket.quiet + 1 >= quiet_checks {
                True -> {
                  core.node_gone(c, socket.node, socket.conn)
                  mist.stop()
                }
                False -> {
                  process.send_after(socket.checks, check_ms, Nil)
                  mist.continue(Socket(..socket, quiet: socket.quiet + 1))
                }
              }
            mist.Custom(ToNode(work.Close)) -> {
              core.node_gone(c, socket.node, socket.conn)
              mist.stop()
            }
            mist.Custom(ToNode(out)) ->
              case mist.send_text_frame(connection, work.encode(out)) {
                Ok(Nil) -> mist.continue(socket)
                Error(_) -> mist.stop()
              }
            mist.Binary(_) -> mist.continue(socket)
            mist.Closed | mist.Shutdown -> mist.stop()
          }
        },
      )
    }
  }
}

fn random_id() -> String {
  crypto.strong_random_bytes(12) |> bit_array.base64_url_encode(False)
}
