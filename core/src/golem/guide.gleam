//// `PLUGINS.md`: what a run that may propose a plugin change finds in its
//// folder, next to `plugins/` (a copy of the plugin repo) and `golem-sdk/`.

pub const text =
  "# Writing a Golem plugin

You can add a feature to Golem by writing a plugin, or by changing one. The
user must approve every change before it runs. You have no shell here: you
cannot build or run anything. Golem builds and checks your plugin when you
propose it, and tells you what failed.

## Where

`plugins/` is a copy of the approved plugins (plain files, no git). Each
folder is one plugin:

    plugins/<name>/
      golem.toml        the declaration: what the plugin may do
      src/lib.rs        the code (more files under src/ are fine)
      tests/<x>.json    tests: events in, commands out (at least one)
      Cargo.toml        optional; Golem writes its own for the build

Nothing else is allowed in the folder (no build.rs, no links). `<name>` is
lowercase letters, digits, `_` or `-`, and must match `name` in golem.toml.

When the folder is ready, call the tool `plugin.propose` with
`plugin = \"<name>\"` and a one-line `message` saying what the change does.
Then end your turn. The result comes back in a new turn: either what failed,
or that the user was asked to approve. One proposal is checked at a time. After 3 failed proposals for one request, stop and tell the user
what went wrong.

At the start of each turn, a folder whose plugin changed since (another
version was approved or rolled back) is replaced with the current version;
your unproposed edits to it are gone, because they were on a version that is
gone. A folder you made for a new plugin is left as it is.

## The code

A plugin is a pure function. It gets its state and one event, and returns a
new state and a list of commands. It has no clock, network or files: the
event's `at` is the only time it knows. It can use only `golem_sdk`, `serde`
and `serde_json`. Read `golem-sdk/src/lib.rs` for every type.

    use golem_sdk::{json, plugin, Command, Event, EventBody};
    use serde::{Deserialize, Serialize};

    #[derive(Default, Serialize, Deserialize)]
    pub struct State { pub items: Vec<String> }

    pub fn update(mut state: State, event: Event) -> (State, Vec<Command>) {
        match event.body {
            EventBody::ToolCalled { call, tool, args } if tool == \"add\" => {
                let title = args[\"title\"].as_str().unwrap_or(\"\").to_string();
                state.items.push(title);
                (state, vec![Command::reply(call, json!({ \"ok\": true }))])
            }
            _ => (state, vec![]),
        }
    }

    plugin!(State, update);

`plugin!(State, update, view)` adds a view (HTML from the state);
`plugin!(State, update, migrate = my_migrate)` adds `migrate`, which turns the
old version's state (as JSON) into the new one. A change whose state cannot
read the current state needs `migrate`. Keep `#[serde(default)]` on new
fields so old states still read.

## The declaration

    name = \"homework\"
    description = \"追蹤作業的期限，到期時提醒\"

    [subscribes]
    events = [\"ToolCalled\", \"TimerFired\"]   # UserMessage: every message the user types
    topics = []                             # Emitted topics it receives

    [uses]
    tools = []        # core tools for UseTool; each needs the user's OK at the gate
    agent = false     # RunAgent
    ask = false       # AskUser (a card)
    infer = false     # Infer (one model call)
    timers = true     # SetTimer
    tell = true       # Tell (a message to the user)
    emits = []        # Emit topics
    queries = []      # \"<plugin>.<query>\" for Query

    [[provides]]      # a tool for the assistant; answer it with Command::reply
    name = \"add\"
    description = \"新增一項作業\"
    args = { title = \"string\", due = \"timestamp?\" }   # ? = optional

Ask for as little as the feature needs. The user sees every permission in
plain words on the card, and new ones are marked.

## Tests

Each `tests/<x>.json` gives events, one at a time, and the commands that
`update` must return for each, in order. The state starts from
`State::default()`, or from `\"state\"` if you give one.

    {
      \"name\": \"adds an item and sets a timer\",
      \"steps\": [
        {
          \"event\": {\"type\": \"ToolCalled\", \"call\": \"c1\", \"tool\": \"add\",
                    \"args\": {\"title\": \"報告\", \"due\": \"2026-12-19T09:00:00Z\"}},
          \"commands\": [
            {\"type\": \"Reply\", \"call\": \"c1\", \"result\": {\"ok\": true}},
            {\"type\": \"SetTimer\", \"name\": \"報告\", \"at\": \"2026-12-19T09:00:00Z\", \"payload\": null}
          ]
        },
        {
          \"event\": {\"type\": \"TimerFired\", \"name\": \"報告\", \"payload\": null},
          \"origin\": \"FromSystem\",
          \"commands\": [{\"type\": \"Tell\", \"conversation\": \"main\", \"text\": \"「報告」今天到期\"}]
        }
      ]
    }

A step may give `\"origin\"` (`FromUser`, the default, or `FromSystem`) and
`\"at\"` (an RFC 3339 time). Events and commands are written as in
`golem-sdk/src/lib.rs` (`\"type\"` is the variant's name).

## What happens after you propose

Golem commits the folder, builds it with no network, and checks it: it
compiles; the tests pass; it reads the current state (or migrates it); on the
latest real events it is compared with the version that runs now. Then another
model call, which sees only what the user typed, what the declaration lets
the plugin do, and the test results, judges whether it does what the user asked and nothing more. Write
the tests so that they show what the plugin does.

If all is well, the user gets a card. A changed plugin also runs beside the
old one on real events (its commands are only compared) until the user
answers. After it is loaded, 2 failures in its first 5 events roll it back.
"
