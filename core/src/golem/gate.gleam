//// The gate decides, before each command runs, whether it runs, waits for
//// the user, or is refused. Rules are checked in order; the first match wins.

import gleam/int
import golem/manifest.{type Manifest}
import golem/primitive.{type Command}
import golem/tools

pub type Decision {
  Allow
  Ask
  Deny(reason: String)
}

pub type Verdict {
  Verdict(rule: Int, decision: Decision)
}

/// Labels of the assistant run that sent the command. Commands that a plugin
/// returns from `update` are not part of a run.
pub type RunLabels {
  NoRun
  Run(private: Bool, untrusted: Bool)
}

/// `testing` turns on the core's test tools (`[dev] test_tools`).
pub fn decide(
  manifest: Manifest,
  command: Command,
  run: RunLabels,
  testing: Bool,
) -> Verdict {
  case manifest.allows(manifest, command) {
    Error(reason) -> Verdict(1, Deny(reason))
    Ok(Nil) ->
      case command {
        primitive.UseTool(tool: id, ..) ->
          case tools.find(id), tools.ready(id, testing) {
            Error(Nil), _ -> Verdict(1, Deny("no core tool named " <> id))
            Ok(t), Error(Nil) if t.step == 0 ->
              Verdict(1, Deny(id <> " is a test tool, and test tools are off"))
            // Not built yet. It is refused here, before the user is asked.
            Ok(t), Error(Nil) ->
              Verdict(1, Deny(id <> " comes in step " <> int.to_string(t.step)))
            _, Ok(tool) -> tool_rule(tool, run)
          }
        _ -> Verdict(4, Allow)
      }
  }
}

fn tool_rule(tool: tools.CoreTool, run: RunLabels) -> Verdict {
  case tool.effect, tool.id, run {
    tools.External, _, _ -> Verdict(2, Ask)
    // Rule 3 needs the search results and the user's own text of the run.
    // It comes with the tool server in step 3; until then a private run asks.
    _, "web.open", Run(private: True, ..) -> Verdict(3, Ask)
    _, _, _ -> Verdict(4, Allow)
  }
}

pub fn decision_name(decision: Decision) -> String {
  case decision {
    Allow -> "allow"
    Ask -> "ask"
    Deny(_) -> "deny"
  }
}

pub fn describe(verdict: Verdict) -> String {
  "rule "
  <> int.to_string(verdict.rule)
  <> ": "
  <> decision_name(verdict.decision)
}
