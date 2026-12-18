//// Golem command line.
////
////     gleam run -- dev [--db PATH] [PLUGIN_DIR ...]
////     gleam run -- log [--db PATH] [--after SEQ]
////     gleam run -- trace [--db PATH] COMMAND_ID
////     gleam run -- replay [--db PATH] PLUGIN
////     gleam run -- plugins [--db PATH]
////
//// `dev` installs the plugins in the given folders, starts the core, and reads
//// lines from standard input as messages in the main conversation.

import argv
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list

import gleam/result
import gleam/string
import golem/core
import golem/manifest
import golem/primitive
import golem/store
import golem/trace
import simplifile

pub fn main() -> Nil {
  let #(db, args) = db_flag(argv.load().arguments, "golem.db", [])
  let result = case args {
    ["dev", ..dirs] -> dev(db, dirs)
    ["log"] -> log(db, 0)
    ["log", "--after", seq] -> log(db, int.parse(seq) |> result.unwrap(0))
    ["trace", id] ->
      with_store(db, fn(s) { trace.command(s, id) |> result.map(print_lines) })
    ["replay", name] -> with_store(db, fn(s) { replay(s, name) })
    ["plugins"] -> with_store(db, fn(s) { Ok(list_plugins(s)) })
    _ -> Error(usage)
  }
  case result {
    Ok(Nil) -> Nil
    Error(e) -> io.println_error(e)
  }
}

const usage =
  "usage:
  gleam run -- dev [--db PATH] [PLUGIN_DIR ...]
  gleam run -- log [--db PATH] [--after SEQ]
  gleam run -- trace [--db PATH] COMMAND_ID
  gleam run -- replay [--db PATH] PLUGIN
  gleam run -- plugins [--db PATH]"

fn db_flag(args: List(String), db: String, rest: List(String)) {
  case args {
    ["--db", path, ..tail] -> db_flag(tail, path, rest)
    [arg, ..tail] -> db_flag(tail, db, [arg, ..rest])
    [] -> #(db, list.reverse(rest))
  }
}

fn with_store(path: String, f: fn(store.Store) -> Result(Nil, String)) {
  use s <- result.try(store.open(path))
  let out = f(s)
  store.close(s)
  out
}

fn print_lines(lines: List(String)) -> Nil {
  list.each(lines, io.println)
}

fn log(db: String, after: Int) -> Result(Nil, String) {
  use s <- with_store(db)
  store.records(s, after, 1_000_000)
  |> list.map(trace.show_record)
  |> print_lines
  |> Ok
}

fn list_plugins(s: store.Store) -> Nil {
  store.plugins(s)
  |> list.each(fn(p) {
    io.println(
      p.name
      <> "  "
      <> store.version(p)
      <> "  updates="
      <> int.to_string(p.updates)
      <> "  state="
      <> p.state,
    )
  })
}

fn replay(s: store.Store, name: String) -> Result(Nil, String) {
  use r <- result.try(trace.replay(s, name))
  io.println(
    r.plugin
    <> ": replayed "
    <> int.to_string(r.events)
    <> " events, "
    <> int.to_string(r.same)
    <> " gave the same result",
  )
  list.each(r.different, fn(line) { io.println("  different: " <> line) })
  Ok(Nil)
}

/// Read a plugin folder: its `golem.toml`, and the module built by
/// `cargo build --release --target wasm32-unknown-unknown`.
pub fn read_plugin(dir: String) -> Result(#(String, BitArray), String) {
  let dir = case string.ends_with(dir, "/") {
    True -> string.drop_end(dir, 1)
    False -> dir
  }
  use text <- result.try(
    simplifile.read(dir <> "/golem.toml")
    |> result.replace_error("cannot read " <> dir <> "/golem.toml"),
  )
  use m <- result.try(manifest.parse(text))
  let candidates = [
    dir <> "/" <> m.name <> ".wasm",
    dir <> "/../../target/wasm32-unknown-unknown/release/" <> m.name <> ".wasm",
  ]
  use bytes <- result.try(
    list.find_map(candidates, fn(path) {
      simplifile.read_bits(path) |> result.replace_error(Nil)
    })
    |> result.replace_error(
      "cannot find the module; tried " <> string.join(candidates, ", "),
    ),
  )
  Ok(#(text, bytes))
}

fn dev(db: String, dirs: List(String)) -> Result(Nil, String) {
  use c <- result.try(core.start(db))
  // Only the process that makes a Subject can receive on it, so the printer
  // makes its own and hands it to the core.
  process.spawn(fn() {
    let notices = process.new_subject()
    core.listen(c, notices)
    print_notices(notices)
  })
  use _ <- result.try(
    list.try_each(dirs, fn(dir) {
      use #(text, bytes) <- result.try(read_plugin(dir))
      use version <- result.try(core.install(c, text, bytes, "local:" <> dir))
      io.println("loaded " <> dir <> " as " <> version)
      Ok(Nil)
    }),
  )
  io.println(
    "Type a message for the main conversation. Commands: :log, :trace ID, :replay PLUGIN, :plugins, :quit",
  )
  repl(c, db)
  core.stop(c)
  Ok(Nil)
}

fn print_notices(notices: process.Subject(core.Notice)) -> Nil {
  case process.receive_forever(notices) {
    core.Told(command:, text:, origin:, ..) -> {
      let who = case origin {
        primitive.FromUser -> "golem"
        primitive.FromSystem -> "golem (on its own)"
      }
      io.println(who <> "> " <> text <> "    [" <> command <> "]")
    }
    core.UpdateFailed(plugin:, event:, reason:) ->
      io.println(
        "! "
        <> plugin
        <> " failed on event "
        <> int.to_string(event)
        <> ": "
        // A trap's backtrace is long; the log keeps all of it.
        <> first_line(reason),
      )
    core.Waiting(command:, summary:, ..) ->
      io.println("? waiting for you: " <> command <> " " <> summary)
    core.Uncertain(command:, summary:, ..) ->
      io.println("? not sure whether this ran: " <> command <> " " <> summary)
  }
  print_notices(notices)
}

fn first_line(text: String) -> String {
  case string.split_once(text, "\n") {
    Ok(#(first, _)) -> first
    Error(Nil) -> text
  }
}

@external(erlang, "golem_ffi", "read_line")
fn read_line() -> Result(String, Nil)

fn repl(c: core.Core, db: String) -> Nil {
  case read_line() {
    Error(Nil) -> Nil
    Ok(line) -> {
      let line = string.trim(line)
      case line {
        ":quit" -> Nil
        "" -> repl(c, db)
        _ -> {
          case line {
            ":log" -> {
              let _ = log(db, 0)
              Nil
            }
            ":plugins" -> {
              let _ = with_store(db, fn(s) { Ok(list_plugins(s)) })
              Nil
            }
            ":trace " <> id -> {
              let _ =
                with_store(db, fn(s) {
                  trace.command(s, string.trim(id)) |> result.map(print_lines)
                })
              Nil
            }
            ":replay " <> name -> {
              let _ = with_store(db, fn(s) { replay(s, string.trim(name)) })
              Nil
            }
            _ -> {
              let _ = core.user_message(c, primitive.main, line)
              Nil
            }
          }
          // Give the plugins a moment, so replies print before the next prompt.
          process.sleep(150)
          repl(c, db)
        }
      }
    }
  }
}
