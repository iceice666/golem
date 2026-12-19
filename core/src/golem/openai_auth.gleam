//// Sign in with ChatGPT: the login, and the tokens that let Golem call the
//// OpenAI API on the user's ChatGPT plan (Plus or Pro).
////
//// The user runs `gleam run -- openai-login` once. The command listens on
//// `127.0.0.1:<redirect_port>/auth/callback` and prints an address on
//// auth.openai.com; the user signs in there and allows Golem. OAuth with
//// PKCE, so a code caught on the way is of no use. The first login
//// registers Golem as an app (`client_id=dynamic_agent_client`); OpenAI
//// sends back the app's own client id, which later logins and every token
//// refresh use. `ext_agent_host_id` is made once per install and kept.
////
//// The token file (`[openai] token_file`, 0600) keeps the client id, the
//// host id and the tokens. An access token lasts an hour; a refresh token
//// lasts 30 days, and each refresh gives a new one that replaces it. A
//// refresh token works once, so refreshes take a lock: two runs never
//// refresh at the same time. Tokens never go into the event log, memory or
//// a prompt.
////
//// The ID token is not checked or kept: Golem does not use the identity,
//// only the access token, which comes straight from the token endpoint
//// over TLS.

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
import gleam/time/timestamp
import gleam/uri
import golem/config.{type OpenAi}
import golem/gmail
import mist
import simplifile

/// What Golem asks for: the plan's tokens (`chatgpt.tokens.use.direct`) for
/// the API, and a refresh token (`offline_access`).
pub const scope =
  "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"

/// The API the tokens are for. It stays the same when `api_url` is changed
/// for tests.
pub const resource = "https://api.openai.com/v1"

const register_client = "dynamic_agent_client"

const app_name = "Golem"

/// A refresh this close to the end of the access token, in seconds.
const refresh_margin = 120

const login_again = "run `gleam run -- openai-login`"

pub type Tokens {
  Tokens(
    /// The app's own client id, from the first login.
    client_id: String,
    /// `ext_agent_host_id`: one per install, kept across logins.
    host_id: String,
    access: String,
    refresh: String,
    /// Unix seconds.
    expires_at: Int,
  )
}

// ----------------------------------------------------------------- tokens

/// Logged in: the token file has a refresh token.
pub fn logged_in(settings: OpenAi) -> Bool {
  case load(settings) {
    Ok(t) -> t.refresh != ""
    Error(_) -> False
  }
}

/// An access token that is good for at least two more minutes. Refreshes
/// it first if needed, under the lock.
pub fn access_token(settings: OpenAi) -> Result(String, String) {
  use <- with_lock("openai-token")
  use t <- result.try(load(settings))
  use <- guard(t.refresh != "", "ChatGPT is not logged in: " <> login_again)
  case t.expires_at - now() > refresh_margin && t.access != "" {
    True -> Ok(t.access)
    False -> {
      use fresh <- result.try(refresh(settings, t))
      Ok(fresh.access)
    }
  }
}

fn refresh(settings: OpenAi, t: Tokens) -> Result(Tokens, String) {
  case
    token_request(settings, [
      #("grant_type", "refresh_token"),
      #("client_id", t.client_id),
      #("refresh_token", t.refresh),
      #("resource", resource),
    ])
  {
    Ok(body) -> {
      use got <- result.try(read_grant(body))
      let fresh =
        Tokens(
          ..t,
          access: got.access,
          // Each refresh gives a new refresh token; the old one is spent.
          refresh: option.unwrap(got.refresh, t.refresh),
          expires_at: now() + got.expires_in,
        )
      use _ <- result.try(save(settings, fresh))
      Ok(fresh)
    }
    Error(Refused(code)) -> {
      // The refresh token cannot be used again. It is cleared; the client
      // id and host id stay for the next login. Not if the file has changed
      // since: `openai-login` runs in another program, outside the lock.
      let _ = case load(settings) {
        Ok(now) if now.refresh == t.refresh ->
          save(settings, Tokens(..t, access: "", refresh: "", expires_at: 0))
        _ -> Ok(Nil)
      }
      Error("the ChatGPT login has ended (" <> code <> "); " <> login_again)
    }
    Error(Failed(e)) -> Error(e)
  }
}

type Grant {
  Grant(access: String, refresh: Option(String), expires_in: Int)
}

fn read_grant(body: String) -> Result(Grant, String) {
  let decoder = {
    use access <- decode.field("access_token", decode.string)
    use refresh <- decode.optional_field(
      "refresh_token",
      None,
      decode.optional(decode.string),
    )
    use expires_in <- decode.optional_field("expires_in", 3600, decode.int)
    use scope <- decode.optional_field("scope", "", decode.string)
    decode.success(#(Grant(access:, refresh:, expires_in:), scope))
  }
  use #(grant, granted) <- result.try(
    json.parse(body, decoder)
    |> result.replace_error("OpenAI did not give an access token"),
  )
  // Without this scope the tokens cannot use the plan.
  case
    granted == ""
    || string.split(granted, " ") |> list.contains("chatgpt.tokens.use.direct")
  {
    True -> Ok(grant)
    False ->
      Error(
        "OpenAI did not allow the use of the ChatGPT plan (scope chatgpt.tokens.use.direct)",
      )
  }
}

type TokenError {
  /// The grant was refused: the code or refresh token cannot be used.
  Refused(code: String)
  Failed(String)
}

/// The answers that mean the code or refresh token cannot be used again
/// (OpenAI's "Errors and recovery"). Any other error keeps the tokens.
const spent = [
  "invalid_grant", "invalid_refresh_token", "token_expired",
  "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused",
]

fn token_request(
  settings: OpenAi,
  form: List(#(String, String)),
) -> Result(String, TokenError) {
  use req <- result.try(
    request.to(settings.auth_url <> "/api/accounts/oauth/token")
    |> result.replace_error(Failed("openai auth_url is not valid")),
  )
  let req =
    req
    |> request.set_method(http.Post)
    |> request.set_header("content-type", "application/x-www-form-urlencoded")
    |> request.set_body(uri.query_to_string(form))
  case httpc.configure() |> httpc.timeout(30_000) |> httpc.dispatch(req) {
    Ok(resp) if resp.status == 200 -> Ok(resp.body)
    Ok(resp) -> {
      let code =
        json.parse(
          resp.body,
          decode.field("error", decode.string, decode.success),
        )
        |> result.unwrap("")
      case list.contains(spent, code) {
        True -> Error(Refused(code))
        False ->
          Error(Failed(
            "OpenAI's sign-in answered "
            <> int.to_string(resp.status)
            <> case code {
              "" -> ""
              c -> ": " <> c
            },
          ))
      }
    }
    Error(e) -> Error(Failed("cannot reach OpenAI: " <> string.inspect(e)))
  }
}

pub fn load(settings: OpenAi) -> Result(Tokens, String) {
  use _ <- result.try(gmail.check_private(
    settings.token_file,
    "ChatGPT is not logged in: " <> login_again,
  ))
  use text <- result.try(
    simplifile.read(settings.token_file)
    |> result.replace_error("cannot read " <> settings.token_file),
  )
  let decoder = {
    use client_id <- decode.field("client_id", decode.string)
    use host_id <- decode.field("host_id", decode.string)
    use access <- decode.optional_field("access_token", "", decode.string)
    use refresh <- decode.optional_field("refresh_token", "", decode.string)
    use expires_at <- decode.optional_field("expires_at", 0, decode.int)
    decode.success(Tokens(client_id:, host_id:, access:, refresh:, expires_at:))
  }
  json.parse(text, decoder)
  |> result.replace_error(settings.token_file <> " is not a Golem token file")
}

fn save(settings: OpenAi, t: Tokens) -> Result(Nil, String) {
  gmail.write_private(
    settings.token_file,
    json.to_string(
      json.object([
        #("client_id", json.string(t.client_id)),
        #("host_id", json.string(t.host_id)),
        #("access_token", json.string(t.access)),
        #("refresh_token", json.string(t.refresh)),
        #("expires_at", json.int(t.expires_at)),
      ]),
    ),
  )
}

// ------------------------------------------------------------------ login

/// A login that has begun: the address to open, and what the callback must
/// match.
pub type Login {
  Login(
    url: String,
    state: String,
    verifier: String,
    redirect: String,
    /// The app's client id from an earlier login, if there is one.
    client_id: Option(String),
    host_id: String,
  )
}

/// Begin a login. An earlier login's client id and host id are used again,
/// so a new login does not register another app.
pub fn begin(settings: OpenAi) -> Login {
  let #(client_id, host_id) = case load(settings) {
    Ok(t) -> #(Some(t.client_id), t.host_id)
    Error(_) -> #(None, "urn:uuid:" <> uuid())
  }
  let verifier = random(32)
  let challenge =
    crypto.hash(crypto.Sha256, bit_array.from_string(verifier))
    |> bit_array.base64_url_encode(False)
  let state = random(16)
  let redirect =
    "http://127.0.0.1:"
    <> int.to_string(settings.redirect_port)
    <> "/auth/callback"
  let query =
    list.flatten([
      [
        #("response_type", "code"),
        #("client_id", option.unwrap(client_id, register_client)),
        #("redirect_uri", redirect),
        #("scope", scope),
        #("resource", resource),
        #("code_challenge", challenge),
        #("code_challenge_method", "S256"),
        #("state", state),
        #("nonce", random(16)),
        #("ext_agent_host_id", host_id),
      ],
      case client_id {
        None -> [#("agent_name_hint", app_name)]
        Some(_) -> []
      },
    ])
  Login(
    url: settings.auth_url
      <> "/api/accounts/authorize?"
      <> uri.query_to_string(query),
    state:,
    verifier:,
    redirect:,
    client_id:,
    host_id:,
  )
}

/// What came back to the callback.
pub type Callback {
  /// Not this login's answer (another request to the port): wait on.
  NotOurs
  Answered(Result(Nil, String))
}

/// Finish a login with the callback's query: exchange the code and save
/// the tokens.
pub fn finish(
  settings: OpenAi,
  login: Login,
  query: List(#(String, String)),
) -> Callback {
  let get = fn(key) { list.key_find(query, key) |> result.unwrap("") }
  case get("state") == login.state && login.state != "" {
    False -> NotOurs
    True ->
      Answered({
        use <- guard(
          get("error") == "",
          "OpenAI said: " <> get("error") <> " " <> get("error_description"),
        )
        use code <- result.try(case get("code") {
          "" -> Error("OpenAI sent no code")
          c -> Ok(c)
        })
        // A first login registers the app; its own client id comes back
        // here, and is used from now on.
        use client_id <- result.try(case login.client_id, get("client_id") {
          Some(id), _ -> Ok(id)
          None, "" | None, "dynamic_agent_client" ->
            Error("OpenAI did not register the app (no client_id came back)")
          None, id -> Ok(id)
        })
        use body <- result.try(
          token_request(settings, [
            #("grant_type", "authorization_code"),
            #("client_id", client_id),
            #("code", code),
            #("code_verifier", login.verifier),
            #("redirect_uri", login.redirect),
            #("resource", resource),
          ])
          |> result.map_error(fn(e) {
            case e {
              Refused(c) -> "OpenAI refused the code (" <> c <> "); try again"
              Failed(m) -> m
            }
          }),
        )
        use got <- result.try(read_grant(body))
        use refresh <- result.try(case got.refresh {
          Some(r) if r != "" -> Ok(r)
          _ -> Error("OpenAI gave no refresh token")
        })
        save(
          settings,
          Tokens(
            client_id:,
            host_id: login.host_id,
            access: got.access,
            refresh:,
            expires_at: now() + got.expires_in,
          ),
        )
      })
  }
}

/// The one-time login. `show` prints the address to open. The callback
/// port is fixed by `redirect_port`; on a server without a browser, forward
/// it first (`ssh -L 1455:127.0.0.1:1455 server`).
pub fn login(settings: OpenAi, show: fn(String) -> Nil) -> Result(Nil, String) {
  let started = begin(settings)
  let got = process.new_subject()
  let port_got = process.new_subject()
  use _ <- result.try(
    mist.new(fn(req) {
      case request.path_segments(req) {
        ["auth", "callback"] -> {
          let query = request.get_query(req) |> result.unwrap([])
          let answer = process.new_subject()
          process.send(got, #(query, answer))
          let text = case process.receive(answer, 60_000) {
            Ok(True) -> "Golem：登入好了，可以關掉這個分頁。"
            _ -> "Golem：登入沒有完成，請看終端機上的訊息。"
          }
          page(200, text)
        }
        _ -> page(404, "not found")
      }
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(settings.redirect_port)
    |> mist.after_start(fn(port, _, _) { process.send(port_got, port) })
    |> mist.start
    |> result.map_error(fn(e) {
      "cannot listen on 127.0.0.1:"
      <> int.to_string(settings.redirect_port)
      <> ": "
      <> string.inspect(e)
    }),
  )
  use _ <- result.try(
    process.receive(port_got, 5000) |> result.replace_error("no port"),
  )
  show(started.url)
  wait(settings, started, got)
}

fn wait(settings, started, got) -> Result(Nil, String) {
  case process.receive(got, 600_000) {
    Error(Nil) -> Error("no answer from the browser in 10 minutes")
    Ok(#(query, answer)) ->
      case finish(settings, started, query) {
        NotOurs -> {
          process.send(answer, False)
          wait(settings, started, got)
        }
        Answered(result) -> {
          process.send(answer, result.is_ok(result))
          // Let the page be sent before the command ends.
          process.sleep(200)
          result
        }
      }
  }
}

fn page(status: Int, text: String) {
  response.new(status)
  |> response.set_header("content-type", "text/plain; charset=utf-8")
  |> response.set_body(mist.Bytes(bytes_tree.from_string(text)))
}

// ------------------------------------------------------------------ small

@external(erlang, "golem_openai_ffi", "with_lock")
fn with_lock(name: String, body: fn() -> a) -> a

fn now() -> Int {
  let #(s, _) =
    timestamp.system_time() |> timestamp.to_unix_seconds_and_nanoseconds
  s
}

fn random(bytes: Int) -> String {
  crypto.strong_random_bytes(bytes) |> bit_array.base64_url_encode(False)
}

/// A random UUID (version 4).
@external(erlang, "golem_port_ffi", "unique_id")
fn uuid() -> String

fn guard(ok: Bool, error: String, next: fn() -> Result(a, String)) {
  case ok {
    True -> next()
    False -> Error(error)
  }
}
