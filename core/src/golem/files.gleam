//// File tools for a run on the OpenAI backend: `file_list`, `file_read`
//// and `file_write`, in the run's own workspace only. Their names have one
//// `_`, so they never meet a tool of Golem's tool server (`a__b`). Claude Code has its
//// own file tools; this backend has none, and the assistant needs them to
//// write a plugin before `plugin.propose`.
////
//// They run in the core's process as the core's user, so a path must stay
//// in the workspace. The workspace is under `agent.openai_root`, which only
//// the core's user can open, so the sandbox user cannot change it while a
//// tool runs. As a second line, links are not followed:
//// a path is relative, has no `..` parts, and no part of it may be
//// a symbolic link. A file with more than one hard link is not read (it
//// could be another of the user's files). A write goes to a new file that
//// replaces the old one, so it never writes through a link.

import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import golem/value.{type Value}
import simplifile

const max_read = 262_144

const max_write = 1_048_576

const max_entries = 500

pub type FileTool {
  FileTool(name: String, description: String, schema: Value)
}

pub fn tools() -> List(FileTool) {
  let path = fn(what) {
    #(
      "path",
      value.Object([
        #("type", value.String("string")),
        #("description", value.String(what)),
      ]),
    )
  }
  [
    FileTool(
      "file_list",
      "List a folder of your workspace. Folders end with /.",
      object([path("A folder in the workspace, relative; \".\" for the top")], [
        "path",
      ]),
    ),
    FileTool(
      "file_read",
      "Read a text file of your workspace (at most 256 KiB).",
      object([path("A file in the workspace, relative")], ["path"]),
    ),
    FileTool(
      "file_write",
      "Write a text file in your workspace, replacing it if it is there. Missing folders are made.",
      object(
        [
          path("A file in the workspace, relative"),
          #("text", value.Object([#("type", value.String("string"))])),
        ],
        ["path", "text"],
      ),
    ),
  ]
}

fn object(props: List(#(String, Value)), required: List(String)) -> Value {
  value.Object([
    #("type", value.String("object")),
    #("properties", value.Object(props)),
    #("required", value.Array(list.map(required, value.String))),
    #("additionalProperties", value.Bool(False)),
  ])
}

pub fn is_file_tool(name: String) -> Bool {
  list.any(tools(), fn(t) { t.name == name })
}

/// Run one file tool in `root`, the workspace (an absolute path).
pub fn call(root: String, name: String, args: Value) -> Result(String, String) {
  let text = fn(key) {
    case value.field(args, key) {
      Ok(value.String(s)) -> Ok(s)
      _ -> Error("give " <> key <> " as a string")
    }
  }
  use _ <- result.try(plain_folder(root))
  case name {
    "file_list" -> {
      use path <- result.try(text("path"))
      list_folder(root, path)
    }
    "file_read" -> {
      use path <- result.try(text("path"))
      read(root, path)
    }
    "file_write" -> {
      use path <- result.try(text("path"))
      use body <- result.try(text("text"))
      write(root, path, body)
    }
    _ -> Error("no file tool named " <> name)
  }
}

/// The parts of a relative path in the workspace. "." is the top.
fn parts(path: String) -> Result(List(String), String) {
  let trimmed = string.trim(path)
  case trimmed {
    "." | "" | "./" -> Ok([])
    _ -> {
      use <- guard(string.length(trimmed) <= 400, "the path is too long")
      use <- guard(
        !string.starts_with(trimmed, "/")
          && !string.contains(trimmed, "\\")
          && !string.contains(trimmed, "\u{0}"),
        "use a relative path in the workspace",
      )
      let ps =
        string.split(trimmed, "/")
        |> list.filter(fn(p) { p != "" && p != "." })
      use <- guard(
        !list.contains(ps, ".."),
        "a path in the workspace cannot have .. parts",
      )
      Ok(ps)
    }
  }
}

/// Every folder from the top down to `ps` must be a real folder, not a link.
/// With `make`, missing ones are made.
fn walk(root: String, ps: List(String), make: Bool) -> Result(String, String) {
  list.try_fold(ps, root, fn(at, p) {
    let next = at <> "/" <> p
    case simplifile.link_info(next) {
      Ok(info) ->
        case simplifile.file_info_type(info) {
          simplifile.Directory -> Ok(next)
          _ -> Error(p <> " is not a folder")
        }
      Error(_) if make ->
        simplifile.create_directory(next)
        |> result.replace(next)
        |> result.replace_error("cannot make the folder " <> p)
      Error(_) -> Error("there is no folder " <> p)
    }
  })
}

fn plain_folder(path: String) -> Result(Nil, String) {
  case simplifile.link_info(path) {
    Ok(info) ->
      case simplifile.file_info_type(info) {
        simplifile.Directory -> Ok(Nil)
        _ -> Error("the workspace is not a folder")
      }
    Error(_) -> Error("the workspace is missing")
  }
}

fn list_folder(root: String, path: String) -> Result(String, String) {
  use ps <- result.try(parts(path))
  use dir <- result.try(walk(root, ps, False))
  use names <- result.try(
    simplifile.read_directory(dir) |> result.replace_error("cannot list it"),
  )
  let names = list.sort(names, string.compare)
  let shown =
    list.take(names, max_entries)
    |> list.map(fn(n) {
      case simplifile.link_info(dir <> "/" <> n) {
        Ok(info) ->
          case simplifile.file_info_type(info) {
            simplifile.Directory -> n <> "/"
            simplifile.Symlink -> n <> " (link, not followed)"
            _ -> n
          }
        Error(_) -> n
      }
    })
  let more = list.length(names) - list.length(shown)
  Ok(
    string.join(shown, "\n")
    <> case more > 0 {
      True -> "\n(" <> int.to_string(more) <> " more)"
      False -> ""
    },
  )
}

fn split_last(ps: List(String)) -> Result(#(List(String), String), String) {
  case list.reverse(ps) {
    [] -> Error("give a file, not the top folder")
    [name, ..up] -> Ok(#(list.reverse(up), name))
  }
}

fn read(root: String, path: String) -> Result(String, String) {
  use ps <- result.try(parts(path))
  use #(up, name) <- result.try(split_last(ps))
  use dir <- result.try(walk(root, up, False))
  let file = dir <> "/" <> name
  use info <- result.try(
    simplifile.link_info(file)
    |> result.replace_error("there is no file " <> path),
  )
  use <- guard(info.nlinks <= 1, path <> " has other hard links; not read")
  use bits <- result.try(
    read_regular(file, max_read)
    |> result.map_error(fn(e) { path <> ": " <> e }),
  )
  bit_array.to_string(bits)
  |> result.replace_error(path <> " is not UTF-8 text")
}

fn write(root: String, path: String, text: String) -> Result(String, String) {
  use ps <- result.try(parts(path))
  use #(up, name) <- result.try(split_last(ps))
  let size = bit_array.byte_size(bit_array.from_string(text))
  use <- guard(size <= max_write, "the text is over 1 MiB")
  use dir <- result.try(walk(root, up, True))
  let file = dir <> "/" <> name
  use <- guard(
    case simplifile.link_info(file) {
      Ok(info) -> simplifile.file_info_type(info) == simplifile.File
      Error(_) -> True
    },
    path <> " is not a plain file",
  )
  let tmp =
    dir
    <> "/.golem-write-"
    <> { crypto.strong_random_bytes(6) |> bit_array.base16_encode }
  let written = {
    use _ <- result.try(simplifile.write(tmp, text))
    simplifile.rename(tmp, file)
  }
  let _ = simplifile.delete_file(tmp)
  written
  |> result.replace(
    "wrote " <> path <> " (" <> int.to_string(size) <> " bytes)",
  )
  |> result.replace_error("cannot write " <> path)
}

@external(erlang, "golem_file_ffi", "read_regular")
fn read_regular(path: String, max: Int) -> Result(BitArray, String)

fn guard(ok: Bool, error: String, next: fn() -> Result(a, String)) {
  case ok {
    True -> next()
    False -> Error(error)
  }
}
