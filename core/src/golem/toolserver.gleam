//// The tool server: an MCP server (Streamable HTTP, JSON responses only) that
//// the backend calls during a `RunAgent`. Each run has its own address,
//// `/mcp/<key>`, and its own token, so the core knows which run a call
//// belongs to. The token stops working when the run ends.
////
//// It listens on 127.0.0.1 only. This module knows nothing of the core: the
//// core passes in what to do with a list or a call.

import gleam/bit_array
import gleam/bytes_tree
import gleam/erlang/process
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/json.{type Json}
import gleam/list
import gleam/result
import gleam/string
import golem/value.{type Value}
import mist

pub type Listed {
  Listed(name: String, description: String, schema: Value)
}

pub type Handler {
  Handler(
    /// The tools of a run: key, token.
    list: fn(String, String) -> Result(List(Listed), String),
    /// Call a tool: key, token, name, arguments. `Ok` is what the tool
    /// returned; `Error` goes back to the model as a failed call.
    call: fn(String, String, String, Value) -> Result(Value, String),
  )
}

/// 1 MiB is plenty for tool arguments.
const max_body = 1_048_576

const versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

/// Start listening. Returns the port, which is useful when `port` is 0.
pub fn start(port: Int, handler: Handler) -> Result(Int, String) {
  let got = process.new_subject()
  use _ <- result.try(
    mist.new(fn(req) {
      let reply = case mist.read_body(req, max_body) {
        Ok(req) -> handle(handler, req)
        Error(_) -> text(413, "the body is too large or malformed")
      }
      response.map(reply, fn(body) { mist.Bytes(bytes_tree.from_string(body)) })
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(port)
    |> mist.after_start(fn(port, _, _) { process.send(got, port) })
    |> mist.start
    |> result.map_error(fn(e) {
      "cannot start the tool server: " <> string.inspect(e)
    }),
  )
  process.receive(got, 5000)
  |> result.replace_error("the tool server did not report its port")
}

pub fn handle(handler: Handler, req: Request(BitArray)) -> Response(String) {
  // Only local names: a page that rebinds its own name to 127.0.0.1 sends
  // its own name as the host.
  let local = req.host == "127.0.0.1" || req.host == "localhost"
  case req.method, request.path_segments(req) {
    _, _ if !local -> text(403, "only 127.0.0.1 or localhost")
    http.Post, ["mcp", key] -> {
      let token = case request.get_header(req, "authorization") {
        Ok("Bearer " <> t) -> t
        _ -> ""
      }
      case bit_array.to_string(req.body) |> result.try(parse) {
        Error(Nil) -> rpc_error(value.Null, -32_700, "parse error")
        // A notification gets no answer.
        Ok(#(value.Null, _, _)) -> response.new(202) |> response.set_body("")
        Ok(#(id, method, params)) ->
          rpc(handler, key, token, id, method, params)
      }
    }
    // No server-sent events: every answer is one JSON response.
    _, ["mcp", _] -> text(405, "use POST")
    _, _ -> text(404, "not found")
  }
}

fn parse(body: String) -> Result(#(Value, String, Value), Nil) {
  use v <- result.try(value.parse(body) |> result.replace_error(Nil))
  let id = value.field(v, "id") |> result.unwrap(value.Null)
  use method <- result.try(case value.field(v, "method") {
    Ok(value.String(m)) -> Ok(m)
    _ -> Error(Nil)
  })
  Ok(#(id, method, value.field(v, "params") |> result.unwrap(value.Null)))
}

fn rpc(
  handler: Handler,
  key: String,
  token: String,
  id: Value,
  method: String,
  params: Value,
) -> Response(String) {
  case method {
    "initialize" -> {
      let asked = case value.field(params, "protocolVersion") {
        Ok(value.String(v)) -> v
        _ -> ""
      }
      let version = case list.contains(versions, asked) {
        True -> asked
        False -> "2025-06-18"
      }
      // Check the token here too, so a wrong one fails at the start.
      case handler.list(key, token) {
        Error(e) -> rpc_error(id, -32_001, e)
        Ok(_) ->
          rpc_result(
            id,
            json.object([
              #("protocolVersion", json.string(version)),
              #("capabilities", json.object([#("tools", json.object([]))])),
              #(
                "serverInfo",
                json.object([
                  #("name", json.string("golem")),
                  #("version", json.string("1")),
                ]),
              ),
            ]),
          )
      }
    }
    "ping" -> rpc_result(id, json.object([]))
    "tools/list" ->
      case handler.list(key, token) {
        Error(e) -> rpc_error(id, -32_001, e)
        Ok(tools) ->
          rpc_result(
            id,
            json.object([
              #(
                "tools",
                json.array(tools, fn(t) {
                  json.object([
                    #("name", json.string(t.name)),
                    #("description", json.string(t.description)),
                    #("inputSchema", value.to_json(t.schema)),
                  ])
                }),
              ),
            ]),
          )
      }
    "tools/call" -> {
      let name = case value.field(params, "name") {
        Ok(value.String(n)) -> n
        _ -> ""
      }
      let args = case value.field(params, "arguments") {
        Ok(value.Object(_) as a) -> a
        _ -> value.Object([])
      }
      let #(out, is_error) = case handler.call(key, token, name, args) {
        Ok(value.String(s)) -> #(s, False)
        Ok(v) -> #(value.to_string(v), False)
        Error(e) -> #(e, True)
      }
      rpc_result(
        id,
        json.object([
          #(
            "content",
            json.preprocessed_array([
              json.object([
                #("type", json.string("text")),
                #("text", json.string(out)),
              ]),
            ]),
          ),
          #("isError", json.bool(is_error)),
        ]),
      )
    }
    _ -> rpc_error(id, -32_601, "method not found: " <> method)
  }
}

fn rpc_result(id: Value, result: Json) -> Response(String) {
  respond(
    json.object([
      #("jsonrpc", json.string("2.0")),
      #("id", value.to_json(id)),
      #("result", result),
    ]),
  )
}

fn rpc_error(id: Value, code: Int, message: String) -> Response(String) {
  respond(
    json.object([
      #("jsonrpc", json.string("2.0")),
      #("id", value.to_json(id)),
      #(
        "error",
        json.object([
          #("code", json.int(code)),
          #("message", json.string(message)),
        ]),
      ),
    ]),
  )
}

fn respond(body: Json) -> Response(String) {
  response.new(200)
  |> response.set_header("content-type", "application/json")
  |> response.set_body(json.to_string(body))
}

fn text(status: Int, message: String) -> Response(String) {
  response.new(status)
  |> response.set_header("content-type", "text/plain")
  |> response.set_body(message)
}
