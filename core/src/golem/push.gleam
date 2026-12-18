//// Push to the phone through the user's own ntfy server. The core sends a
//// push; plugins and the assistant cannot. A push carries one line only,
//// because it shows on the lock screen. The full content is in Golem.

import gleam/http
import gleam/http/request
import gleam/httpc
import gleam/result
import gleam/string
import golem/config

/// Send one line. It runs in the caller's process; the core calls it from a
/// process of its own, so a slow server does not stop the core.
pub fn send(settings: config.Push, line: String) -> Result(Nil, String) {
  use req <- result.try(
    request.to(settings.url)
    |> result.replace_error("push.url is not a valid address"),
  )
  let req =
    req
    |> request.set_method(http.Post)
    |> request.set_header("title", "Golem")
    |> request.set_body(line)
  let req = case settings.token {
    "" -> req
    token -> request.set_header(req, "authorization", "Bearer " <> token)
  }
  let req = case settings.click {
    "" -> req
    click -> request.set_header(req, "click", click)
  }
  case httpc.configure() |> httpc.timeout(10_000) |> httpc.dispatch(req) {
    Ok(resp) if resp.status >= 200 && resp.status < 300 -> Ok(Nil)
    Ok(resp) ->
      Error(
        "ntfy answered "
        <> string.inspect(resp.status)
        <> ": "
        <> string.slice(resp.body, 0, 200),
      )
    Error(e) -> Error("ntfy: " <> string.inspect(e))
  }
}
