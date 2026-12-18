//! The example plugin from the spec: it tracks homework due dates and
//! posts a message when one is due.

use golem_sdk::{html::escape, json, plugin, Command, Event, EventBody, Value};
use serde::{Deserialize, Serialize};

#[derive(Default, Serialize, Deserialize)]
pub struct State {
    pub items: Vec<Item>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Item {
    pub title: String,
    pub due: Option<String>,
}

pub fn update(mut state: State, event: Event) -> (State, Vec<Command>) {
    match event.body {
        EventBody::ToolCalled { call, tool, args } if tool == "add" => {
            let Ok(item) = serde_json::from_value::<Item>(args) else {
                return (
                    state,
                    vec![Command::reply(call, json!({ "error": "格式不對" }))],
                );
            };
            let mut commands = vec![Command::reply(call, json!({ "ok": true }))];
            if let Some(due) = &item.due {
                commands.push(Command::set_timer(&item.title, due, json!(null)));
            }
            state.items.push(item);
            (state, commands)
        }
        EventBody::TimerFired { name, .. } => {
            let text = format!("「{name}」今天到期");
            (state, vec![Command::tell_main(text)])
        }
        _ => (state, vec![]),
    }
}

fn view(state: &State) -> String {
    let rows: String = state
        .items
        .iter()
        .map(|i| format!("<li>{}</li>", escape(&i.title)))
        .collect();
    format!("<ul>{rows}</ul>")
}

/// RFC 3339 times in UTC with the same format sort the same way as strings.
fn query(state: &State, name: &str, args: Value) -> Result<Value, String> {
    match name {
        "due_soon" => {
            let before = args
                .get("before")
                .and_then(Value::as_str)
                .ok_or("due_soon needs a `before` time")?;
            let items: Vec<&Item> = state
                .items
                .iter()
                .filter(|i| i.due.as_deref().is_some_and(|d| d <= before))
                .collect();
            serde_json::to_value(items).map_err(|e| e.to_string())
        }
        other => Err(format!("no query named {other}")),
    }
}

plugin!(State, update, view, query = query);
