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
| `golem_query` | `{"state": ..., "name": "...", "args": ...}` | `{"result": ...}` |

Any function can return `{"error": "..."}` instead. The core then records the call as failed
and keeps the state that it had before.

`golem_view`, `golem_migrate` and `golem_query` are optional.
