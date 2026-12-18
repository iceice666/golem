//// The core's tool definitions. Each tool's effect and the run labels it
//// turns on are written here, in the core. A plugin or the assistant cannot
//// declare them.

import gleam/list

pub type Effect {
  /// Only reads.
  ReadOnly
  /// Writes, and the core keeps a way to undo it.
  Reversible
  /// Reaches outside the system, or cannot be undone. The gate always asks.
  External
}

pub type CoreTool {
  CoreTool(
    id: String,
    effect: Effect,
    /// The run has read the user's private data.
    opens_private: Bool,
    /// The run has read content that the user did not write.
    opens_untrusted: Bool,
    /// The implementation step of the spec that adds this tool.
    step: Int,
  )
}

pub const all = [
  CoreTool("memory.read", ReadOnly, True, False, 5),
  CoreTool("memory.propose", Reversible, False, False, 5),
  CoreTool("gmail.read", ReadOnly, True, True, 5),
  CoreTool("gmail.send", External, False, False, 5),
  CoreTool("web.search", ReadOnly, False, True, 3),
  CoreTool("web.open", ReadOnly, False, True, 3),
  CoreTool("session.start", External, False, False, 6),
  CoreTool("plugin.propose", Reversible, False, False, 4),
]

pub fn find(id: String) -> Result(CoreTool, Nil) {
  list.find(all, fn(t) { t.id == id })
}

pub fn effect_name(effect: Effect) -> String {
  case effect {
    ReadOnly -> "ReadOnly"
    Reversible -> "Reversible"
    External -> "External"
  }
}
