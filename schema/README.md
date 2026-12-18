# JSON format

This folder is the one definition of the JSON that goes between the core and a plugin.
The Gleam core and the Rust SDK both run their tests against the files in `examples/`.
Both sides must read every file, and write it back as the same JSON value.

## Rules

- A sum type whose variants all have no fields is a string: `"FromUser"`, `"ClaudeCode"`.
- Any other sum type is an object with a `"type"` field that names the variant:
  `{"type": "Tell", "conversation": "main", "text": "..."}`.
- A `Result` is `{"ok": <value>}` or `{"error": "<text>"}`.
- An absent `Option` is `null`. The field is always present.
- Times are RFC 3339 strings in UTC, for example `"2026-12-18T09:00:00Z"`.
- An event id is the sequence number of its `EventReceived` record in the event log (an integer).
- A command id is `"<event id>/<plugin>/<index>"`. The index is the position of the command
  in the list that `update` returned. The id is the same if the core runs the same update again.

## Plugin calls

The module has no imports. It exports `memory`, `golem_alloc(len) -> ptr`, and the functions below.
Each function takes `(ptr, len)` of a JSON input written into its memory, and returns
`(ptr << 32) | len` of a JSON output.

| Export | Input | Output |
|---|---|---|
| `golem_init` | (none, called with `0, 0`) | `{"state": ...}` |
| `golem_update` | `{"state": ..., "event": ...}` | `{"state": ..., "commands": [...]}` |
| `golem_view` | `{"state": ...}` | `{"html": "..."}` |
| `golem_migrate` | `{"state": ...}` (the old state) | `{"state": ...}` |
| `golem_reads` | `{"state": ...}` | `{"reads": true}`, or an error if this version cannot read it |
| `golem_query` | `{"state": ..., "name": "...", "args": ...}` | `{"result": ...}` |

Any function can return `{"error": "..."}` instead. The core then records the call as failed
and keeps the state that it had before.

`golem_view`, `golem_migrate` and `golem_query` are optional. `golem_reads` is
needed for a version that the core builds from the plugin repo (step 4); the
`plugin!` macro always exports it.

## Shared content

`UserMessage` has `shared`: `null`, or `{"title", "text", "url"}` (each may be `null`).
`text` is what the user typed; `shared` is what they shared from another app.
The core gives the two parts different sources (`ByUser`, `SharedByUser`).

## Results of RunAgent and Infer

The `CommandDone` of a `RunAgent` or an `Infer` carries:

```json
{"ok": {"text": "the reply", "output": null, "session": "main"}}
```

- `text`: the reply as text.
- `output`: the reply as JSON when the command had an `output` schema, else `null`.
  The core checks it against the schema; a reply that does not match is an error.
- `session`: the session that the run continued; always `null` for `Infer`.

A run that fails, times out, or was cut off by a restart of the core gives
`{"error": "..."}`.

## Cards and tool calls

- The answer to an `AskUser` comes back as `UserAction` with
  `source = {"type": "Card", "card": "<the AskUser command id>"}` and `value`
  the chosen choice as a string. The `AskUser` command gets no `CommandDone`.
- A tool that the assistant calls during a run has the command id
  `<run>/tool/<n>`, where `<run>` is the `RunAgent` command id. A plugin tool
  arrives as `ToolCalled` with that id as `call`. A core tool that waited for
  the user's approval sends its result as `CommandDone` with that id to the
  plugin that started the run.
