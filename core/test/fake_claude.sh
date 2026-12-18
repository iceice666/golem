#!/bin/sh
# A stand-in for `claude -p` in the core's tests. It never calls a model.
# It prints the same kinds of lines as the real CLI (checked against
# Claude Code 2.1.341), and writes what it got into $FAKE_DIR:
#   args-N.txt    the arguments of run N, one per line
#   prompt-N.txt  what came on standard input
#   sessions/ID   one file per backend session it started
#
# The prompt can steer it: SLEEP waits 2 seconds, FAIL reports an error,
# BADSCHEMA returns structured output that does not match the schema.

set -eu
dir="${FAKE_DIR:?FAKE_DIR is not set}"
mkdir -p "$dir/sessions"
n=$(($(ls "$dir" | grep -c '^args-' || true) + 1))
for a in "$@"; do printf '%s\n' "$a"; done > "$dir/args-$n.txt"
cat > "$dir/prompt-$n.txt"

json_mode=no
schema=no
session=""
resume=""
prev=""
for a in "$@"; do
  case "$prev" in
    --output-format) [ "$a" = json ] && json_mode=yes ;;
    --json-schema) schema=yes ;;
    --session-id) session="$a" ;;
    --resume) resume="$a" ;;
  esac
  prev="$a"
done

if grep -q SLEEP "$dir/prompt-$n.txt"; then sleep 2; fi

result() {
  # $1 session, $2 is_error, $3 result text, $4 extra fields
  printf '{"type":"result","subtype":"success","is_error":%s,"session_id":"%s","result":"%s","num_turns":1,"total_cost_usd":0,"usage":{}%s}\n' "$2" "$1" "$3" "$4"
}

if [ "$json_mode" = yes ]; then
  if grep -q BADSCHEMA "$dir/prompt-$n.txt"; then
    result "" false '{\"wrong\":1}' ',"structured_output":{"wrong":1}'
  elif [ "$schema" = yes ]; then
    result "" false '{\"answer\":\"fake\"}' ',"structured_output":{"answer":"fake"}'
  else
    result "" false "fake answer $n" ''
  fi
  exit 0
fi

if [ -n "$resume" ]; then
  if [ ! -f "$dir/sessions/$resume" ]; then
    echo "No conversation found with session ID: $resume"
    printf '{"type":"result","subtype":"error_during_execution","is_error":true,"session_id":"%s","num_turns":0,"errors":["No conversation found with session ID: %s"],"startup_failure_reason":"resume_target_not_found"}\n' "$resume" "$resume"
    exit 0
  fi
  session="$resume"
fi
touch "$dir/sessions/$session"

printf '{"type":"system","subtype":"init","session_id":"%s","model":"fake","tools":["Read"],"mcp_servers":[]}\n' "$session"
if grep -q FAIL "$dir/prompt-$n.txt"; then
  result "$session" true "it failed" ',"errors":["fake failure"]'
  exit 0
fi
printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"fake "}}}\n'
printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"reply %s"}}}\n' "$n"
printf '{"type":"assistant","session_id":"%s","message":{"content":[{"type":"text","text":"fake reply %s"}]}}\n' "$session" "$n"
result "$session" false "fake reply $n" ''
