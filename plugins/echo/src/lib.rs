//! A test plugin for step 1. It answers what the user types, and it has
//! commands that test each path of the core loop:
//!
//! | Message            | What the plugin does                                  |
//! |--------------------|-------------------------------------------------------|
//! | any text           | `Tell` the text back, `Emit` `echo.heard`             |
//! | `/timer <time>`    | `SetTimer` named `echo` at `<time>` (RFC 3339)        |
//! | `/query <time>`    | `Query` `homework.due_soon` with `before = <time>`    |
//! | `/forbidden`       | `UseTool gmail.send`, which its declaration does not allow |
//! | `/panic`           | panic, so the call traps                             |
//! | `/loop`            | loop for ever, so the call runs out of fuel           |
//! | `/many`            | return 40 commands, more than the limit of 32         |
//! | `/infer <text>`    | `Infer` with an output schema `{"answer": string}`    |
//! | `/infer-api <model> <text>` | the same `Infer`, on the OpenAI backend (`Api`) |
//! | `/peek <event>`    | `Infer` that reads event `<event>` (refused unless it was sent to echo) |
//! | `/ask <question>`  | `AskUser` with the choices 好 and 不要; the answer is told back |
//! | `/send <to> <text>`| `UseTool test.send`, an `External` test tool, so the gate asks |

use golem_sdk::{
    json, plugin, ActionSource, Command, CommandResult, ContextItem, Event, EventBody, Provider,
    Value,
};
use serde::{Deserialize, Serialize};

#[derive(Default, Serialize, Deserialize)]
pub struct State {
    pub count: u64,
    pub last: Option<String>,
}

pub fn update(mut state: State, event: Event) -> (State, Vec<Command>) {
    match event.body {
        EventBody::UserMessage {
            conversation, text, ..
        } => {
            let text = text.trim().to_string();
            if text == "/panic" {
                panic!("asked to panic");
            }
            if text == "/loop" {
                let mut n: u64 = 0;
                loop {
                    n = std::hint::black_box(n.wrapping_add(1));
                }
            }
            state.count += 1;
            state.last = Some(text.clone());
            let commands = if text == "/forbidden" {
                vec![Command::use_tool(
                    "gmail.send",
                    json!({ "to": "someone@example.com" }),
                )]
            } else if text == "/many" {
                (0..40)
                    .map(|i| Command::tell(&conversation, format!("{i}")))
                    .collect()
            } else if let Some(at) = text.strip_prefix("/timer ") {
                vec![
                    Command::set_timer("echo", at.trim(), json!({ "set_at": event.at })),
                    Command::tell(&conversation, format!("好，{} 提醒你", at.trim())),
                ]
            } else if let Some(rest) = text.strip_prefix("/infer-api ") {
                let model = rest.split_whitespace().next().unwrap_or("").to_string();
                vec![Command::Infer {
                    context: vec![
                        ContextItem::instruction(
                            "Answer the question in the message in one short sentence.",
                        ),
                        ContextItem::event(event.id),
                    ],
                    output: Some(json!({
                        "type": "object",
                        "properties": { "answer": { "type": "string" } },
                        "required": ["answer"]
                    })),
                    via: Provider::Api { model },
                }]
            } else if text.starts_with("/infer ") {
                vec![Command::infer(
                    vec![
                        ContextItem::instruction(
                            "Answer the question in the message in one short sentence.",
                        ),
                        ContextItem::event(event.id),
                    ],
                    Some(json!({
                        "type": "object",
                        "properties": { "answer": { "type": "string" } },
                        "required": ["answer"]
                    })),
                )]
            } else if let Some(id) = text.strip_prefix("/peek ") {
                let id = id.trim().parse().unwrap_or(0);
                vec![Command::infer(vec![ContextItem::event(id)], None)]
            } else if let Some(question) = text.strip_prefix("/ask ") {
                vec![Command::ask_user(question.trim(), "", &["好", "不要"])]
            } else if let Some(rest) = text.strip_prefix("/send ") {
                let (to, body) = rest.trim().split_once(' ').unwrap_or((rest.trim(), ""));
                vec![Command::use_tool(
                    "test.send",
                    json!({ "to": to, "text": body }),
                )]
            } else if let Some(before) = text.strip_prefix("/query ") {
                vec![Command::query(
                    "homework",
                    "due_soon",
                    json!({ "before": before.trim() }),
                )]
            } else {
                vec![
                    Command::tell(&conversation, format!("#{} 你說了：{}", state.count, text)),
                    Command::emit("echo.heard", json!({ "text": text })),
                ]
            };
            (state, commands)
        }
        EventBody::TimerFired { name, payload } => {
            let set_at = payload.get("set_at").and_then(Value::as_str).unwrap_or("?");
            let text = format!("計時器「{name}」到了（{set_at} 設的，現在 {}）", event.at);
            (state, vec![Command::tell_main(text)])
        }
        EventBody::UserAction {
            source: ActionSource::Card { card },
            value,
        } => {
            let text = format!("卡片 {card} 的回答：{}", value.as_str().unwrap_or("?"));
            (state, vec![Command::tell_main(text)])
        }
        EventBody::CommandDone { command, result } => {
            let text = match result {
                CommandResult::Ok(v) => format!("{command} 完成：{v}"),
                CommandResult::Error(e) => format!("{command} 失敗：{e}"),
            };
            (state, vec![Command::tell_main(text)])
        }
        _ => (state, vec![]),
    }
}

fn query(state: &State, name: &str, _args: Value) -> Result<Value, String> {
    match name {
        "count" => Ok(json!(state.count)),
        other => Err(format!("no query named {other}")),
    }
}

plugin!(State, update, query = query);

#[cfg(test)]
mod tests {
    use super::*;
    use golem_sdk::Origin;

    fn message(text: &str) -> Event {
        Event {
            id: 1,
            cause: None,
            origin: Origin::FromUser,
            at: "2026-12-18T09:00:00Z".into(),
            body: EventBody::UserMessage {
                conversation: "main".into(),
                text: text.into(),
                shared: None,
            },
        }
    }

    #[test]
    fn tells_the_text_back() {
        let (state, commands) = update(State::default(), message("hi"));
        assert_eq!(state.count, 1);
        assert_eq!(
            commands,
            vec![
                Command::tell("main", "#1 你說了：hi"),
                Command::emit("echo.heard", json!({ "text": "hi" })),
            ]
        );
    }

    #[test]
    fn sets_a_timer() {
        let (_, commands) = update(State::default(), message("/timer 2026-12-18T09:01:00Z"));
        assert_eq!(
            commands[0],
            Command::set_timer(
                "echo",
                "2026-12-18T09:01:00Z",
                json!({ "set_at": "2026-12-18T09:00:00Z" })
            )
        );
    }
}
