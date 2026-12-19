//// Gmail, read-only: the first connector. `gmail.read` searches the inbox
//// or reads one message, through the Gmail API with the scope
//// `gmail.readonly`, so Golem cannot send, change or delete mail even if
//// it wanted to.
////
//// The user makes a Desktop OAuth client in their own Google Cloud project
//// and runs `gleam run -- gmail-login` once. That writes the refresh token
//// to `[gmail] token_file` (mode 0600). Tokens never go into the event log,
//// memory or a prompt.

import gleam/bit_array
import gleam/bytes_tree
import gleam/crypto
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/httpc
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import golem/config.{type Gmail}
import golem/value.{type Value}
import mist
import simplifile

pub const scope = "https://www.googleapis.com/auth/gmail.readonly"

/// The most text of one message that goes back to the run.
const max_text = 20_000

// ------------------------------------------------------------------ read

/// `gmail.read`: `id` reads one message; otherwise `query` searches.
pub fn read(settings: Gmail, args: Value) -> Result(Value, String) {
  let text = fn(name) {
    case value.field(args, name) {
      Ok(value.String(s)) -> string.trim(s)
      _ -> ""
    }
  }
  let max = case value.field(args, "max") {
    Ok(value.Int(n)) -> int.clamp(n, 1, 20)
    _ -> 10
  }
  use token <- result.try(access_token(settings))
  case text("id"), text("query") {
    "", "" -> Error("give a query (Gmail search syntax) or a message id")
    "", query -> search(settings, token, query, max)
    id, _ -> message(settings, token, id)
  }
}

fn search(
  settings: Gmail,
  token: String,
  query: String,
  max: Int,
) -> Result(Value, String) {
  use body <- result.try(get(
    settings,
    token,
    "/gmail/v1/users/me/messages?q="
      <> uri.percent_encode(query)
      <> "&maxResults="
      <> int.to_string(max),
  ))
  use ids <- result.try(
    json.parse(
      body,
      decode.optional_field(
        "messages",
        [],
        decode.list(decode.field("id", decode.string, decode.success)),
        decode.success,
      ),
    )
    |> result.replace_error("Gmail answered something unexpected"),
  )
  // A message that cannot be read is left out, not the whole list.
  let found =
    list.filter_map(ids, fn(id) {
      use body <- result.try(get(
        settings,
        token,
        "/gmail/v1/users/me/messages/"
          <> id
          <> "?format=metadata&metadataHeaders=From&metadataHeaders=Subject&metadataHeaders=Date",
      ))
      use m <- result.try(
        json.parse(body, message_decoder())
        |> result.replace_error("Gmail answered something unexpected"),
      )
      Ok(
        value.Object([
          #("id", value.String(m.id)),
          #("from", value.String(header(m.payload, "From"))),
          #("subject", value.String(header(m.payload, "Subject"))),
          #("date", value.String(header(m.payload, "Date"))),
          #("snippet", value.String(m.snippet)),
        ]),
      )
    })
  Ok(
    value.Object([
      #("messages", value.Array(found)),
      #("skipped", value.Int(list.length(ids) - list.length(found))),
    ]),
  )
}

fn message(
  settings: Gmail,
  token: String,
  id: String,
) -> Result(Value, String) {
  use <- guard(
    id != ""
      && string.length(id) <= 64
      && string.to_graphemes(id) |> list.all(id_char),
    "not a message id",
  )
  use body <- result.try(get(
    settings,
    token,
    "/gmail/v1/users/me/messages/" <> id <> "?format=full",
  ))
  use m <- result.try(
    json.parse(body, message_decoder())
    |> result.replace_error("Gmail answered something unexpected"),
  )
  let full = text_of(m.payload)
  Ok(
    value.Object([
      #("id", value.String(m.id)),
      #("from", value.String(header(m.payload, "From"))),
      #("to", value.String(header(m.payload, "To"))),
      #("cc", value.String(header(m.payload, "Cc"))),
      #("subject", value.String(header(m.payload, "Subject"))),
      #("date", value.String(header(m.payload, "Date"))),
      #("text", value.String(string.slice(full, 0, max_text))),
      #("truncated", value.Bool(string.length(full) > max_text)),
    ]),
  )
}

fn id_char(c: String) -> Bool {
  case c {
    "-" | "_" -> True
    _ ->
      case string.to_utf_codepoints(c) {
        [cp] -> {
          let n = string.utf_codepoint_to_int(cp)
          { n >= 48 && n <= 57 }
          || { n >= 65 && n <= 90 }
          || { n >= 97 && n <= 122 }
        }
        _ -> False
      }
  }
}

fn guard(ok: Bool, message: String, next: fn() -> Result(a, String)) {
  case ok {
    True -> next()
    False -> Error(message)
  }
}

fn get(settings: Gmail, token: String, path: String) -> Result(String, String) {
  use req <- result.try(
    request.to(settings.api <> path)
    |> result.replace_error("gmail api address is not valid"),
  )
  let req =
    req
    |> request.set_header("authorization", "Bearer " <> token)
    |> request.set_header("accept", "application/json")
  case
    httpc.configure()
    |> httpc.timeout(settings.timeout_ms)
    |> httpc.dispatch(req)
  {
    Ok(resp) if resp.status == 200 -> Ok(resp.body)
    Ok(resp) if resp.status == 404 -> Error("no such message")
    Ok(resp) ->
      Error(
        "Gmail answered " <> int.to_string(resp.status) <> api_error(resp.body),
      )
    Error(e) -> Error("cannot reach Gmail: " <> string.inspect(e))
  }
}

/// Gmail's own error message, without anything else from the answer.
fn api_error(body: String) -> String {
  case json.parse(body, decode.at(["error", "message"], decode.string)) {
    Ok(m) -> ": " <> string.slice(m, 0, 200)
    Error(_) -> ""
  }
}

// -------------------------------------------------------------- messages

type Part {
  Part(
    mime: String,
    headers: List(#(String, String)),
    data: String,
    parts: List(Part),
  )
}

type Message {
  Message(id: String, snippet: String, payload: Part)
}

fn message_decoder() -> decode.Decoder(Message) {
  use id <- decode.field("id", decode.string)
  use snippet <- decode.optional_field("snippet", "", decode.string)
  use payload <- decode.optional_field(
    "payload",
    Part("", [], "", []),
    part_decoder(),
  )
  decode.success(Message(id:, snippet:, payload:))
}

fn part_decoder() -> decode.Decoder(Part) {
  use <- decode.recursive
  use mime <- decode.optional_field("mimeType", "", decode.string)
  use headers <- decode.optional_field(
    "headers",
    [],
    decode.list({
      use name <- decode.field("name", decode.string)
      use value <- decode.field("value", decode.string)
      decode.success(#(name, value))
    }),
  )
  use data <- decode.optional_field(
    "body",
    "",
    decode.optional_field("data", "", decode.string, decode.success),
  )
  use parts <- decode.optional_field("parts", [], decode.list(part_decoder()))
  decode.success(Part(mime:, headers:, data:, parts:))
}

fn header(part: Part, name: String) -> String {
  let lower = string.lowercase(name)
  list.find(part.headers, fn(h) { string.lowercase(h.0) == lower })
  |> result.map(fn(h) { h.1 })
  |> result.unwrap("")
}

/// The text of a message: its text/plain parts, or else its HTML without
/// the tags.
fn text_of(part: Part) -> String {
  let ok = fn(parts) { list.filter_map(parts, fn(p) { p }) }
  let plain = collect(part, "text/plain")
  let html = collect(part, "text/html")
  case ok(plain), ok(html) {
    [_, ..] as texts, _ -> string.join(texts, "\n")
    [], [_, ..] as texts -> list.map(texts, strip_html) |> string.join("\n")
    // Gmail gives a part's bytes in its own charset (Big5, ISO-8859-1...).
    [], [] ->
      case plain, html {
        [], [] -> ""
        _, _ -> "（這封信的內文不是 UTF-8，Golem 讀不出來）"
      }
  }
}

/// The parts of one type: their text, or Error for bytes that are not UTF-8.
fn collect(part: Part, mime: String) -> List(Result(String, Nil)) {
  let own = case part.mime == mime, part.data {
    True, "" -> []
    True, data -> [decode_body(data)]
    _, _ -> []
  }
  list.append(own, list.flat_map(part.parts, collect(_, mime)))
}

fn decode_body(data: String) -> Result(String, Nil) {
  case data {
    "" -> Error(Nil)
    _ -> {
      let padded = case string.length(data) % 4 {
        2 -> data <> "=="
        3 -> data <> "="
        _ -> data
      }
      bit_array.base64_url_decode(padded) |> result.try(bit_array.to_string)
    }
  }
}

/// Drop `<tag ...>...</tag>` blocks (style and script hold no text).
fn drop_block(html: String, tag: String) -> String {
  let open = "<" <> tag
  let close = "</" <> tag <> ">"
  let lower = string.lowercase(html)
  // Offsets in `lower` are offsets in `html` only if lowercasing kept the
  // length; otherwise the block stays and only its tags go.
  case string.length(lower) == string.length(html) {
    False -> html
    True -> drop_found(html, lower, open, close, tag)
  }
}

fn drop_found(
  html: String,
  lower: String,
  open: String,
  close: String,
  tag: String,
) -> String {
  case string.split_once(lower, open) {
    Error(Nil) -> html
    Ok(#(before, _)) -> {
      let start = string.length(before)
      let rest = string.drop_start(lower, start)
      case string.split_once(rest, close) {
        Ok(#(inside, _)) ->
          string.slice(html, 0, start)
          <> drop_block(
            string.drop_start(
              html,
              start + string.length(inside) + string.length(close),
            ),
            tag,
          )
        Error(Nil) -> string.slice(html, 0, start)
      }
    }
  }
}

fn strip_html(html: String) -> String {
  let #(out, _) =
    html
    |> drop_block("style")
    |> drop_block("script")
    |> string.to_graphemes
    |> list.fold(#([], False), fn(acc, g) {
      let #(out, in_tag) = acc
      case g, in_tag {
        "<", _ -> #(out, True)
        ">", True -> #([" ", ..out], False)
        _, True -> #(out, True)
        _, False -> #([g, ..out], False)
      }
    })
  list.reverse(out)
  |> string.concat
  |> string.replace("&nbsp;", " ")
  |> string.replace("&lt;", "<")
  |> string.replace("&gt;", ">")
  |> string.replace("&quot;", "\"")
  |> string.replace("&#39;", "'")
  |> string.replace("&amp;", "&")
}

// ----------------------------------------------------------------- tokens

type Client {
  Client(id: String, secret: String)
}

fn client(settings: Gmail) -> Result(Client, String) {
  use <- guard(
    settings.client_file != "",
    "Gmail is not set up: set [gmail] client_file and run `gleam run -- gmail-login`",
  )
  use text <- result.try(
    simplifile.read(settings.client_file)
    |> result.replace_error("cannot read " <> settings.client_file),
  )
  let fields = {
    use id <- decode.field("client_id", decode.string)
    use secret <- decode.optional_field("client_secret", "", decode.string)
    decode.success(Client(id:, secret:))
  }
  // Google's file has the client under "installed" (Desktop) or "web".
  json.parse(
    text,
    decode.one_of(decode.at(["installed"], fields), [
      decode.at(["web"], fields),
      fields,
    ]),
  )
  |> result.replace_error(
    settings.client_file <> " is not a Google OAuth client file",
  )
}

/// A fresh access token from the saved refresh token. One token request per
/// call: simple, and gmail.read is not called often.
pub fn access_token(settings: Gmail) -> Result(String, String) {
  use c <- result.try(client(settings))
  use _ <- result.try(private(settings.token_file))
  use text <- result.try(
    simplifile.read(settings.token_file)
    |> result.replace_error(
      "Gmail is not logged in: run `gleam run -- gmail-login`",
    ),
  )
  use refresh <- result.try(
    json.parse(
      text,
      decode.field("refresh_token", decode.string, decode.success),
    )
    |> result.replace_error(settings.token_file <> " has no refresh_token"),
  )
  use body <- result.try(
    token_request(settings, [
      #("client_id", c.id),
      #("client_secret", c.secret),
      #("refresh_token", refresh),
      #("grant_type", "refresh_token"),
    ]),
  )
  json.parse(body, decode.field("access_token", decode.string, decode.success))
  |> result.replace_error("Google did not give an access token")
}

fn token_request(
  settings: Gmail,
  form: List(#(String, String)),
) -> Result(String, String) {
  use req <- result.try(
    request.to(settings.token_url)
    |> result.replace_error("gmail token_url is not valid"),
  )
  let req =
    req
    |> request.set_method(http.Post)
    |> request.set_header("content-type", "application/x-www-form-urlencoded")
    |> request.set_body(uri.query_to_string(form))
  case
    httpc.configure()
    |> httpc.timeout(settings.timeout_ms)
    |> httpc.dispatch(req)
  {
    Ok(resp) if resp.status == 200 -> Ok(resp.body)
    Ok(resp) ->
      Error(
        "Google answered "
        <> int.to_string(resp.status)
        <> case
          json.parse(
            resp.body,
            decode.field("error", decode.string, decode.success),
          )
        {
          Ok(e) -> ": " <> e
          Error(_) -> ""
        }
        <> case resp.status {
          400 | 401 -> " (log in again: `gleam run -- gmail-login`)"
          _ -> ""
        },
      )
    Error(e) -> Error("cannot reach Google: " <> string.inspect(e))
  }
}

// ------------------------------------------------------------------ login

/// The one-time login: the user opens a Google page in a browser and agrees
/// to read-only access; Google sends the browser back to a port on
/// 127.0.0.1 that only this command listens on. PKCE, so a code caught on
/// the way is of no use. `show` prints the address to open.
pub fn login(settings: Gmail, show: fn(String) -> Nil) -> Result(Nil, String) {
  use c <- result.try(client(settings))
  let verifier = random(32)
  let challenge =
    crypto.hash(crypto.Sha256, bit_array.from_string(verifier))
    |> bit_array.base64_url_encode(False)
  let state = random(16)
  let got = process.new_subject()
  let port_got = process.new_subject()
  use _ <- result.try(
    mist.new(fn(req) {
      let query = request.get_query(req) |> result.unwrap([])
      process.send(got, query)
      response.new(200)
      |> response.set_header("content-type", "text/plain; charset=utf-8")
      |> response.set_body(
        mist.Bytes(bytes_tree.from_string("Golem：收到了，可以關掉這個分頁。")),
      )
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(port_got, port) })
    |> mist.start
    |> result.map_error(fn(e) { "cannot listen: " <> string.inspect(e) }),
  )
  use port <- result.try(
    process.receive(port_got, 5000) |> result.replace_error("no port"),
  )
  let redirect = "http://127.0.0.1:" <> int.to_string(port)
  show(
    settings.auth_url
    <> "?"
    <> uri.query_to_string([
      #("client_id", c.id),
      #("redirect_uri", redirect),
      #("response_type", "code"),
      #("scope", scope),
      #("code_challenge", challenge),
      #("code_challenge_method", "S256"),
      #("state", state),
      #("access_type", "offline"),
      #("prompt", "consent"),
    ]),
  )
  use code <- result.try(wait_code(got, state, 300_000))
  use body <- result.try(
    token_request(settings, [
      #("client_id", c.id),
      #("client_secret", c.secret),
      #("code", code),
      #("code_verifier", verifier),
      #("grant_type", "authorization_code"),
      #("redirect_uri", redirect),
    ]),
  )
  use refresh <- result.try(
    json.parse(
      body,
      decode.field("refresh_token", decode.string, decode.success),
    )
    |> result.replace_error("Google gave no refresh token"),
  )
  save_token(settings.token_file, refresh)
}

fn wait_code(
  got: process.Subject(List(#(String, String))),
  state: String,
  timeout: Int,
) -> Result(String, String) {
  case process.receive(got, timeout) {
    Error(Nil) -> Error("no answer from the browser in 5 minutes")
    Ok(query) ->
      case
        list.key_find(query, "state"),
        list.key_find(query, "code"),
        list.key_find(query, "error")
      {
        Ok(s), _, Ok(e) if s == state -> Error("Google said: " <> e)
        Ok(s), Ok(code), _ if s == state -> Ok(code)
        // Something else asked this port (a browser's favicon): wait on.
        _, _, _ -> wait_code(got, state, timeout)
      }
  }
}

/// Write the token so only this user can read it.
pub fn save_token(path: String, refresh: String) -> Result(Nil, String) {
  write_private(
    path,
    json.to_string(json.object([#("refresh_token", json.string(refresh))])),
  )
}

/// Write a secret file so only this user can read it, at no moment readable
/// by others: it is written in a new folder that is 0700 before the file is
/// made, made 0600, then moved into place.
pub fn write_private(path: String, text: String) -> Result(Nil, String) {
  let folder = case string.split(path, "/") |> list.reverse {
    [_] -> "."
    [_, ..up] -> list.reverse(up) |> string.join("/")
    [] -> "."
  }
  let _ = simplifile.create_directory_all(folder)
  let tmp = path <> ".new-" <> random(9)
  let written = {
    use _ <- result.try(simplifile.create_directory(tmp))
    use _ <- result.try(simplifile.set_permissions_octal(tmp, 0o700))
    use _ <- result.try(simplifile.write(tmp <> "/token", ""))
    use _ <- result.try(simplifile.set_permissions_octal(tmp <> "/token", 0o600))
    use _ <- result.try(simplifile.write(tmp <> "/token", text))
    simplifile.rename(tmp <> "/token", path)
  }
  let _ = simplifile.delete(tmp)
  written |> result.replace_error("cannot write " <> path)
}

/// The token file must be the user's only.
fn private(path: String) -> Result(Nil, String) {
  check_private(path, "Gmail is not logged in: run `gleam run -- gmail-login`")
}

/// A secret file must be the user's only. `missing` is the error when there
/// is no file.
pub fn check_private(path: String, missing: String) -> Result(Nil, String) {
  case simplifile.file_info(path) {
    Ok(info) ->
      case int.bitwise_and(info.mode, 0o077) {
        0 -> Ok(Nil)
        _ ->
          Error(
            path
            <> " can be read by others; run `chmod 600` on it, or log in again",
          )
      }
    Error(_) -> Error(missing)
  }
}

fn random(bytes: Int) -> String {
  crypto.strong_random_bytes(bytes) |> bit_array.base64_url_encode(False)
}

pub fn describe(settings: Gmail) -> Option(String) {
  case settings.client_file {
    "" -> None
    _ -> Some("gmail on")
  }
}
