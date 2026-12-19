//// Golem command line.
////
////     gleam run -- dev [--db PATH] [--config PATH] [--reinstall] [PLUGIN_DIR ...]
////     gleam run -- vendor [--config PATH]
////     gleam run -- gmail-login [--config PATH]
////     gleam run -- openai-login [--config PATH]
////     gleam run -- log [--db PATH] [--after SEQ]
////     gleam run -- trace [--db PATH] COMMAND_ID
////     gleam run -- replay [--db PATH] PLUGIN
////     gleam run -- plugins [--db PATH]
////
//// `dev` installs the plugins in the given folders that are not installed yet
//// (with `--reinstall`, those that are too: by the user's own hand, with no
//// checks), starts the core, and reads lines from standard input as messages
//// in the main conversation. If no conversation plugin is installed, it
//// installs the base copy from `../plugins/conversation`. It makes the plugin
//// repo if it is missing, from `../plugins`. With `[http]` in the config, it
//// also serves `POST /share` and the cards page.
////
//// `vendor` puts the crates that plugins may use in `build.vendor`. It uses
//// the network, once.

import argv
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list

import gleam/option.{None, Some}
import gleam/result
import gleam/string
import golem/build
import golem/cards
import golem/config
import golem/core
import golem/gmail
import golem/http
import golem/manifest
import golem/openai_auth
import golem/primitive
import golem/repo
import golem/store
import golem/trace
import simplifile

pub fn main() -> Nil {
  let #(db, config_path, args) =
    flags(argv.load().arguments, "golem.db", "", [])
  let result = case args {
    ["dev", "--reinstall", ..dirs] -> dev(db, config_path, dirs, True)
    ["dev", ..dirs] -> dev(db, config_path, dirs, False)
    ["vendor"] -> {
      use settings <- result.try(load_config(config_path))
      use dir <- result.try(build.vendor(settings.build))
      io.println("vendored the allowed crates in " <> dir)
      Ok(Nil)
    }
    ["gmail-login"] -> {
      use settings <- result.try(load_config(config_path))
      io.println(
        "Open this address in a browser, sign in, and allow read-only access to Gmail:",
      )
      use _ <- result.try(
        gmail.login(settings.gmail, fn(url) { io.println("\n" <> url <> "\n") }),
      )
      io.println("logged in; the token is in " <> settings.gmail.token_file)
      Ok(Nil)
    }
    ["openai-login"] -> {
      use settings <- result.try(load_config(config_path))
      use o <- result.try(case settings.backend.openai {
        Some(o) -> Ok(o)
        None -> Error("set [openai] with a model in the config first")
      })
      io.println(
        "Open this address in a browser on this machine (or forward port "
        <> int.to_string(o.redirect_port)
        <> " to it), sign in to ChatGPT, and allow Golem:",
      )
      use _ <- result.try(
        openai_auth.login(o, fn(url) { io.println("\n" <> url <> "\n") }),
      )
      io.println("logged in; the tokens are in " <> o.token_file)
      Ok(Nil)
    }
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
  gleam run -- dev [--db PATH] [--config PATH] [--reinstall] [PLUGIN_DIR ...]
  gleam run -- vendor [--config PATH]
  gleam run -- gmail-login [--config PATH]
  gleam run -- openai-login [--config PATH]
  gleam run -- log [--db PATH] [--after SEQ]
  gleam run -- trace [--db PATH] COMMAND_ID
  gleam run -- replay [--db PATH] PLUGIN
  gleam run -- plugins [--db PATH]"

fn flags(args: List(String), db: String, config: String, rest: List(String)) {
  case args {
    ["--db", path, ..tail] -> flags(tail, path, config, rest)
    ["--config", path, ..tail] -> flags(tail, db, path, rest)
    [arg, ..tail] -> flags(tail, db, config, [arg, ..rest])
    [] -> #(db, config, list.reverse(rest))
  }
}

/// The base copy of the conversation plugin, in the core repo.
const base_conversation = "../plugins/conversation"

fn with_store(path: String, f: fn(store.Store) -> Result(a, String)) {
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

fn load_config(path: String) -> Result(config.Config, String) {
  case path {
    "" -> Ok(config.default())
    path -> config.load(path)
  }
}

/// The plugins that start the plugin repo.
const seeds = ["conversation", "echo", "homework"]

fn dev(
  db: String,
  config_path: String,
  dirs: List(String),
  reinstall: Bool,
) -> Result(Nil, String) {
  use settings <- result.try(load_config(config_path))
  io.println(config.describe(settings))
  use _ <- result.try(repo.init(
    settings.repo,
    list.map(seeds, fn(name) { #(name, "../plugins/" <> name) }),
    settings.build.dir,
  ))
  use c <- result.try(core.start_with(db, settings))
  io.println("tool server on 127.0.0.1:" <> int.to_string(core.tool_port(c)))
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
      use m <- result.try(manifest.parse(text))
      let installed = list.any(core.versions(c), fn(pair) { pair.0 == m.name })
      case installed && !reinstall {
        True -> {
          io.println(
            m.name
            <> " is installed; changes go through plugin.propose (or use --reinstall)",
          )
          Ok(Nil)
        }
        False -> {
          use version <- result.try(core.install(
            c,
            text,
            bytes,
            "local:" <> dir,
          ))
          io.println("loaded " <> dir <> " as " <> version)
          Ok(Nil)
        }
      }
    }),
  )
  let has_conversation =
    with_store(db, fn(s) {
      Ok(store.plugin(s, manifest.conversation_plugin) |> result.is_ok)
    })
    |> result.unwrap(False)
  use _ <- result.try(case has_conversation {
    True -> Ok(Nil)
    False -> {
      use #(text, bytes) <- result.try(read_plugin(base_conversation))
      use version <- result.try(core.install(c, text, bytes, "base"))
      io.println("loaded the base conversation plugin as " <> version)
      Ok(Nil)
    }
  })
  use _ <- result.try(case settings.http {
    Some(h) -> {
      use port <- result.try(http.start(c, h, settings.nodes))
      io.println("POST /share on 127.0.0.1:" <> int.to_string(port))
      Ok(Nil)
    }
    // Nodes connect to the HTTP server: without it, none can.
    None ->
      case settings.nodes.nodes {
        [] -> Ok(Nil)
        _ -> Error("[nodes] needs [http]: nodes connect to GET /node")
      }
  })
  io.println(
    "Type a message for the main conversation. Commands: :cards, :answer ID CHOICE, :held, :log, :trace ID, :replay PLUGIN, :plugins, :rollback PLUGIN, :memory [SUBJECT], :sessions, :session NODE FOLDER TASK, :next SESSION TASK, :in TOPIC TASK, :topic NAME NODE FOLDER, :stop RUN, :quit",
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
    core.CardWaiting(card:, hash:) ->
      io.println(
        "? " <> cards.to_text(card, hash) <> "\n  answer with :answer ID CHOICE",
      )
    core.PushFailed(reason:) -> io.println("! push failed: " <> reason)
    core.PluginNote(plugin:, text:) ->
      io.println("* " <> plugin <> ": " <> text)
    core.Streamed(text:, ..) -> io.print(text)
    core.RunFinished(command:, conversation:, result:) ->
      case conversation, result {
        Some(_), Ok(_) -> io.println("    [" <> command <> "]")
        None, Ok(text) -> io.println("~ " <> command <> " done: " <> text)
        _, Error(e) ->
          io.println("\n! " <> command <> " failed: " <> first_line(e))
      }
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
            ":cards" -> {
              let live = core.live(c)
              case core.open_cards(c) {
                [] -> io.println("no cards wait for you")
                open ->
                  list.each(open, fn(pair) {
                    io.println("? " <> cards.to_text(pair.0, pair.1))
                    case list.key_find(live, { pair.0 }.id) {
                      Ok(text) -> io.println("  " <> text)
                      Error(Nil) -> Nil
                    }
                  })
              }
            }
            ":held" ->
              list.each(core.take_held(c), fn(h) {
                io.println("golem (held, " <> h.0 <> ")> " <> h.1)
              })
            ":answer " <> rest -> {
              let #(id, choice) =
                string.split_once(string.trim(rest), " ")
                |> result.unwrap(#(string.trim(rest), ""))
              // The shell shows the card before you answer, so it answers
              // the card as it is now.
              let hash =
                core.open_cards(c)
                |> list.find(fn(pair) { { pair.0 }.id == id })
                |> result.map(fn(pair) { pair.1 })
                |> result.unwrap("")
              case core.answer(c, id, string.trim(choice), hash) {
                Ok(Nil) -> io.println("answered " <> id)
                Error(e) -> io.println("! " <> e)
              }
            }
            ":rollback " <> name ->
              case core.roll_back(c, string.trim(name), "") {
                Ok(version) -> io.println("rolled back to " <> version)
                Error(e) -> io.println("! " <> e)
              }
            ":memory" <> subject ->
              case core.memory_view(c, string.trim(subject)) {
                Ok(text) -> io.println(text)
                Error(e) -> io.println("! " <> e)
              }
            ":sessions" -> io.println(core.work_overview(c))
            ":session " <> rest ->
              case string.split(string.trim(rest), " ") {
                [node, folder, ..task] ->
                  started(core.start_work(
                    c,
                    core.WorkRequest(
                      node:,
                      folder:,
                      task: string.join(task, " "),
                      topic: None,
                      session: None,
                      by: "user",
                    ),
                  ))
                _ -> io.println("! :session NODE FOLDER TASK")
              }
            ":next " <> rest ->
              case string.split_once(string.trim(rest), " ") {
                Ok(#(session, task)) ->
                  started(core.start_work(
                    c,
                    core.WorkRequest(
                      node: "",
                      folder: "",
                      task:,
                      topic: None,
                      session: Some(session),
                      by: "user",
                    ),
                  ))
                Error(Nil) -> io.println("! :next SESSION TASK")
              }
            ":in " <> rest ->
              case string.split_once(string.trim(rest), " ") {
                Ok(#(name, task)) ->
                  case core.topic(c, name) {
                    Error(Nil) -> io.println("! no topic named " <> name)
                    Ok(t) ->
                      started(core.start_work(
                        c,
                        core.WorkRequest(
                          node: t.node,
                          folder: t.folder,
                          task:,
                          topic: Some(t.name),
                          session: None,
                          by: "user",
                        ),
                      ))
                  }
                Error(Nil) -> io.println("! :in TOPIC TASK")
              }
            ":topic " <> rest ->
              case string.split(string.trim(rest), " ") {
                [name, node, folder] ->
                  case core.set_topic(c, name, node, folder) {
                    Ok(id) -> io.println("topic " <> id)
                    Error(e) -> io.println("! " <> e)
                  }
                _ -> io.println("! :topic NAME NODE FOLDER")
              }
            ":stop " <> run ->
              case core.stop_work(c, string.trim(run)) {
                Ok(Nil) -> io.println("stopped " <> string.trim(run))
                Error(e) -> io.println("! " <> e)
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

fn started(result: Result(#(String, String), String)) -> Nil {
  case result {
    Ok(#(session, run)) -> io.println("started " <> run <> " in " <> session)
    Error(e) -> io.println("! " <> e)
  }
}
