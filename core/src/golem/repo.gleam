//// The plugin repo: a bare git repo that the core owns. Each plugin is a
//// folder in it (`<name>/golem.toml`, `src/`, `tests/`). `main` holds the
//// versions that are loaded; each proposal is a commit under
//// `refs/proposals/<id>`.
////
//// The core never runs git inside a folder that a run can write to. It copies
//// the plugin's files out of the run's folder (no links, only known kinds of
//// file), and commits them in a clone of its own.

import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import golem/exec
import simplifile

const timeout_ms = 60_000

/// The user's git settings (signing, hooks, templates) stay out.
fn env() -> List(#(String, String)) {
  [
    #("GIT_CONFIG_NOSYSTEM", "1"),
    #("GIT_CONFIG_GLOBAL", "/dev/null"),
    #("GIT_TERMINAL_PROMPT", "0"),
  ]
}

fn git(args: List(String), cwd: String) -> Result(String, String) {
  exec.ok(
    [
      "git",
      "-c",
      "user.name=Golem",
      "-c",
      "user.email=golem@localhost",
      // No hooks, even in a repo that someone else could write to.
      "-c",
      "core.hooksPath=/dev/null",
      ..args
    ],
    cwd,
    env(),
    timeout_ms,
  )
}

/// Make the repo if it is not there, with these plugin folders in its first
/// commit. `scratch` is a folder for the core's own clones.
pub fn init(
  repo: String,
  seeds: List(#(String, String)),
  scratch: String,
) -> Result(Nil, String) {
  case simplifile.is_file(repo <> "/HEAD") {
    Ok(True) -> Ok(Nil)
    _ -> {
      use _ <- result.try(mkdir(repo))
      use _ <- result.try(git(["init", "-q", "--bare", "-b", "main", repo], "/"))
      use dir <- result.try(clone_to(repo, scratch))
      let done = {
        use _ <- result.try(
          list.try_each(seeds, fn(seed) {
            take(seed.1, dir <> "/" <> seed.0) |> result.replace(Nil)
          }),
        )
        use _ <- result.try(write(
          dir <> "/README.md",
          "# Golem plugins\n\nEach folder is one plugin. Golem loads a change only after the user approves it.\n",
        ))
        use _ <- result.try(git(["add", "-A"], dir))
        use _ <- result.try(git(
          ["commit", "-q", "-m", "Start the plugin repo"],
          dir,
        ))
        git(["push", "-q", "origin", "HEAD:refs/heads/main"], dir)
      }
      let _ = simplifile.delete(dir)
      done |> result.replace(Nil)
    }
  }
}

/// The plugin folders on `main`, each with its git tree id.
pub fn trees(repo: String) -> Result(List(#(String, String)), String) {
  use out <- result.try(git(
    ["--git-dir", absolute(repo), "ls-tree", "refs/heads/main"],
    "/",
  ))
  string.split(out, "\n")
  |> list.filter_map(fn(line) {
    case string.split_once(line, "\t") {
      Ok(#(meta, name)) ->
        case string.split(meta, " ") {
          [_, "tree", tree] -> Ok(#(name, tree))
          _ -> Error(Nil)
        }
      Error(Nil) -> Error(Nil)
    }
  })
  |> Ok
}

/// Put the plugin folders of a run's copy in line with `main`. A run gets a
/// plain copy of the files (no git: the run must not be able to make the
/// core's git run anything). `known` is what was put there before, as
/// `#(plugin, tree)`: a folder whose plugin changed on `main` since is
/// replaced, and a run's unproposed edits to it go (they were on a version
/// that is gone). Returns what is there now.
///
/// Files are made in `scratch`, the core's own folder, then moved in, so
/// nothing is written through a link the run put there.
pub fn refresh(
  repo: String,
  dest: String,
  known: List(#(String, String)),
  scratch: String,
) -> Result(List(#(String, String)), String) {
  use now <- result.try(trees(repo))
  use _ <- result.try(case simplifile.is_symlink(dest) {
    Ok(True) -> Error(dest <> " is a link")
    _ -> mkdir(dest)
  })
  list.try_map(now, fn(pair) {
    let #(plugin, tree) = pair
    let target = dest <> "/" <> plugin
    let there = case simplifile.is_symlink(target) {
      Ok(True) -> True
      _ -> simplifile.is_directory(target) == Ok(True)
    }
    case list.key_find(known, plugin), there {
      Ok(old), True if old == tree -> Ok(pair)
      // A folder the run made itself, for a plugin that is new on main:
      // keep it this turn, but with no tree, so it cannot be proposed over
      // main's version; the next refresh replaces it.
      Error(Nil), True -> Ok(#(plugin, ""))
      _, _ -> {
        use _ <- result.try(export(repo, plugin, target, scratch))
        Ok(pair)
      }
    }
  })
}

fn export(
  repo: String,
  plugin: String,
  target: String,
  scratch: String,
) -> Result(Nil, String) {
  let dir = absolute(scratch) <> "/export-" <> random()
  use _ <- result.try(mkdir(dir))
  let done = {
    use _ <- result.try(git(
      [
        "--git-dir",
        absolute(repo),
        "archive",
        "-o",
        dir <> "/x.tar",
        "refs/heads/main",
        "--",
        plugin,
      ],
      "/",
    ))
    use _ <- result.try(tool(["tar", "-xf", dir <> "/x.tar", "-C", dir]))
    // rm and mv act on a link itself, never on what it points to.
    use _ <- result.try(tool(["rm", "-rf", "--", target]))
    use _ <- result.try(move(dir <> "/" <> plugin, target))
    Ok(Nil)
  }
  let _ = simplifile.delete(dir)
  done
}

/// Put a file the core wrote into a run's folder: written under a new
/// random name next to `target`, then renamed over it. rename(2) replaces a
/// link at `target` itself (`mv` would move into a folder it points to).
pub fn place(target: String, text: String) -> Result(Nil, String) {
  let tmp = parent(target) <> "/.golem-" <> random()
  use _ <- result.try(write(tmp, text))
  simplifile.rename(tmp, target)
  |> result.map_error(fn(_) {
    let _ = simplifile.delete(tmp)
    "cannot put " <> target
  })
}

/// Move a folder from the core's own folder to `target`, where nothing is:
/// rename(2) when on the same disk, else `mv` (checked right before).
fn move(from: String, target: String) -> Result(Nil, String) {
  case simplifile.rename(from, target) {
    Ok(Nil) -> Ok(Nil)
    Error(_) ->
      case simplifile.is_symlink(target), simplifile.is_directory(target) {
        Ok(False), Ok(False) -> tool(["mv", "--", from, target])
        _, _ -> Error(target <> " appeared while it was being made")
      }
  }
}

/// Move a folder the core made into a run's folder, if nothing is there.
pub fn place_folder(from: String, target: String) -> Result(Nil, String) {
  case simplifile.is_symlink(target), simplifile.is_directory(target) {
    Ok(False), Ok(True) -> {
      let _ = simplifile.delete(from)
      Ok(Nil)
    }
    _, _ -> {
      use _ <- result.try(tool(["rm", "-rf", "--", target]))
      move(from, target)
    }
  }
}

fn tool(argv: List(String)) -> Result(Nil, String) {
  exec.ok(argv, "/", [], timeout_ms) |> result.replace(Nil)
}

/// Whether `<plugin>/` on `main` is still the tree a run's copy has.
pub fn current(repo: String, plugin: String, tree: String) -> Bool {
  case trees(repo) {
    Ok(now) -> list.key_find(now, plugin) == Ok(tree)
    Error(_) -> False
  }
}

/// Commit the plugin folder `from` as `<plugin>/` on top of `main`, under
/// `refs/proposals/<id>`. Returns the commit and a clone that has it; the
/// caller builds from `<clone>/<plugin>` and deletes the clone.
pub fn propose(
  repo: String,
  plugin: String,
  from: String,
  id: Int,
  message: String,
  scratch: String,
) -> Result(#(String, String), String) {
  use dir <- result.try(clone_to(repo, scratch))
  let done = {
    let folder = dir <> "/" <> plugin
    let _ = simplifile.delete(folder)
    use _ <- result.try(take(from, folder))
    use _ <- result.try(git(["add", "-A", "--", plugin], dir))
    use status <- result.try(git(["status", "--porcelain"], dir))
    use _ <- result.try(case string.trim(status) {
      "" ->
        Error("nothing changed in " <> plugin <> "/ since the loaded version")
      _ -> Ok(Nil)
    })
    use _ <- result.try(git(["commit", "-q", "-m", message], dir))
    use sha <- result.try(git(["rev-parse", "HEAD"], dir))
    use _ <- result.try(git(
      ["push", "-q", "origin", "HEAD:refs/proposals/" <> int.to_string(id)],
      dir,
    ))
    Ok(#(string.trim(sha), dir))
  }
  case done {
    Ok(_) -> done
    Error(_) -> {
      let _ = simplifile.delete(dir)
      done
    }
  }
}

/// Put `<plugin>/` as it is in `commit` on `main`. With `merge`, the new
/// commit on `main` has `commit` as its second parent (an approved
/// proposal); otherwise it is a plain commit (a rollback).
pub fn set_folder(
  repo: String,
  plugin: String,
  commit: String,
  merge: Bool,
  message: String,
  scratch: String,
) -> Result(String, String) {
  use dir <- result.try(clone_to(repo, scratch))
  let done = {
    use _ <- result.try(git(
      ["fetch", "-q", "origin", "+refs/proposals/*:refs/proposals/*"],
      dir,
    ))
    use _ <- result.try(case merge {
      True ->
        git(
          ["merge", "-q", "--no-ff", "--no-commit", "-s", "ours", commit],
          dir,
        )
      False -> Ok("")
    })
    use _ <- result.try(git(
      ["rm", "-r", "-q", "--ignore-unmatch", "--", plugin],
      dir,
    ))
    use _ <- result.try(git(["checkout", commit, "--", plugin], dir))
    use _ <- result.try(git(
      ["commit", "-q", "--allow-empty", "-m", message],
      dir,
    ))
    use sha <- result.try(git(["rev-parse", "HEAD"], dir))
    use _ <- result.try(git(
      ["push", "-q", "origin", "HEAD:refs/heads/main"],
      dir,
    ))
    Ok(string.trim(sha))
  }
  let _ = simplifile.delete(dir)
  done
}

/// Take `<plugin>/` off `main` (a new plugin that failed its trial).
pub fn remove_folder(
  repo: String,
  plugin: String,
  message: String,
  scratch: String,
) -> Result(String, String) {
  use dir <- result.try(clone_to(repo, scratch))
  let done = {
    use _ <- result.try(git(
      ["rm", "-r", "-q", "--ignore-unmatch", "--", plugin],
      dir,
    ))
    use _ <- result.try(git(
      ["commit", "-q", "--allow-empty", "-m", message],
      dir,
    ))
    use sha <- result.try(git(["rev-parse", "HEAD"], dir))
    use _ <- result.try(git(
      ["push", "-q", "origin", "HEAD:refs/heads/main"],
      dir,
    ))
    Ok(string.trim(sha))
  }
  let _ = simplifile.delete(dir)
  done
}

fn clone_to(repo: String, scratch: String) -> Result(String, String) {
  let dir = absolute(scratch) <> "/repo-" <> random()
  use _ <- result.try(mkdir(absolute(scratch)))
  git(["clone", "-q", "--no-hardlinks", absolute(repo), dir], "/")
  |> result.replace(dir)
}

// ------------------------------------------------------------ plugin files

const max_files = 200

const max_bytes = 1_048_576

/// Copy a plugin folder: `golem.toml`, `Cargo.toml`, `README.md`,
/// `src/**/*.rs` and `tests/*.json`. A link, or any other file, is an error;
/// `target/` is skipped. Returns the files copied.
pub fn take(from: String, to: String) -> Result(List(String), String) {
  use files <- result.try(walk(from, "", []))
  use _ <- result.try(case list.length(files) > max_files {
    True -> Error("more than " <> int.to_string(max_files) <> " files")
    False -> Ok(Nil)
  })
  use _ <- result.try(case list.contains(files, "golem.toml") {
    True -> Ok(Nil)
    False -> Error("there is no golem.toml in " <> from)
  })
  use _ <- result.try(case list.contains(files, "src/lib.rs") {
    True -> Ok(Nil)
    False -> Error("there is no src/lib.rs in " <> from)
  })
  // Each file is read with a limit, so the total stays under it too.
  use #(texts, _) <- result.try(
    list.try_fold(files, #([], max_bytes), fn(acc, file) {
      let #(texts, left) = acc
      use bytes <- result.try(
        read_regular(from <> "/" <> file, left)
        |> result.map_error(fn(e) {
          case e {
            "too big" -> "the files are more than 1 MiB"
            _ -> "cannot read " <> file <> ": " <> e
          }
        }),
      )
      use text <- result.try(
        bit_array.to_string(bytes)
        |> result.replace_error(file <> " is not UTF-8 text"),
      )
      Ok(#([#(file, text), ..texts], left - bit_array.byte_size(bytes)))
    }),
  )
  let texts = list.reverse(texts)
  use _ <- result.try(
    list.try_each(texts, fn(pair) {
      let path = to <> "/" <> pair.0
      use _ <- result.try(mkdir(parent(path)))
      write(path, pair.1)
    }),
  )
  Ok(files)
}

fn walk(
  root: String,
  rel: String,
  acc: List(String),
) -> Result(List(String), String) {
  let dir = case rel {
    "" -> root
    _ -> root <> "/" <> rel
  }
  use names <- result.try(
    simplifile.read_directory(dir)
    |> result.replace_error("cannot read the folder " <> dir),
  )
  list.sort(names, string.compare)
  |> list.try_fold(acc, fn(acc, name) {
    let path = case rel {
      "" -> name
      _ -> rel <> "/" <> name
    }
    let full = root <> "/" <> path
    case simplifile.is_symlink(full) {
      Ok(True) -> Error(path <> " is a link; links are not allowed")
      Error(_) -> Error("cannot read " <> path)
      Ok(False) ->
        case simplifile.is_directory(full) {
          Ok(True) ->
            case path {
              "target" | ".git" -> Ok(acc)
              "src" | "tests" -> walk(root, path, acc)
              _ ->
                case string.starts_with(path, "src/") {
                  True -> walk(root, path, acc)
                  False -> Error(path <> "/ is not allowed in a plugin folder")
                }
            }
          _ ->
            case allowed_file(path) {
              True -> Ok([path, ..acc])
              False ->
                case name {
                  ".DS_Store" | "Cargo.lock" -> Ok(acc)
                  _ ->
                    Error(
                      path
                      <> " is not allowed: a plugin folder has golem.toml, Cargo.toml, README.md, src/**/*.rs and tests/*.json",
                    )
                }
            }
        }
    }
  })
  |> result.map(list.sort(_, string.compare))
}

fn allowed_file(path: String) -> Bool {
  case path {
    "golem.toml" | "Cargo.toml" | "README.md" -> True
    _ ->
      { string.starts_with(path, "src/") && string.ends_with(path, ".rs") }
      || {
        string.starts_with(path, "tests/")
        && string.ends_with(path, ".json")
        && !string.contains(string.drop_start(path, 6), "/")
      }
  }
}

// ----------------------------------------------------------------- helpers

@external(erlang, "golem_file_ffi", "read_regular")
fn read_regular(path: String, max: Int) -> Result(BitArray, String)

fn mkdir(path: String) -> Result(Nil, String) {
  simplifile.create_directory_all(path)
  |> result.replace_error("cannot make the folder " <> path)
}

fn write(path: String, text: String) -> Result(Nil, String) {
  simplifile.write(path, text)
  |> result.replace_error("cannot write " <> path)
}

fn parent(path: String) -> String {
  case string.split(path, "/") |> list.reverse {
    [_, ..rest] -> list.reverse(rest) |> string.join("/")
    [] -> path
  }
}

pub fn absolute(path: String) -> String {
  case string.starts_with(path, "/"), simplifile.current_directory() {
    False, Ok(here) -> here <> "/" <> path
    _, _ -> path
  }
}

fn random() -> String {
  crypto.strong_random_bytes(8) |> bit_array.base16_encode |> string.lowercase
}
