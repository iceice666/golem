//// The OpenAI backend: the Responses API on the user's ChatGPT plan (Sign
//// in with ChatGPT; see `openai_auth`). This runs in a run's own process,
//// never in the core's.
////
//// - `infer`: one request, no tools.
//// - `run_agent`: Golem's own agent loop. The model only says which tool it
////   wants; the loop calls Golem's tool server (the same path as a Claude
////   Code run, so every call goes through the gate), or one of the file
////   tools of `files`, and sends the result back. It ends when the model
////   answers without a tool call.
////
//// The plan's API keeps nothing: every request has `store: false` and
//// `stream: true`, and carries the whole conversation in `input`. So the
//// session is kept by Golem: a JSON file of the items sent and received,
//// in a folder next to the workspaces that only the core's user can open.
//// Its id starts with `openai-`. A new file is written after each run that
//// succeeds, and the old one is removed. A session file over
//// `max_session_bytes` is not continued: the run reports the session lost,
//// and the core starts a new one with the context built again from the
//// log, as it does when Claude Code loses a session.
////
//// Not sent, because the plan's API refuses them: `temperature`,
//// `max_output_tokens`, `metadata`, `previous_response_id` and others.
//// Reasoning items are not sent back (without `store` they cannot be
//// continued). Item ids are dropped for the same reason.

import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import golem/claude
import golem/config.{type OpenAi}
import golem/files
import golem/openai_auth
import golem/toolserver
import golem/value.{type Value}
import simplifile

/// The most rounds (requests) in one run.
const max_rounds = 40

/// The most text of one tool result that goes to the model.
const max_tool_output = 50_000

/// A session file bigger than this is not continued.
const max_session_bytes = 400_000

/// The prefix of this backend's session ids.
pub const session_prefix = "openai-"

pub type Progress =
  fn(Step) -> Nil

pub type Step {
  Delta(text: String)
  Step(kind: String, data: Value)
}

/// What a run can call on Golem's tool server.
pub type Tools {
  Tools(
    list: fn() -> Result(List(toolserver.Listed), String),
    call: fn(String, Value) -> Result(Value, String),
  )
}

// ------------------------------------------------------------------ infer

/// One request, no tools. `model` is the model to use.
pub fn infer(
  settings: OpenAi,
  model: String,
  system: String,
  prompt: String,
  output: Option(Value),
  timeout_ms: Int,
) -> Result(claude.Final, String) {
  use turn <- result.try(
    request(
      settings,
      body(model, system, [user_item(prompt)], [], output),
      timeout_ms,
      fn(_) { Nil },
    ),
  )
  Ok(final(turn.text, "", output, value.Array([turn.usage])))
}

// -------------------------------------------------------------- the loop

/// One `RunAgent`: Golem's agent loop. `workspace` is the run's folder (an
/// absolute path); `sessions` the folder of session files.
pub fn run_agent(
  settings: OpenAi,
  system: String,
  prompt: String,
  output: Option(Value),
  session: claude.Session,
  tools: Tools,
  workspace: String,
  sessions: String,
  keep: Bool,
  timeout_ms: Int,
  on_progress: Progress,
) -> Result(claude.Final, String) {
  use _ <- result.try(private_folder(sessions))
  use _ <- result.try(
    simplifile.create_directory_all(workspace)
    |> result.replace_error("cannot make the folder " <> workspace),
  )
  use earlier <- result.try(case session {
    claude.NewSession(_) -> Ok(Some([]))
    claude.Resume(id) -> load_session(sessions, id)
  })
  case earlier {
    // The session cannot be continued: the core builds the context again.
    None ->
      Ok(
        claude.Final(
          ..final("", "", None, value.Null),
          is_error: True,
          session_lost: True,
        ),
      )
    Some(earlier) -> {
      use listed <- result.try(tools.list())
      let functions =
        list.append(
          list.map(listed, fn(t) { function(t.name, t.description, t.schema) }),
          list.map(files.tools(), fn(t) {
            function(t.name, t.description, t.schema)
          }),
        )
      on_progress(Step(
        "init",
        value.Object([
          #("backend", value.String("OpenAi")),
          #("model", value.String(settings.model)),
          #(
            "tools",
            value.Array(
              list.map(listed, fn(t) { value.String(t.name) })
              |> list.append(
                list.map(files.tools(), fn(t) { value.String(t.name) }),
              ),
            ),
          ),
        ]),
      ))
      let deadline = now_ms() + timeout_ms
      let input = list.append(earlier, [user_item(prompt)])
      use #(items, text, usage) <- result.try(
        loop(
          settings,
          system,
          input,
          functions,
          output,
          tools,
          workspace,
          deadline,
          on_progress,
          1,
          [],
        ),
      )
      // Only a named session is kept. The core removes the old file when
      // it saves the new id (or drops the session).
      use id <- result.try(case keep {
        False -> Ok("")
        True -> {
          let id = session_prefix <> unique_id()
          save_session(sessions, id, items) |> result.replace(id)
        }
      })
      Ok(final(text, id, output, value.Array(list.reverse(usage))))
    }
  }
}

fn loop(
  settings: OpenAi,
  system: String,
  input: List(Value),
  functions: List(Json),
  output: Option(Value),
  tools: Tools,
  workspace: String,
  deadline: Int,
  on_progress: Progress,
  round: Int,
  usage: List(Value),
) -> Result(#(List(Value), String, List(Value)), String) {
  use <- guard(round <= max_rounds, "the run took more than 40 model requests")
  use <- guard(!stopped(), "stopped")
  let left = deadline - now_ms()
  use <- guard(left > 0, "the run took too long")
  use turn <- result.try(
    request(
      settings,
      body(settings.model, system, input, functions, output),
      left,
      fn(text) { on_progress(Delta(text)) },
    ),
  )
  on_progress(Step("assistant", value.Array(turn.items)))
  let usage = [turn.usage, ..usage]
  let kept = list.filter_map(turn.items, keep_item)
  let calls = list.filter_map(turn.items, function_call)
  case calls {
    [] -> Ok(#(list.append(input, kept), turn.text, usage))
    _ -> {
      // A stop or the end of the time also ends the calls of this round.
      let #(results, halted) =
        list.fold(calls, #([], False), fn(acc, c) {
          let #(done, halted) = acc
          let halted = halted || stopped() || now_ms() > deadline
          let #(call_id, name, args) = c
          let #(text, ok) = case args, halted {
            _, True -> #("Error: the run was stopped, or took too long", False)
            Error(e), _ -> #("Error: " <> e, False)
            Ok(args), _ ->
              case run_tool(tools, workspace, name, args) {
                Ok(text) -> #(text, True)
                Error(e) -> #("Error: " <> e, False)
              }
          }
          let text = cut(text, max_tool_output)
          on_progress(Step(
            "tool_result",
            value.Object([
              #("call_id", value.String(call_id)),
              #("tool", value.String(name)),
              #("ok", value.Bool(ok)),
              #("output", value.String(cut(text, 4000))),
            ]),
          ))
          let result =
            value.Object([
              #("type", value.String("function_call_output")),
              #("call_id", value.String(call_id)),
              #("output", value.String(text)),
            ])
          #([result, ..done], halted)
        })
      let results = list.reverse(results)
      use <- guard(!halted, "the run was stopped, or took too long")
      loop(
        settings,
        system,
        list.flatten([input, kept, results]),
        functions,
        output,
        tools,
        workspace,
        deadline,
        on_progress,
        round + 1,
        usage,
      )
    }
  }
}

fn run_tool(
  tools: Tools,
  workspace: String,
  name: String,
  args: Value,
) -> Result(String, String) {
  case files.is_file_tool(name) {
    True -> files.call(workspace, name, args)
    False ->
      tools.call(name, args)
      |> result.map(fn(v) {
        case v {
          value.String(s) -> s
          v -> value.to_string(v)
        }
      })
  }
}

/// An output item as it goes back in the next request: messages and
/// function calls, without their ids. Reasoning items are left out.
fn keep_item(item: Value) -> Result(Value, Nil) {
  case str(item, "type") {
    "message" ->
      Ok(
        value.Object([
          #("type", value.String("message")),
          #("role", value.String("assistant")),
          #(
            "content",
            value.Array(
              list.filter_map(array(item, "content"), fn(part) {
                case str(part, "type") {
                  "output_text" ->
                    Ok(
                      value.Object([
                        #("type", value.String("output_text")),
                        #("text", value.String(str(part, "text"))),
                      ]),
                    )
                  _ -> Error(Nil)
                }
              }),
            ),
          ),
        ]),
      )
    "function_call" ->
      Ok(
        value.Object([
          #("type", value.String("function_call")),
          #("call_id", value.String(str(item, "call_id"))),
          #("name", value.String(str(item, "name"))),
          #("arguments", value.String(str(item, "arguments"))),
        ]),
      )
    _ -> Error(Nil)
  }
}

fn function_call(
  item: Value,
) -> Result(#(String, String, Result(Value, String)), Nil) {
  case str(item, "type") {
    "function_call" -> {
      let args = case str(item, "arguments") {
        "" -> Ok(value.Object([]))
        text ->
          case value.parse(text) {
            Ok(value.Object(_) as v) -> Ok(v)
            _ -> Error("the arguments are not a JSON object")
          }
      }
      Ok(#(str(item, "call_id"), str(item, "name"), args))
    }
    _ -> Error(Nil)
  }
}

// --------------------------------------------------------------- request

type Turn {
  Turn(items: List(Value), text: String, usage: Value)
}

fn user_item(text: String) -> Value {
  value.Object([
    #("type", value.String("message")),
    #("role", value.String("user")),
    #(
      "content",
      value.Array([
        value.Object([
          #("type", value.String("input_text")),
          #("text", value.String(text)),
        ]),
      ]),
    ),
  ])
}

fn function(name: String, description: String, schema: Value) -> Json {
  json.object([
    #("type", json.string("function")),
    #("name", json.string(name)),
    #("description", json.string(description)),
    #("parameters", value.to_json(schema)),
    #("strict", json.bool(False)),
  ])
}

fn body(
  model: String,
  system: String,
  input: List(Value),
  functions: List(Json),
  output: Option(Value),
) -> Json {
  json.object(
    list.flatten([
      [
        #("model", json.string(model)),
        #("instructions", json.string(system)),
        #("input", json.array(input, value.to_json)),
        #("stream", json.bool(True)),
        #("store", json.bool(False)),
      ],
      case functions {
        [] -> []
        _ -> [#("tools", json.preprocessed_array(functions))]
      },
      case output {
        None -> []
        Some(schema) -> [
          #(
            "text",
            json.object([
              #(
                "format",
                json.object([
                  #("type", json.string("json_schema")),
                  #("name", json.string("output")),
                  #("schema", value.to_json(schema)),
                  #("strict", json.bool(False)),
                ]),
              ),
            ]),
          ),
        ]
      },
    ]),
  )
}

type Streamed {
  Item(Value)
  Completed(Value)
  Failed(String)
}

type StreamError {
  HttpStatus(status: Int, body: String)
  Unreachable(reason: String)
}

@external(erlang, "golem_openai_ffi", "post_stream")
fn post_stream(
  url: String,
  headers: List(#(String, String)),
  body: String,
  timeout_ms: Int,
  on_event: fn(String) -> Nil,
) -> Result(Nil, StreamError)

@external(erlang, "golem_openai_ffi", "stopped")
fn stopped() -> Bool

/// One request to `/responses`, read as it streams. Text deltas go to
/// `on_delta`. Success only with `response.completed`.
fn request(
  settings: OpenAi,
  body: Json,
  timeout_ms: Int,
  on_delta: fn(String) -> Nil,
) -> Result(Turn, String) {
  use token <- result.try(openai_auth.access_token(settings))
  let got = process.new_subject()
  let outcome =
    post_stream(
      settings.api_url <> "/responses",
      [
        #("authorization", "Bearer " <> token),
        #("accept", "text/event-stream"),
      ],
      json.to_string(body),
      timeout_ms,
      fn(data) {
        case value.parse(data) {
          Error(_) -> Nil
          Ok(event) ->
            case str(event, "type") {
              "response.output_text.delta" -> on_delta(str(event, "delta"))
              "response.output_item.done" ->
                process.send(got, Item(field(event, "item")))
              "response.completed" ->
                process.send(got, Completed(field(event, "response")))
              "response.failed" | "response.incomplete" ->
                process.send(got, Failed(failure(event)))
              "error" -> process.send(got, Failed(failure(event)))
              _ -> Nil
            }
        }
      },
    )
  let streamed = drain(got, [])
  case outcome {
    Error(HttpStatus(status, body)) -> Error(http_error(status, body))
    Error(Unreachable(reason)) -> Error("cannot reach OpenAI: " <> reason)
    Ok(Nil) -> {
      let failed =
        list.find_map(streamed, fn(s) {
          case s {
            Failed(e) -> Ok(e)
            _ -> Error(Nil)
          }
        })
      let completed =
        list.find_map(streamed, fn(s) {
          case s {
            Completed(r) -> Ok(r)
            _ -> Error(Nil)
          }
        })
      case failed, completed {
        Ok(e), _ -> Error(e)
        Error(Nil), Error(Nil) ->
          Error("OpenAI's answer ended before it was complete")
        Error(Nil), Ok(response) -> {
          let items = case array(response, "output") {
            [] ->
              list.filter_map(streamed, fn(s) {
                case s {
                  Item(i) -> Ok(i)
                  _ -> Error(Nil)
                }
              })
            items -> items
          }
          Ok(Turn(items:, text: text_of(items), usage: field(response, "usage")))
        }
      }
    }
  }
}

fn drain(subject, acc) {
  case process.receive(subject, 0) {
    Ok(s) -> drain(subject, [s, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}

fn text_of(items: List(Value)) -> String {
  items
  |> list.filter(fn(i) { str(i, "type") == "message" })
  |> list.flat_map(fn(i) { array(i, "content") })
  |> list.filter(fn(p) { str(p, "type") == "output_text" })
  |> list.map(fn(p) { str(p, "text") })
  |> string.join("")
}

fn failure(event: Value) -> String {
  let response = field(event, "response")
  // A `response.failed` has it in `response.error`; an `error` event has
  // it in `error`, or in the event itself.
  let error = case field(response, "error"), field(event, "error") {
    value.Null, value.Null -> event
    value.Null, e -> e
    e, _ -> e
  }
  let code = str(error, "code")
  let message = case str(error, "message"), str(event, "message") {
    "", m -> m
    m, _ -> m
  }
  case str(event, "type") {
    "response.incomplete" ->
      "OpenAI's answer is incomplete: "
      <> str(field(response, "incomplete_details"), "reason")
    _ -> explain(code, message, str(error, "param"))
  }
}

/// An answer that is not 200, in words the user can act on.
fn http_error(status: Int, body: String) -> String {
  let parsed = value.parse(body) |> result.unwrap(value.Null)
  let error = field(parsed, "error")
  let message = case str(error, "message"), str(parsed, "detail") {
    "", d -> d
    m, _ -> m
  }
  case status, str(error, "code") {
    _, "" if status == 401 ->
      "OpenAI did not accept the ChatGPT login: run `gleam run -- openai-login`"
    _, code ->
      "OpenAI answered "
      <> int.to_string(status)
      <> ": "
      <> explain(code, message, str(error, "param"))
  }
}

fn explain(code: String, message: String, param: String) -> String {
  case code {
    "subscription_sharing_usage_limit_exceeded" ->
      "the ChatGPT plan's usage limit is reached; see https://chatgpt.com/settings/usage"
    "subscription_sharing_user_not_eligible" ->
      "this ChatGPT account cannot be used by apps (it needs Plus or Pro)"
    "subscription_sharing_unsupported_capability" ->
      "the ChatGPT plan's API does not support " <> param
    "subscription_sharing_usage_unavailable"
    | "subscription_sharing_user_unavailable" ->
      "the ChatGPT plan cannot be used just now; try again later"
    "subscription_sharing_invalid_user" ->
      "OpenAI did not accept the ChatGPT login: run `gleam run -- openai-login`"
    "" -> cut(message, 300)
    code -> code <> ": " <> cut(message, 300)
  }
}

// --------------------------------------------------------------- sessions

fn session_path(dir: String, id: String) -> String {
  dir <> "/" <> id <> ".json"
}

fn valid_id(id: String) -> Bool {
  string.starts_with(id, session_prefix)
  && string.length(id) <= 80
  && string.to_graphemes(id)
  |> list.all(fn(c) {
    string.contains("abcdefghijklmnopqrstuvwxyz0123456789-_", c)
  })
}

/// The items of a session, or `None` if it cannot be continued (missing,
/// not this backend's, or too big).
fn load_session(
  dir: String,
  id: String,
) -> Result(Option(List(Value)), String) {
  case valid_id(id) {
    False -> Ok(None)
    True -> {
      let path = session_path(dir, id)
      case simplifile.file_info(path) {
        Error(_) -> Ok(None)
        Ok(info) if info.size > max_session_bytes -> Ok(None)
        Ok(_) ->
          case simplifile.read(path) {
            Error(_) -> Ok(None)
            Ok(text) ->
              case json.parse(text, decode.list(value.decoder())) {
                Ok(items) -> Ok(Some(items))
                Error(_) -> Ok(None)
              }
          }
      }
    }
  }
}

/// Remove a session file. An id that is not this backend's is ignored.
pub fn delete_session(dir: String, id: String) -> Nil {
  case valid_id(id) {
    True -> {
      let _ = simplifile.delete_file(session_path(dir, id))
      Nil
    }
    False -> Nil
  }
}

fn save_session(
  dir: String,
  id: String,
  items: List(Value),
) -> Result(Nil, String) {
  let path = session_path(dir, id)
  simplifile.write(path, json.to_string(json.array(items, value.to_json)))
  |> result.replace_error("cannot write the session " <> path)
}

/// The folder of session files: only the core's user can open it.
fn private_folder(dir: String) -> Result(Nil, String) {
  use _ <- result.try(
    simplifile.create_directory_all(dir)
    |> result.replace_error("cannot make the folder " <> dir),
  )
  simplifile.set_permissions_octal(dir, 0o700)
  |> result.replace_error("cannot make " <> dir <> " private")
}

// ------------------------------------------------------------------ small

/// With an output schema, the reply is JSON; the core's own callers read it
/// from `structured`, as `claude -p` gives it.
fn final(
  text: String,
  session: String,
  output: Option(Value),
  usage: Value,
) -> claude.Final {
  claude.Final(
    text:,
    structured: case output {
      Some(_) -> value.parse(text) |> option.from_result
      None -> None
    },
    session:,
    is_error: False,
    session_lost: False,
    errors: [],
    usage: value.Object([#("usage", usage)]),
  )
}

fn field(v: Value, key: String) -> Value {
  value.field(v, key) |> result.unwrap(value.Null)
}

fn str(v: Value, key: String) -> String {
  case field(v, key) {
    value.String(s) -> s
    _ -> ""
  }
}

fn array(v: Value, key: String) -> List(Value) {
  case field(v, key) {
    value.Array(items) -> items
    _ -> []
  }
}

fn cut(text: String, max: Int) -> String {
  case string.length(text) > max {
    True -> string.slice(text, 0, max) <> "…(cut)"
    False -> text
  }
}

@external(erlang, "golem_port_ffi", "unique_id")
fn unique_id() -> String

@external(erlang, "golem_openai_ffi", "monotonic_ms")
fn now_ms() -> Int

fn guard(ok: Bool, error: String, next: fn() -> Result(a, String)) {
  case ok {
    True -> next()
    False -> Error(error)
  }
}
