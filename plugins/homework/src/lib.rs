//! The example plugin from the spec: it tracks homework due dates and
//! posts a message when one is due.

use golem_sdk::{html::escape, json, plugin, ActionSource, Command, Event, EventBody, Value};
use serde::{Deserialize, Serialize};

#[derive(Default, Serialize, Deserialize)]
pub struct State {
    pub items: Vec<Item>,
    /// Items with a timer that were marked done. There is no command to take
    /// a timer back, so its `TimerFired` is skipped instead.
    #[serde(default)]
    pub done: Vec<String>,
}

/// Titles longer than this are cut. The form says so too, but a request can
/// come without the form.
const MAX_TITLE: usize = 200;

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
                // The new timer replaces any of the same name: it is told.
                state.done.retain(|d| *d != item.title);
                commands.push(Command::set_timer(&item.title, due, json!(null)));
            }
            state.items.push(item);
            (state, commands)
        }
        EventBody::TimerFired { name, .. } => {
            if let Some(i) = state.done.iter().position(|d| *d == name) {
                state.done.remove(i);
                return (state, vec![]);
            }
            let text = format!("「{name}」今天到期");
            (state, vec![Command::tell_main(text)])
        }
        EventBody::UserAction {
            source: ActionSource::View { action },
            value,
        } => {
            match action.as_str() {
                // The title must match too: a view shown before another
                // item was removed has old positions.
                "done" => {
                    let index = value.get("index").and_then(Value::as_u64);
                    let title = value.get("title").and_then(Value::as_str);
                    let at = index.and_then(|i| usize::try_from(i).ok());
                    if let (Some(i), Some(title)) = (at, title) {
                        if state.items.get(i).is_some_and(|item| item.title == title) {
                            let item = state.items.remove(i);
                            // Only a timer still to come is skipped. RFC 3339
                            // times in UTC compare as strings.
                            let pending =
                                item.due.as_deref().is_some_and(|d| d > event.at.as_str());
                            if pending && !state.done.contains(&item.title) {
                                state.done.push(item.title);
                            }
                        }
                    }
                }
                "add" => {
                    let title = value.get("title").and_then(Value::as_str).unwrap_or("");
                    let title: String = title.trim().chars().take(MAX_TITLE).collect();
                    if !title.is_empty() {
                        state.items.push(Item { title, due: None });
                    }
                }
                _ => {}
            }
            (state, vec![])
        }
        _ => (state, vec![]),
    }
}

/// Each item has a button that marks it done; the form adds one without a
/// due date.
fn view(state: &State) -> String {
    let rows: String = state
        .items
        .iter()
        .enumerate()
        .map(|(n, i)| {
            let due = i
                .due
                .as_deref()
                .map(|d| format!(" <small>{}</small>", escape(d)))
                .unwrap_or_default();
            format!(
                "<li>{}{due} <button data-action=\"done\" data-value=\"{}\">做完了</button></li>",
                escape(&i.title),
                escape(&json!({ "index": n, "title": i.title }).to_string()),
            )
        })
        .collect();
    format!(
        "<ul>{rows}</ul><form data-action=\"add\"><input name=\"title\" placeholder=\"作業\" maxlength=\"{MAX_TITLE}\"> <button>新增</button></form>"
    )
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

#[cfg(test)]
mod tests {
    use super::*;
    use golem_sdk::Origin;

    fn event(body: EventBody) -> Event {
        Event {
            id: 1,
            cause: None,
            origin: Origin::FromUser,
            at: "2026-12-18T09:00:00Z".into(),
            body,
        }
    }

    fn pressed(action: &str, value: Value) -> Event {
        event(EventBody::UserAction {
            source: ActionSource::View {
                action: action.into(),
            },
            value,
        })
    }

    fn item(title: &str, due: Option<&str>) -> Item {
        Item {
            title: title.into(),
            due: due.map(Into::into),
        }
    }

    #[test]
    fn the_form_adds_an_item_cut_to_the_limit() {
        let long = "字".repeat(MAX_TITLE + 5);
        let (state, commands) = update(State::default(), pressed("add", json!({ "title": long })));
        assert!(commands.is_empty());
        assert_eq!(state.items[0].title.chars().count(), MAX_TITLE);
        let (state, _) = update(state, pressed("add", json!({ "title": "  " })));
        assert_eq!(state.items.len(), 1);
    }

    #[test]
    fn done_needs_the_same_title_at_that_place() {
        let state = State {
            items: vec![item("a", None), item("b", None)],
            done: vec![],
        };
        let (state, _) = update(state, pressed("done", json!({ "index": 0, "title": "b" })));
        assert_eq!(state.items.len(), 2);
        let (state, _) = update(state, pressed("done", json!({ "index": 1, "title": "b" })));
        assert_eq!(state.items.len(), 1);
        assert_eq!(state.items[0].title, "a");
        assert!(state.done.is_empty());
    }

    #[test]
    fn an_item_done_before_its_day_is_not_told() {
        let state = State {
            items: vec![item("報告", Some("2026-12-19T09:00:00Z"))],
            done: vec![],
        };
        let (state, _) = update(
            state,
            pressed("done", json!({ "index": 0, "title": "報告" })),
        );
        assert_eq!(state.done, vec!["報告".to_string()]);
        let fired = event(EventBody::TimerFired {
            name: "報告".into(),
            payload: Value::Null,
        });
        let (state, commands) = update(state, fired.clone());
        assert!(commands.is_empty());
        assert!(state.done.is_empty());
        // Another timer of that name is told again.
        let (_, commands) = update(state, fired);
        assert_eq!(commands, vec![Command::tell_main("「報告」今天到期")]);
    }

    #[test]
    fn done_after_the_day_skips_nothing_later() {
        // The event is at 2026-12-18T09:00:00Z; this was due the day before.
        let state = State {
            items: vec![item("數學", Some("2026-12-17T09:00:00Z"))],
            done: vec![],
        };
        let (state, _) = update(
            state,
            pressed("done", json!({ "index": 0, "title": "數學" })),
        );
        assert!(state.done.is_empty());
    }

    #[test]
    fn a_new_item_of_that_name_is_told() {
        let state = State {
            items: vec![],
            done: vec!["報告".into()],
        };
        let added = event(EventBody::ToolCalled {
            call: "c1".into(),
            tool: "add".into(),
            args: json!({ "title": "報告", "due": "2026-12-25T09:00:00Z" }),
        });
        let (state, _) = update(state, added);
        assert!(state.done.is_empty());
    }

    #[test]
    fn the_view_escapes_and_keys_each_button() {
        let state = State {
            items: vec![item("<b>x</b>", None)],
            done: vec![],
        };
        let html = view(&state);
        assert!(html.contains("&lt;b&gt;x&lt;/b&gt;"));
        assert!(!html.contains("<b>x"));
        assert!(html.contains("data-value=\"{&quot;index&quot;:0,&quot;title&quot;:&quot;&lt;b&gt;x&lt;/b&gt;&quot;}\""));
    }
}
