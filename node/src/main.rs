//! Golem's node. It runs on the user's machine, as the OS user that the
//! NixOS or nix-darwin module made for it, and connects to the core over a
//! WebSocket with the token from its token file.
//!
//! The core asks it to run a session: a folder, a prompt, an instruction
//! and a backend session to start or resume. The node decides everything
//! else from its own config, which the core cannot change: which program
//! runs, with which tools and permission mode, and which folders it may run
//! in. It sends back every line the program prints, and the end.
//!
//! When the connection drops or goes quiet, or the node is told to quit
//! (SIGTERM, SIGINT, SIGHUP), every run is stopped with its process group:
//! a run nobody watches does not go on with the machine's credentials.
//! With a `runner` and a `kill_command` (the Nix modules set both), the
//! sessions run as their own OS user, and a stop also stops every program
//! of that user, so what left its group goes too; what a node killed with
//! SIGKILL left is stopped when it starts again. Without them, a process
//! that left its group is not stopped.
//!
//! Usage: `golem-node --config node.toml`.

use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, SyncSender};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};
use tungstenite::client::IntoClientRequest;
use tungstenite::stream::MaybeTlsStream;
use tungstenite::{Message, WebSocket};

// ----------------------------------------------------------------- config

#[derive(Deserialize, Debug, Clone)]
#[serde(deny_unknown_fields)]
struct Config {
    /// The machine's name, as the core knows it. Only for the logs: the
    /// core knows the node by its token.
    name: String,
    /// The core's address: `wss://host/node`. `ws://` only to a loopback
    /// address.
    core: String,
    token_file: PathBuf,
    /// The folders sessions may run in (and below).
    folders: Vec<PathBuf>,
    #[serde(default = "default_max_runs")]
    max_runs: usize,
    /// Put in front of the program, to run the sessions as another OS user
    /// than the node: `["sudo", "-n", "-u", "golem-session", "--"]`. Then
    /// a session cannot read the node's token or stop the node.
    #[serde(default)]
    runner: Vec<String>,
    /// With a runner, the node cannot signal the sessions itself. This
    /// program (the Nix modules run it as root through sudo, so sessions
    /// cannot signal it either) is called with `group <pgid>` (stop a run
    /// and its group) or `all` (stop every session program).
    #[serde(default)]
    kill_command: Vec<String>,
    claude: Claude,
}

#[derive(Deserialize, Debug, Clone)]
#[serde(deny_unknown_fields)]
struct Claude {
    #[serde(default = "default_claude")]
    command: String,
    #[serde(default = "default_mode")]
    permission_mode: String,
    #[serde(default = "default_tools")]
    tools: Vec<String>,
    #[serde(default)]
    model: String,
}

fn default_max_runs() -> usize {
    4
}
fn default_claude() -> String {
    "claude".into()
}
// The OS user and its folders are the limit: inside them the session has
// a shell, as the spec says.
fn default_mode() -> String {
    "bypassPermissions".into()
}
fn default_tools() -> Vec<String> {
    ["Read", "Write", "Edit", "Glob", "Grep", "Bash"]
        .iter()
        .map(|s| s.to_string())
        .collect()
}

fn load(path: &Path) -> Result<Config, String> {
    let text = std::fs::read_to_string(path)
        .map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    let config: Config = toml::from_str(&text).map_err(|e| format!("{}: {e}", path.display()))?;
    if config.folders.is_empty() {
        return Err("folders is empty: give the folders sessions may run in".into());
    }
    insecure_ok(&config.core)?;
    if !config.runner.is_empty() && config.kill_command.is_empty() {
        return Err("runner needs kill_command: the node must be able to stop the sessions".into());
    }
    if let Some(home) = std::env::var_os("HOME") {
        home_outside(&config.folders, Path::new(&home))?;
    }
    Ok(config)
}

/// The node's home holds its Claude login and settings: a session that could
/// write there could change every later session. No folder may hold it.
fn home_outside(folders: &[PathBuf], home: &Path) -> Result<(), String> {
    let home = home.canonicalize().unwrap_or_else(|_| home.to_path_buf());
    for folder in folders {
        let folder = folder.canonicalize().unwrap_or_else(|_| folder.clone());
        if home.starts_with(&folder) {
            return Err(format!(
                "folders: {} holds the node's home {}",
                folder.display(),
                home.display()
            ));
        }
    }
    Ok(())
}

/// The token crosses the network: only over TLS, unless the core is on this
/// machine.
fn insecure_ok(core: &str) -> Result<(), String> {
    let url = url::Url::parse(core).map_err(|e| format!("core: {e}"))?;
    match url.scheme() {
        "wss" => Ok(()),
        "ws" => match url.host_str() {
            Some("127.0.0.1") | Some("localhost") | Some("[::1]") | Some("::1") => Ok(()),
            _ => Err("core: use wss:// (ws:// only to a loopback address)".into()),
        },
        other => Err(format!("core: {other}:// is not a WebSocket address")),
    }
}

fn read_token(path: &Path) -> Result<String, String> {
    let token = std::fs::read_to_string(path)
        .map_err(|e| format!("cannot read the token file {}: {e}", path.display()))?;
    let token = token.trim().to_string();
    if token.len() < 32 {
        return Err(format!("{}: the token is too short", path.display()));
    }
    Ok(token)
}

// --------------------------------------------------------------- protocol

#[derive(Deserialize, Debug)]
#[serde(tag = "type", rename_all = "lowercase")]
enum FromCore {
    Start(Job),
    Stop { run: String },
}

/// One run the core asks for.
#[derive(Deserialize, Debug)]
struct Job {
    run: String,
    folder: String,
    system: String,
    prompt: String,
    session: String,
    resume: bool,
}

#[derive(Serialize, Debug)]
#[serde(tag = "type", rename_all = "lowercase")]
enum ToCore {
    Hello {
        name: String,
        folders: Vec<String>,
        backends: Vec<String>,
        version: String,
    },
    Line {
        run: String,
        line: String,
    },
    Ended {
        run: String,
        code: Option<i32>,
        error: Option<String>,
    },
    /// "I am here", so the core notices a connection that went quiet.
    Beat,
}

// ----------------------------------------------------------------- folders

/// The folder, if it is one of the allowed folders or below one. Both are
/// resolved first (`..`, symlinks), and compared by path components, so
/// `/home/a/code2` is not below `/home/a/code`.
fn allowed(folders: &[PathBuf], wanted: &str) -> Result<PathBuf, String> {
    let wanted = Path::new(wanted);
    if !wanted.is_absolute() {
        return Err("the folder must be an absolute path".into());
    }
    let real = wanted
        .canonicalize()
        .map_err(|e| format!("{}: {e}", wanted.display()))?;
    if !real.is_dir() {
        return Err(format!("{} is not a folder", real.display()));
    }
    for folder in folders {
        if let Ok(base) = folder.canonicalize() {
            if real.starts_with(&base) {
                return Ok(real);
            }
        }
    }
    Err(format!(
        "{} is not in this node's folders",
        wanted.display()
    ))
}

// -------------------------------------------------------------------- runs

/// The program for one run: built here, from the node's config only.
fn argv(c: &Claude, system: &str, session: &str, resume: bool) -> Vec<String> {
    let mut a: Vec<String> = vec![
        "-p".into(),
        "--output-format".into(),
        "stream-json".into(),
        "--verbose".into(),
        // No MCP servers, and no settings from the node's home: a session
        // that wrote hooks there must not reach the next one.
        "--strict-mcp-config".into(),
        "--setting-sources".into(),
        "project,local".into(),
        "--permission-mode".into(),
        c.permission_mode.clone(),
        "--tools".into(),
        c.tools.join(","),
    ];
    if !system.is_empty() {
        // One argument, so no text from the core can read as a flag.
        a.push(format!("--append-system-prompt={system}"));
    }
    a.push(if resume { "--resume" } else { "--session-id" }.into());
    a.push(session.into());
    if !c.model.is_empty() {
        a.push("--model".into());
        a.push(c.model.clone());
    }
    a
}

/// A session id is a UUID that the core made.
fn valid_session(id: &str) -> bool {
    id.len() == 36 && id.chars().all(|c| c.is_ascii_hexdigit() || c == '-')
}

type Runs = Arc<Mutex<HashMap<String, Child>>>;

/// Set when the node is told to quit: no run starts after it.
static QUITTING: AtomicBool = AtomicBool::new(false);

/// The runs, even if a thread panicked while it held them: stopping them
/// must still work.
fn lock(runs: &Runs) -> MutexGuard<'_, HashMap<String, Child>> {
    runs.lock().unwrap_or_else(|e| e.into_inner())
}
type Out = SyncSender<ToCore>;

/// The longest line kept from a run; the rest of a longer line is dropped.
const MAX_LINE: usize = 1 << 20;
/// How long the end of a run waits for its last output.
const DRAIN: Duration = Duration::from_secs(2);

fn start(config: &Config, runs: &Runs, out: &Out, job: Job) -> Result<(), String> {
    let Job {
        run,
        folder,
        system,
        prompt,
        session,
        resume,
    } = job;
    let (folder, system, prompt, session) = (&folder, &system, &prompt, &session);
    {
        let runs = lock(runs);
        if QUITTING.load(Ordering::SeqCst) {
            return Err("this node is stopping".into());
        }
        if runs.len() >= config.max_runs {
            return Err(format!(
                "this node runs {} sessions at most",
                config.max_runs
            ));
        }
        if runs.contains_key(&run) {
            return Err("this run is going already".into());
        }
    }
    if !valid_session(session) {
        return Err("not a session id".into());
    }
    let folder = allowed(&config.folders, folder)?;
    let args = argv(&config.claude, system, session, resume);
    let mut cmd = match config.runner.split_first() {
        None => Command::new(&config.claude.command),
        Some((program, rest)) => {
            let mut c = Command::new(program);
            c.args(rest).arg(&config.claude.command);
            c
        }
    };
    cmd.args(args)
        .current_dir(&folder)
        // No memory kept across folders. (Through sudo, which resets the
        // environment, the session wrapper sets this instead.)
        .env("CLAUDE_CODE_DISABLE_AUTO_MEMORY", "1")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        // Its own process group, so a stop stops what it started too.
        cmd.process_group(0);
    }
    let mut child = cmd
        .spawn()
        .map_err(|e| format!("cannot start {}: {e}", config.claude.command))?;
    let mut stdin = child.stdin.take().unwrap();
    let stdout = child.stdout.take().unwrap();
    let stderr = child.stderr.take().unwrap();
    let prompt = prompt.to_string();
    thread::spawn(move || {
        let _ = stdin.write_all(prompt.as_bytes());
    });
    // The end of what it printed on stderr, for a run that fails.
    let (stderr_done, stderr_tail) = mpsc::channel();
    thread::spawn(move || {
        let _ = stderr_done.send(read_tail(stderr, 8000));
    });
    let (stdout_done, stdout_end) = mpsc::channel::<()>();
    // True while the reader waits on the pipe (not on the core).
    let waiting = Arc::new(AtomicBool::new(false));
    // Set at the end: what still comes (from a process that left the group
    // and holds the pipe) is dropped, not sent.
    let ended = Arc::new(AtomicBool::new(false));
    {
        let out = out.clone();
        let run = run.clone();
        let waiting = waiting.clone();
        let ended = ended.clone();
        thread::spawn(move || {
            read_lines(stdout, &waiting, |line| {
                if ended.load(Ordering::SeqCst) {
                    return;
                }
                let _ = out.send(ToCore::Line {
                    run: run.clone(),
                    line,
                });
            });
            let _ = stdout_done.send(());
        });
    }
    {
        // Checked again under the lock: a quit that came while it started
        // either sees this run or is seen here.
        let mut going = lock(runs);
        if !QUITTING.load(Ordering::SeqCst) {
            going.insert(run.clone(), child);
        } else {
            drop(going);
            kill_group(child.id());
            let _ = child.kill();
            kill_command(&["group".to_string(), child.id().to_string()]);
            let _ = child.wait();
            return Err("this node is stopping".into());
        }
    }
    let runs = runs.clone();
    let out = out.clone();
    thread::spawn(move || {
        let code = loop {
            let status = {
                let mut runs = lock(&runs);
                match runs.get_mut(&run) {
                    None => break None,
                    Some(child) => match child.try_wait() {
                        Ok(None) => None,
                        // Ended: what it left in its group goes too, at once.
                        // Its id stays the group's while the group has
                        // members, and the lock keeps a stop from using it
                        // after this.
                        done => {
                            let pid = child.id();
                            kill_group(pid);
                            runs.remove(&run);
                            Some((pid, done.ok().flatten()))
                        }
                    },
                }
            };
            match status {
                Some((pid, status)) => {
                    // Outside the lock: the kill command may be slow.
                    kill_command(&["group".to_string(), pid.to_string()]);
                    break status.map(|s| s.code());
                }
                None => thread::sleep(Duration::from_millis(100)),
            }
        };
        // The last lines, before the end. A process that left the group may
        // hold the pipe open: once the reader has waited on the pipe alone
        // for a while, the end does not wait for it. Lines that wait for
        // the core are waited for.
        let mut quiet = Duration::ZERO;
        let step = Duration::from_millis(50);
        while quiet < DRAIN {
            match stdout_end.recv_timeout(step) {
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    if waiting.load(Ordering::SeqCst) {
                        quiet += step;
                    } else {
                        quiet = Duration::ZERO;
                    }
                }
                _ => break,
            }
        }
        ended.store(true, Ordering::SeqCst);
        let printed = stderr_tail.recv_timeout(DRAIN).unwrap_or_default();
        let (code, error) = match code {
            Some(code) => (code, None),
            None => (None, Some("the run was stopped".to_string())),
        };
        let error = match (code, error) {
            (Some(0), e) => e,
            (_, Some(e)) => Some(e),
            (_, None) if printed.is_empty() => None,
            (_, None) => Some(printed),
        };
        let _ = out.send(ToCore::Ended { run, code, error });
    });
    Ok(())
}

/// Each line, as text (bytes that are not UTF-8 are replaced), at most
/// `MAX_LINE` bytes of it. It reads to the end whatever comes, so the program
/// never waits on a full pipe.
fn read_lines(from: impl Read, waiting: &AtomicBool, mut each: impl FnMut(String)) {
    let mut reader = BufReader::new(from);
    let mut line = Vec::new();
    let mut too_long = false;
    loop {
        waiting.store(true, Ordering::SeqCst);
        let filled = reader.fill_buf();
        waiting.store(false, Ordering::SeqCst);
        let (used, end) = match filled {
            Ok([]) | Err(_) => break,
            Ok(buf) => match buf.iter().position(|b| *b == b'\n') {
                Some(i) => {
                    let room = MAX_LINE.saturating_sub(line.len());
                    if i > room {
                        too_long = true;
                    }
                    line.extend_from_slice(&buf[..i.min(room)]);
                    (i + 1, true)
                }
                None => {
                    let room = MAX_LINE.saturating_sub(line.len());
                    if buf.len() > room {
                        too_long = true;
                    }
                    line.extend_from_slice(&buf[..buf.len().min(room)]);
                    (buf.len(), false)
                }
            },
        };
        reader.consume(used);
        if end {
            if !too_long {
                let text = String::from_utf8_lossy(&line);
                if !text.trim().is_empty() {
                    each(text.into_owned());
                }
            }
            line.clear();
            too_long = false;
        }
    }
    // The last line, if the stream ended without a new line.
    let text = String::from_utf8_lossy(&line);
    if !too_long && !text.trim().is_empty() {
        each(text.into_owned());
    }
}

/// The last `n` bytes of a stream, as text, read to its end.
fn read_tail(mut from: impl Read, n: usize) -> String {
    let mut kept: Vec<u8> = Vec::new();
    let mut buf = [0u8; 4096];
    loop {
        match from.read(&mut buf) {
            Ok(0) | Err(_) => break,
            Ok(got) => {
                kept.extend_from_slice(&buf[..got]);
                if kept.len() > 2 * n {
                    kept.drain(..kept.len() - n);
                }
            }
        }
    }
    let start = kept.len().saturating_sub(n);
    tail(&String::from_utf8_lossy(&kept[start..]), 2000)
}

fn tail(text: &str, n: usize) -> String {
    let chars: Vec<char> = text.chars().collect();
    let start = chars.len().saturating_sub(n);
    chars[start..].iter().collect::<String>().trim().to_string()
}

/// Kill a run's process group. From `stop`, the leader is not reaped yet
/// (only the waiter reaps it, and removes it from the runs in the same
/// lock), so the id is the group's. From the waiter, right after the reap,
/// the id is the group's while the group has members; with none, a new
/// process could in theory have taken it in that moment.
fn kill_group(pid: u32) {
    #[cfg(unix)]
    unsafe {
        libc::killpg(pid as libc::pid_t, libc::SIGKILL);
    }
}

/// The config's `kill_command`, set once at the start.
static KILL: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();

/// Run the kill command, never with the runs locked, and wait for it at
/// most a while: whatever it does, the node goes on.
fn kill_command(args: &[String]) {
    let Some((program, rest)) = KILL.get().and_then(|k| k.split_first()) else {
        return;
    };
    let child = Command::new(program)
        .args(rest)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .spawn();
    let mut child = match child {
        Ok(c) => c,
        Err(e) => {
            eprintln!("golem-node: cannot run the kill command: {e}");
            return;
        }
    };
    let (done, result) = mpsc::channel();
    thread::spawn(move || {
        let _ = done.send(child.wait());
    });
    match result.recv_timeout(Duration::from_secs(15)) {
        Ok(Ok(status)) if status.success() => {}
        Ok(other) => eprintln!("golem-node: the kill command failed: {other:?}"),
        Err(_) => eprintln!("golem-node: the kill command did not end in 15 seconds"),
    }
}

/// Stop a run and everything in its group.
fn stop(runs: &Runs, run: &str) {
    let pid = lock(runs).get_mut(run).map(|child| {
        kill_group(child.id());
        let _ = child.kill();
        child.id()
    });
    if let Some(pid) = pid {
        kill_command(&["group".to_string(), pid.to_string()]);
    }
}

fn stop_all(runs: &Runs) {
    let ids: Vec<String> = lock(runs).keys().cloned().collect();
    for id in ids {
        stop(runs, &id);
    }
    // What left its group (setsid, a double fork) too.
    kill_command(&["all".to_string()]);
}

// -------------------------------------------------------------- connection

type Socket = WebSocket<MaybeTlsStream<TcpStream>>;

fn connect(config: &Config, token: &str) -> Result<Socket, String> {
    let url = url::Url::parse(&config.core).map_err(|e| e.to_string())?;
    let host = url
        .host_str()
        .ok_or("core: no host")?
        .trim_matches(['[', ']'])
        .to_string();
    let port = url.port_or_known_default().ok_or("core: no port")?;
    let tcp =
        TcpStream::connect((host.as_str(), port)).map_err(|e| format!("{host}:{port}: {e}"))?;
    let mut request = config
        .core
        .as_str()
        .into_client_request()
        .map_err(|e| e.to_string())?;
    request.headers_mut().insert(
        "authorization",
        format!("Bearer {token}")
            .parse()
            .map_err(|_| "the token is not a header value")?,
    );
    let (socket, _) = tungstenite::client_tls_with_config(request, tcp, None, None)
        .map_err(|e| format!("the core refused: {e}"))?;
    // Reads wait at most this long, so the loop can send what runs print.
    // Writes give up after a while: a core that stopped reading is gone.
    let tcp = match socket.get_ref() {
        MaybeTlsStream::Plain(s) => Some(s),
        MaybeTlsStream::Rustls(s) => Some(s.get_ref()),
        _ => None,
    };
    if let Some(tcp) = tcp {
        tcp.set_read_timeout(Some(Duration::from_millis(100)))
            .and_then(|_| tcp.set_write_timeout(Some(Duration::from_secs(20))))
            .map_err(|e| e.to_string())?;
    }
    Ok(socket)
}

fn send(socket: &mut Socket, message: &ToCore) -> Result<(), String> {
    let text = serde_json::to_string(message).map_err(|e| e.to_string())?;
    socket.send(Message::text(text)).map_err(|e| e.to_string())
}

/// How often the node says it is here, and how long a quiet core lasts.
const BEAT: Duration = Duration::from_secs(20);
const QUIET: Duration = Duration::from_secs(90);

/// One connection, until it drops.
fn serve(
    config: &Config,
    token: &str,
    runs: &Runs,
    out: &Out,
    inbox: &Receiver<ToCore>,
) -> Result<(), String> {
    let mut socket = connect(config, token)?;
    eprintln!("golem-node {}: connected to {}", config.name, config.core);
    send(
        &mut socket,
        &ToCore::Hello {
            name: config.name.clone(),
            folders: config
                .folders
                .iter()
                .map(|f| f.display().to_string())
                .collect(),
            backends: vec!["claude".into()],
            version: env!("CARGO_PKG_VERSION").into(),
        },
    )?;
    let mut beat = Instant::now();
    let mut heard = Instant::now();
    loop {
        // Some of what runs printed, then the core's turn: a run that prints
        // without end does not keep a stop from being read.
        for message in inbox.try_iter().take(200) {
            send(&mut socket, &message)?;
        }
        if beat.elapsed() > BEAT {
            send(&mut socket, &ToCore::Beat)?;
            // The core answers a ping by itself, so the node hears it too.
            socket
                .send(Message::Ping(Vec::new()))
                .map_err(|e| e.to_string())?;
            beat = Instant::now();
        }
        if heard.elapsed() > QUIET {
            return Err("the core went quiet".into());
        }
        let read = socket.read();
        if read.is_ok() {
            heard = Instant::now();
        }
        match read {
            Ok(Message::Text(text)) => match serde_json::from_str::<FromCore>(&text) {
                Ok(FromCore::Start(job)) => {
                    let run = job.run.clone();
                    if let Err(error) = start(config, runs, out, job) {
                        send(
                            &mut socket,
                            &ToCore::Ended {
                                run,
                                code: None,
                                error: Some(error),
                            },
                        )?;
                    }
                }
                Ok(FromCore::Stop { run }) => stop(runs, &run),
                Err(e) => eprintln!("golem-node: a message it does not know: {e}"),
            },
            Ok(Message::Close(_)) => return Err("the core closed the connection".into()),
            Ok(_) => {}
            Err(tungstenite::Error::Io(e))
                if e.kind() == std::io::ErrorKind::WouldBlock
                    || e.kind() == std::io::ErrorKind::TimedOut => {}
            Err(e) => return Err(e.to_string()),
        }
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let path = match args.as_slice() {
        [_, flag, path] if flag == "--config" => PathBuf::from(path),
        _ => {
            eprintln!("usage: golem-node --config node.toml");
            std::process::exit(2);
        }
    };
    let config = match load(&path) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("golem-node: {e}");
            std::process::exit(2);
        }
    };
    let _ = KILL.set(config.kill_command.clone());
    // What sessions left from before (the node was killed) goes first.
    kill_command(&["all".to_string()]);
    let runs: Runs = Arc::new(Mutex::new(HashMap::new()));
    // Told to quit: the runs go first.
    {
        let runs = runs.clone();
        let name = config.name.clone();
        use signal_hook::consts::{SIGHUP, SIGINT, SIGTERM};
        match signal_hook::iterator::Signals::new([SIGTERM, SIGINT, SIGHUP]) {
            Ok(mut signals) => {
                thread::spawn(move || {
                    if let Some(signal) = signals.forever().next() {
                        eprintln!("golem-node {name}: signal {signal}, stopping the runs");
                        QUITTING.store(true, Ordering::SeqCst);
                        stop_all(&runs);
                        std::process::exit(0);
                    }
                });
            }
            Err(e) => {
                eprintln!("golem-node: cannot watch for signals: {e}");
                std::process::exit(2);
            }
        }
    }
    // Bounded: a run that prints faster than the core takes waits.
    let (out, inbox) = mpsc::sync_channel(1024);
    let mut wait = 1;
    loop {
        let began = Instant::now();
        // The token is read on each connection, so a new one takes effect.
        let result = read_token(&config.token_file)
            .and_then(|token| serve(&config, &token, &runs, &out, &inbox));
        if let Err(e) = result {
            eprintln!("golem-node {}: {e}", config.name);
        }
        // A connection that held a while starts the waiting over.
        if began.elapsed() > Duration::from_secs(60) {
            wait = 1;
        }
        // Nobody watches the runs now: they stop, and what they said is
        // dropped (the core marks them as cut off).
        stop_all(&runs);
        thread::sleep(Duration::from_millis(300));
        while inbox.try_recv().is_ok() {}
        thread::sleep(Duration::from_secs(wait));
        wait = (wait * 2).min(60);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp(name: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!("golem-node-test-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&p);
        std::fs::create_dir_all(&p).unwrap();
        p.canonicalize().unwrap()
    }

    #[test]
    fn only_the_folders_and_below() {
        let root = temp("folders");
        let code = root.join("code");
        let code2 = root.join("code2");
        std::fs::create_dir_all(code.join("app")).unwrap();
        std::fs::create_dir_all(&code2).unwrap();
        let folders = vec![code.clone()];
        assert!(allowed(&folders, code.to_str().unwrap()).is_ok());
        assert!(allowed(&folders, code.join("app").to_str().unwrap()).is_ok());
        // A name that only starts the same is not below it.
        assert!(allowed(&folders, code2.to_str().unwrap()).is_err());
        // `..` is resolved first.
        let up = format!("{}/app/../../code2", code.display());
        assert!(allowed(&folders, &up).is_err());
        // A symlink out of the folder is where it points.
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(&code2, code.join("out")).unwrap();
            assert!(allowed(&folders, code.join("out").to_str().unwrap()).is_err());
        }
        assert!(allowed(&folders, "code").is_err());
        assert!(allowed(&folders, root.join("nope").to_str().unwrap()).is_err());
    }

    #[test]
    fn lines_are_cut_and_bad_bytes_kept_going() {
        let mut input = b"one\n\xff\xfetwo\n".to_vec();
        input.extend(std::iter::repeat_n(b'x', MAX_LINE + 10));
        input.extend(b"\n\nthree".iter());
        let mut got = Vec::new();
        read_lines(&input[..], &AtomicBool::new(false), |l| got.push(l));
        assert_eq!(got, vec!["one", "\u{fffd}\u{fffd}two", "three"]);
        let long: Vec<u8> = std::iter::repeat_n(b'a', 20_000).chain(*b"end").collect();
        assert!(read_tail(&long[..], 8000).ends_with("aend"));
    }

    #[test]
    fn a_runner_needs_a_kill_command() {
        let root = temp("runner");
        let base = format!(
            "name = \"t\"\ncore = \"ws://127.0.0.1:1/node\"\ntoken_file = \"x\"\nfolders = [\"{}\"]\n",
            root.join("code").display()
        );
        let write = |extra: &str| {
            let p = root.join("node.toml");
            std::fs::write(&p, format!("{base}{extra}[claude]\n")).unwrap();
            load(&p)
        };
        assert!(write("").is_ok());
        assert!(write("runner = [\"sudo\", \"-n\"]\n").is_err());
        assert!(write("runner = [\"sudo\"]\nkill_command = [\"k\"]\n").is_ok());
    }

    #[test]
    fn no_folder_holds_the_home() {
        let root = temp("home");
        let home = root.join("home");
        std::fs::create_dir_all(&home).unwrap();
        assert!(home_outside(std::slice::from_ref(&root), &home).is_err());
        assert!(home_outside(std::slice::from_ref(&home), &home).is_err());
        assert!(home_outside(&[root.join("code")], &home).is_ok());
    }

    #[test]
    fn the_token_needs_tls_off_this_machine() {
        assert!(insecure_ok("wss://golem.example/node").is_ok());
        assert!(insecure_ok("ws://127.0.0.1:4000/node").is_ok());
        assert!(insecure_ok("ws://localhost:4000/node").is_ok());
        assert!(insecure_ok("ws://golem.example/node").is_err());
        assert!(insecure_ok("https://golem.example/node").is_err());
    }

    #[test]
    fn the_program_comes_from_the_config() {
        let c = Claude {
            command: "claude".into(),
            permission_mode: "acceptEdits".into(),
            tools: vec!["Read".into()],
            model: String::new(),
        };
        let a = argv(&c, "做這件事", "123e4567-e89b-12d3-a456-426614174000", true);
        assert!(a
            .windows(2)
            .any(|w| w[0] == "--permission-mode" && w[1] == "acceptEdits"));
        assert!(a.windows(2).any(|w| w[0] == "--tools" && w[1] == "Read"));
        assert!(a.windows(2).any(|w| w[0] == "--resume"));
        assert!(a.contains(&"--append-system-prompt=做這件事".to_string()));
        assert!(!valid_session("--dangerously-skip-permissions"));
        assert!(valid_session("123e4567-e89b-12d3-a456-426614174000"));
    }
}
