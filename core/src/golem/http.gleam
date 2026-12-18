//// The HTTP endpoint for sharing from the phone. Only `POST /share` for now;
//// the web interface and its PWA manifest (with `share_target`) come later.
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
import golem/config
import golem/core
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
    _, _ -> answer(404, "not found")
  }
}

fn share(
  c: core.Core,
  token: String,
  req: Request(BitArray),
) -> Response(String) {
  let form =
    bit_array.to_string(req.body)
    |> result.try(uri.parse_query)
    |> result.unwrap([])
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
