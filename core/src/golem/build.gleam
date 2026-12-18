//// Build a plugin's `.wasm` from its source, with no network.
////
//// `build.rs` and proc macros run any code while they compile, so the build
//// is never trusted. The core writes every build file itself: the plugin's
//// `Cargo.toml` (only the allowed crates, no build script), the workspace,
//// and the cargo settings that take crates only from the vendored folder.
//// From the plugin it takes only `src/**/*.rs`. Then cargo runs:
////
//// - with an empty environment, and its own home and temporary folders;
//// - on macOS, in `sandbox-exec`: no network (loopback and Unix sockets too),
////   writes only in the build folder, no reads of `/Users`, `/private/tmp`
////   or `/private/var/folders` except the toolchain, the SDK copy and the
////   vendored crates, and no signals to processes outside the build.
////
//// The allowed crates are the SDK, `serde` and `serde_json`, with what they
//// need. They are vendored once, with the network, by `gleam run -- vendor`.

import gleam/bit_array
import gleam/crypto
import gleam/list
import gleam/result
import gleam/string
import golem/config
import golem/exec
import golem/repo
import simplifile

/// The crates a plugin may use, as `[dependencies]` lines. The SDK's line
/// is added with its path.
const allowed =
  "serde = { version = \"1\", features = [\"derive\"] }
serde_json = \"1\""

/// Build `<source>/src` as a plugin. Returns the module's bytes.
pub fn build(
  settings: config.Build,
  source: String,
) -> Result(BitArray, String) {
  use cargo <- result.try(find(settings.cargo))
  use sandbox <- result.try(sandbox(settings))
  let root = repo.absolute(settings.dir) <> "/" <> random()
  let ws = root <> "/ws"
  // Inside the workspace, or cargo looks for one above it.
  let sdk = ws <> "/sdk"
  let done = {
    use _ <- result.try(mkdir(ws <> "/plugin"))
    use _ <- result.try(mkdir(root <> "/tmp"))
    use _ <- result.try(mkdir(root <> "/home"))
    use _ <- result.try(copy_rs(source <> "/src", ws <> "/plugin/src"))
    use _ <- result.try(copy_rs(settings.sdk <> "/src", sdk <> "/src"))
    use _ <- result.try(write(
      sdk <> "/Cargo.toml",
      "[package]\nname = \"golem_sdk\"\nversion = \"0.1.0\"\nedition = \"2021\"\nbuild = false\n\n[dependencies]\n"
        <> allowed
        <> "\n",
    ))
    use _ <- result.try(write(
      ws <> "/Cargo.toml",
      "[workspace]\nresolver = \"2\"\nmembers = [\"plugin\", \"sdk\"]\n\n"
        <> "[profile.release]\npanic = \"abort\"\nopt-level = \"s\"\nlto = true\ncodegen-units = 1\n",
    ))
    use _ <- result.try(write(
      ws <> "/plugin/Cargo.toml",
      "[package]\nname = \"plugin\"\nversion = \"0.1.0\"\nedition = \"2021\"\n"
        <> "build = false\nautobins = false\nautoexamples = false\nautotests = false\nautobenches = false\n\n"
        <> "[lib]\npath = \"src/lib.rs\"\ncrate-type = [\"cdylib\"]\n\n"
        <> "[dependencies]\ngolem_sdk = { path = \""
        <> sdk
        <> "\" }\n"
        <> allowed
        <> "\n",
    ))
    let vendor = repo.absolute(settings.vendor)
    use _ <- result.try(case simplifile.is_directory(vendor <> "/serde") {
      Ok(True) -> Ok(Nil)
      _ ->
        Error(
          "the allowed crates are not vendored in "
          <> vendor
          <> "; run `gleam run -- vendor` once",
        )
    })
    let cargo_config = root <> "/cargo-settings.toml"
    use _ <- result.try(write(
      cargo_config,
      "[source.crates-io]\nreplace-with = \"vendored\"\n\n[source.vendored]\ndirectory = \""
        <> vendor
        <> "\"\n\n[net]\noffline = true\n",
    ))
    let env = [
      "PATH=" <> parent(cargo) <> ":/usr/bin:/bin",
      "HOME=" <> root <> "/home",
      "TMPDIR=" <> root <> "/tmp",
      "CARGO_HOME=" <> root <> "/home/cargo",
      "CARGO_TARGET_DIR=" <> ws <> "/target",
      "RUSTUP_HOME=" <> settings.rustup_home,
      "RUSTUP_TOOLCHAIN=" <> settings.toolchain,
    ]
    let cargo_args = [
      cargo,
      "build",
      "--release",
      "--offline",
      "--quiet",
      "--config",
      cargo_config,
      "--target",
      "wasm32-unknown-unknown",
      "--manifest-path",
      ws <> "/Cargo.toml",
    ]
    use argv <- result.try(case sandbox {
      True -> {
        let profile = root <> "/sandbox.sb"
        use _ <- result.try(write(
          profile,
          profile_text(root, settings.rustup_home, vendor, parent(cargo)),
        ))
        Ok(["/usr/bin/sandbox-exec", "-f", profile, ..cargo_args])
      }
      False -> Ok(cargo_args)
    })
    use output <- result.try(
      exec.run(
        list.flatten([["/usr/bin/env", "-i"], env, argv]),
        ws,
        [],
        settings.timeout_ms,
      )
      |> result.map_error(fn(e) { "the build " <> e }),
    )
    use _ <- result.try(case output {
      #(0, _) -> Ok(Nil)
      #(_, printed) ->
        Error("it does not compile" <> exec.last_lines(clean(printed, root)))
    })
    simplifile.read_bits(
      ws <> "/target/wasm32-unknown-unknown/release/plugin.wasm",
    )
    |> result.replace_error("the build made no plugin.wasm")
  }
  let _ = simplifile.delete(root)
  done
}

/// The build's own paths say nothing to the assistant.
fn clean(printed: String, root: String) -> String {
  printed
  |> string.replace(root <> "/ws/plugin/", "")
  |> string.replace(root <> "/", "")
}

fn sandbox(settings: config.Build) -> Result(Bool, String) {
  case settings.sandbox {
    "sandbox-exec" ->
      case simplifile.is_file("/usr/bin/sandbox-exec") {
        Ok(True) -> Ok(True)
        _ -> Error("build.sandbox is sandbox-exec, but this system has none")
      }
    "none" -> Ok(False)
    "" ->
      Error(
        "there is no build sandbox for this system; set build.sandbox (\"none\" builds without one)",
      )
    other -> Error("build.sandbox " <> other <> " is not known")
  }
}

/// The macOS sandbox profile. Later rules win over earlier ones.
fn profile_text(
  root: String,
  rustup_home: String,
  vendor: String,
  cargo_dir: String,
) -> String {
  let parents =
    ancestors(rustup_home)
    |> list.map(fn(p) { "(literal \"" <> p <> "\")" })
    |> string.join(" ")
  "(version 1)
(allow default)
(deny network*)
(deny file-write*)
(allow file-write* (subpath \"" <> root <> "/ws\") (subpath \"" <> root <> "/tmp\") (subpath \"" <> root <> "/home\") (literal \"/dev/null\"))
(deny file-read* (subpath \"/Users\") (subpath \"/private/tmp\") (subpath \"/private/var/folders\") (subpath \"/nix/var\") (subpath \"/Volumes\"))
(allow file-read* (subpath \"" <> rustup_home <> "\") (subpath \"" <> cargo_dir <> "\") (subpath \"" <> root <> "\") (subpath \"" <> vendor <> "\") " <> parents <> ")
(allow file-read-metadata)
(deny signal (target others))
(deny process-info* (target others))
"
}

/// `/a/b/c` gives `/a` and `/a/b`.
fn ancestors(path: String) -> List(String) {
  let parts = string.split(path, "/") |> list.filter(fn(p) { p != "" })
  let #(_, found) =
    list.fold(list.take(parts, list.length(parts) - 1), #("", []), fn(acc, p) {
      let here = acc.0 <> "/" <> p
      #(here, [here, ..acc.1])
    })
  list.reverse(found)
}

/// Copy the `.rs` files of a folder tree, refusing links.
fn copy_rs(from: String, to: String) -> Result(Nil, String) {
  use names <- result.try(
    simplifile.read_directory(from)
    |> result.replace_error("cannot read " <> from),
  )
  use _ <- result.try(mkdir(to))
  list.try_each(names, fn(name) {
    let path = from <> "/" <> name
    case simplifile.is_symlink(path), simplifile.is_directory(path) {
      Ok(True), _ -> Error(name <> " is a link")
      _, Ok(True) -> copy_rs(path, to <> "/" <> name)
      _, _ ->
        case string.ends_with(name, ".rs") {
          True ->
            simplifile.copy_file(path, to <> "/" <> name)
            |> result.replace_error("cannot copy " <> name)
          False -> Ok(Nil)
        }
    }
  })
}

@external(erlang, "golem_port_ffi", "find_executable")
fn find_executable(name: String) -> Result(String, Nil)

fn find(program: String) -> Result(String, String) {
  find_executable(program)
  |> result.replace_error("cannot find " <> program)
}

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

fn random() -> String {
  crypto.strong_random_bytes(8) |> bit_array.base16_encode |> string.lowercase
}

/// A copy of the SDK's source, for a run to read.
pub fn copy_sdk(settings: config.Build, to: String) -> Result(Nil, String) {
  let _ = simplifile.delete(to)
  copy_rs(settings.sdk <> "/src", to <> "/src")
}

/// Vendor the allowed crates into `settings.vendor`. This uses the network,
/// so it runs once, by the user, outside the sandbox.
pub fn vendor(settings: config.Build) -> Result(String, String) {
  use cargo <- result.try(find(settings.cargo))
  let root = repo.absolute(settings.dir) <> "/vendor-" <> random()
  let done = {
    use _ <- result.try(mkdir(root <> "/plugin/src"))
    use _ <- result.try(copy_rs(settings.sdk <> "/src", root <> "/sdk/src"))
    use _ <- result.try(write(
      root <> "/sdk/Cargo.toml",
      "[package]\nname = \"golem_sdk\"\nversion = \"0.1.0\"\nedition = \"2021\"\n\n[dependencies]\n"
        <> allowed
        <> "\n",
    ))
    use _ <- result.try(write(root <> "/plugin/src/lib.rs", ""))
    use _ <- result.try(write(
      root <> "/plugin/Cargo.toml",
      "[package]\nname = \"plugin\"\nversion = \"0.1.0\"\nedition = \"2021\"\n\n[dependencies]\ngolem_sdk = { path = \"../sdk\" }\n"
        <> allowed
        <> "\n",
    ))
    use _ <- result.try(write(
      root <> "/Cargo.toml",
      "[workspace]\nresolver = \"2\"\nmembers = [\"plugin\"]\n",
    ))
    exec.ok(
      [cargo, "vendor", "--quiet", repo.absolute(settings.vendor)],
      root,
      [
        #("RUSTUP_HOME", settings.rustup_home),
        #("RUSTUP_TOOLCHAIN", settings.toolchain),
      ],
      600_000,
    )
  }
  let _ = simplifile.delete(root)
  done |> result.replace(repo.absolute(settings.vendor))
}
