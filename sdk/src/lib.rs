//! Golem plugin SDK.
//!
//! A plugin is a pure function: it gets its state and one event, and it returns
//! a new state and a list of commands for the core to carry out. The module has
//! no imports, so it cannot read the clock, the network or files.
//!
//! ```ignore
//! use golem_sdk::{plugin, Command, Event, EventBody};
//!
//! #[derive(Default, serde::Serialize, serde::Deserialize)]
//! struct State { count: u64 }
//!
//! fn update(mut state: State, event: Event) -> (State, Vec<Command>) {
//!     state.count += 1;
//!     (state, vec![])
//! }
//!
//! plugin!(State, update);
//! ```

use serde::{Deserialize, Serialize};
pub use serde_json::{json, Value};

pub mod html;

#[doc(hidden)]
pub mod abi;

pub type EventId = u64;
pub type CommandId = String;
pub type CallId = String;
pub type ConversationId = String;
pub type ToolId = String;
pub type PluginId = String;
pub type FeedId = String;
/// An RFC 3339 time in UTC, for example `2026-12-18T09:00:00Z`.
pub type Timestamp = String;
/// A JSON Schema.
pub type Schema = Value;

// ---------------------------------------------------------------- Event

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Event {
    pub id: EventId,
    /// The event that caused this one. `None` means this event starts a chain.
    pub cause: Option<EventId>,
    /// Where the chain of causes started.
    pub origin: Origin,
    /// When the event happened. This is the only way for a plugin to know the time.
    pub at: Timestamp,
    pub body: EventBody,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Origin {
    /// The chain started with something the user typed or pressed.
    FromUser,
    /// The chain started with a timer or a connector.
    FromSystem,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum EventBody {
    /// `text` is what the user typed. `shared` is what they shared into Golem
    /// from another app; the user did not write it.
    UserMessage {
        conversation: ConversationId,
        text: String,
        shared: Option<Shared>,
    },
    /// The user answered a card, or pressed something in the plugin's view.
    UserAction {
        source: ActionSource,
        value: Value,
    },
    /// The assistant called a tool that this plugin provides. Answer with `Command::Reply`.
    ToolCalled {
        call: CallId,
        tool: String,
        args: Value,
    },
    CommandDone {
        command: CommandId,
        result: CommandResult,
    },
    TimerFired {
        name: String,
        payload: Value,
    },
    /// New data from a connector.
    FeedItem {
        feed: FeedId,
        item: Value,
    },
    /// Sent by another plugin with `Command::Emit`.
    Emitted {
        topic: String,
        payload: Value,
    },
}

/// Content shared from another app. Every field may be absent.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct Shared {
    pub title: Option<String>,
    pub text: Option<String>,
    pub url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum ActionSource {
    Card { card: CommandId },
    View { action: String },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CommandResult {
    Ok(Value),
    Error(String),
}

// ---------------------------------------------------------------- Command

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum Command {
    /// Use a core tool, for example `gmail.read`.
    UseTool { tool: ToolId, args: Value },
    /// Start one run of the assistant.
    RunAgent { run: AgentRun },
    /// Ask the user to approve or answer something.
    AskUser { card: Card },
    /// Post a message in a conversation.
    Tell {
        conversation: ConversationId,
        text: String,
    },
    /// Set a timer. A second timer with the same name replaces the first.
    SetTimer {
        name: String,
        at: Timestamp,
        payload: Value,
    },
    /// Send something to other plugins.
    Emit { topic: String, payload: Value },
    /// Answer a `ToolCalled` event.
    Reply { call: CallId, result: Value },
    /// Read another plugin's state through its `query` export.
    Query {
        plugin: PluginId,
        name: String,
        args: Value,
    },
    /// Send one request to a model, with no tools.
    Infer {
        context: Vec<ContextItem>,
        output: Option<Schema>,
        via: Provider,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AgentRun {
    pub backend: Backend,
    pub context: Vec<ContextItem>,
    /// The Golem tools that this run can use.
    pub tools: Vec<ToolId>,
    /// If set, the reply must match this schema.
    pub output: Option<Schema>,
    pub place: Place,
    /// Continue the same conversation with the backend.
    pub session: Option<String>,
    /// Show the reply in this conversation while it is written.
    pub stream_to: Option<ConversationId>,
}

impl AgentRun {
    /// A run of Claude Code in the sandbox. It continues `session`, and its reply
    /// is shown in `conversation` while it is written.
    pub fn chat(
        context: Vec<ContextItem>,
        session: impl Into<String>,
        conversation: impl Into<ConversationId>,
    ) -> Self {
        AgentRun {
            backend: Backend::ClaudeCode,
            context,
            tools: vec![],
            output: None,
            place: Place::Sandbox,
            session: Some(session.into()),
            stream_to: Some(conversation.into()),
        }
    }
}

/// What a finished `RunAgent` or `Infer` sends back in `CommandDone`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AgentReply {
    /// The reply as text.
    pub text: String,
    /// The reply as JSON, when the command had an `output` schema.
    pub output: Option<Value>,
    /// The session that the run continued. Always `None` for `Infer`.
    pub session: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Backend {
    ClaudeCode,
    Codex,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum Place {
    Sandbox,
    OnNode { node: String, path: String },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum ContextItem {
    /// An instruction written in the plugin's code.
    Instruction {
        text: String,
    },
    History {
        conversation: ConversationId,
        budget: u64,
    },
    Memory {
        select: MemorySelect,
    },
    /// The content of an event, for example the result of a `gmail.read`.
    EventContent {
        event: EventId,
    },
}

impl ContextItem {
    pub fn instruction(text: impl Into<String>) -> Self {
        ContextItem::Instruction { text: text.into() }
    }

    /// The conversation so far. `budget` is in characters.
    pub fn history(conversation: impl Into<ConversationId>, budget: u64) -> Self {
        ContextItem::History {
            conversation: conversation.into(),
            budget,
        }
    }

    pub fn memory() -> Self {
        ContextItem::Memory {
            select: MemorySelect::Auto,
        }
    }

    pub fn event(event: EventId) -> Self {
        ContextItem::EventContent { event }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum MemorySelect {
    Auto,
    Topics { topics: Vec<String> },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum Provider {
    ClaudeCli,
    CodexCli,
    Api { model: String },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Card {
    pub title: String,
    pub body: String,
    pub choices: Vec<String>,
}

/// The name of the main conversation.
pub const MAIN: &str = "main";

impl Command {
    pub fn reply(call: impl Into<CallId>, result: Value) -> Self {
        Command::Reply {
            call: call.into(),
            result,
        }
    }

    pub fn tell(conversation: impl Into<ConversationId>, text: impl Into<String>) -> Self {
        Command::Tell {
            conversation: conversation.into(),
            text: text.into(),
        }
    }

    pub fn tell_main(text: impl Into<String>) -> Self {
        Self::tell(MAIN, text)
    }

    pub fn set_timer(name: impl Into<String>, at: impl Into<Timestamp>, payload: Value) -> Self {
        Command::SetTimer {
            name: name.into(),
            at: at.into(),
            payload,
        }
    }

    pub fn emit(topic: impl Into<String>, payload: Value) -> Self {
        Command::Emit {
            topic: topic.into(),
            payload,
        }
    }

    pub fn use_tool(tool: impl Into<ToolId>, args: Value) -> Self {
        Command::UseTool {
            tool: tool.into(),
            args,
        }
    }

    pub fn query(plugin: impl Into<PluginId>, name: impl Into<String>, args: Value) -> Self {
        Command::Query {
            plugin: plugin.into(),
            name: name.into(),
            args,
        }
    }

    /// Start one run of the assistant.
    pub fn run_agent(run: AgentRun) -> Self {
        Command::RunAgent { run }
    }

    /// Send one request to a model with `claude -p`. With `output`, the reply
    /// must match that JSON Schema.
    pub fn infer(context: Vec<ContextItem>, output: Option<Schema>) -> Self {
        Command::Infer {
            context,
            output,
            via: Provider::ClaudeCli,
        }
    }

    pub fn ask_user(title: impl Into<String>, body: impl Into<String>, choices: &[&str]) -> Self {
        Command::AskUser {
            card: Card {
                title: title.into(),
                body: body.into(),
                choices: choices.iter().map(|c| c.to_string()).collect(),
            },
        }
    }
}

/// Export a plugin.
///
/// ```ignore
/// plugin!(State, update);
/// plugin!(State, update, view);
/// plugin!(State, update, view, query = my_query, migrate = my_migrate);
/// plugin!(State, update, query = my_query);
/// ```
///
/// - `update: fn(State, Event) -> (State, Vec<Command>)`
/// - `view: fn(&State) -> String`
/// - `query: fn(&State, &str, Value) -> Result<Value, String>`
/// - `migrate: fn(Value) -> Result<State, String>` (gets the old state as JSON)
///
/// `State` must implement `Default`, `Serialize` and `Deserialize`.
#[macro_export]
macro_rules! plugin {
    ($state:ty, $update:path $(, $key:ident = $value:path)* $(,)?) => {
        $crate::__golem_base!($state, $update);
        $( $crate::__golem_export!($state, $key, $value); )*
    };
    ($state:ty, $update:path, $view:path $(, $key:ident = $value:path)* $(,)?) => {
        $crate::__golem_base!($state, $update);
        $crate::__golem_export!($state, view, $view);
        $( $crate::__golem_export!($state, $key, $value); )*
    };
}

#[doc(hidden)]
#[macro_export]
macro_rules! __golem_base {
    ($state:ty, $update:path) => {
        #[no_mangle]
        pub extern "C" fn golem_alloc(len: u32) -> u32 {
            $crate::abi::alloc(len)
        }

        #[no_mangle]
        pub extern "C" fn golem_init(_ptr: u32, _len: u32) -> u64 {
            $crate::abi::init::<$state>()
        }

        #[no_mangle]
        pub extern "C" fn golem_update(ptr: u32, len: u32) -> u64 {
            $crate::abi::update::<$state>(ptr, len, $update)
        }

        #[no_mangle]
        pub extern "C" fn golem_reads(ptr: u32, len: u32) -> u64 {
            $crate::abi::reads::<$state>(ptr, len)
        }
    };
}

#[doc(hidden)]
#[macro_export]
macro_rules! __golem_export {
    ($state:ty, view, $f:path) => {
        #[no_mangle]
        pub extern "C" fn golem_view(ptr: u32, len: u32) -> u64 {
            $crate::abi::view::<$state>(ptr, len, $f)
        }
    };
    ($state:ty, query, $f:path) => {
        #[no_mangle]
        pub extern "C" fn golem_query(ptr: u32, len: u32) -> u64 {
            $crate::abi::query::<$state>(ptr, len, $f)
        }
    };
    ($state:ty, migrate, $f:path) => {
        #[no_mangle]
        pub extern "C" fn golem_migrate(ptr: u32, len: u32) -> u64 {
            $crate::abi::migrate::<$state>(ptr, len, $f)
        }
    };
}
