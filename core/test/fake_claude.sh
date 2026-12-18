#!/bin/sh
# A stand-in for `claude -p` in the core's tests. It never calls a model.
# It prints the same kinds of lines as the real CLI (checked against
# Claude Code 2.1.341), and writes what it got into $FAKE_DIR:
#   args-N.txt    the arguments of run N, one per line
#   prompt-N.txt  what came on standard input
#   sessions/ID   one file per backend session it started
#
# The prompt can steer it: SLEEP waits 2 seconds, FAIL reports an error,
# BADSCHEMA returns structured output that does not match the schema,
# LEFTOVER leaves a program running behind it.
#
# In a RunAgent it reaches the tool server from --mcp-config:
#   TOOLS                      writes the tools/list answer to tools-N.txt
#   CALL <name> k=v k=v ...    calls a tool (values have no spaces); the
#                              answer goes to call-N-K.txt
#   COPY <from> <to>           before the calls, copies a folder into the
#                              run's folder (`to` is relative to it)
#
# As the independent check of a plugin change (an Infer whose prompt has
# "What the user typed"), it approves, unless the user typed DOUBT. As the
# 「記住」 reviewer (a line "The entry:"), it passes, unless WRONG. Picking
# memory subjects (a line "The subjects:"), it picks the ids after PICK:.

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
mcp=""
prev=""
for a in "$@"; do
  case "$prev" in
    --output-format) [ "$a" = json ] && json_mode=yes ;;
    --json-schema) schema=yes ;;
    --session-id) session="$a" ;;
    --resume) resume="$a" ;;
    --mcp-config) mcp="$a" ;;
  esac
  prev="$a"
done

rpc() {
  # $1 is the JSON-RPC body; prints the answer.
  url=$(printf '%s' "$mcp" | sed 's/.*"url":"\([^"]*\)".*/\1/')
  token=$(printf '%s' "$mcp" | sed 's/.*"Bearer \([^"]*\)".*/\1/')
  curl -s -X POST "$url" -H "authorization: Bearer $token" \
    -H 'content-type: application/json' -d "$1"
}

if grep -q SLEEP "$dir/prompt-$n.txt"; then sleep 2; fi
# LEFTOVER leaves a program running in its process group, and writes its
# pid to leftover-N.txt.
if grep -q LEFTOVER "$dir/prompt-$n.txt"; then
  sleep 300 </dev/null >/dev/null 2>&1 &
  echo $! > "$dir/leftover-$n.txt"
fi

result() {
  # $1 session, $2 is_error, $3 result text, $4 extra fields
  printf '{"type":"result","subtype":"success","is_error":%s,"session_id":"%s","result":"%s","num_turns":1,"total_cost_usd":0,"usage":{}%s}\n' "$2" "$1" "$3" "$4"
}

if [ "$json_mode" = yes ]; then
  if grep -q BADSCHEMA "$dir/prompt-$n.txt"; then
    result "" false '{\"wrong\":1}' ',"structured_output":{"wrong":1}'
  elif grep -q "^The entry:" "$dir/prompt-$n.txt"; then
    # The 「記住」 reviewer: passes, unless the user typed WRONG.
    if grep -q WRONG "$dir/prompt-$n.txt"; then
      result "" false '{}' ',"structured_output":{"ok":false,"reason":"使用者沒有這樣說"}'
    else
      result "" false '{}' ',"structured_output":{"ok":true,"reason":"一樣"}'
    fi
  elif grep -q "^The subjects:" "$dir/prompt-$n.txt"; then
    # Picking memory subjects: the ids after PICK: in the message.
    ids=$(grep -o 'PICK:[^ <]*' "$dir/prompt-$n.txt" | sed 's/PICK:\(.*\)/"\1"/' | paste -sd, -)
    result "" false '{}' ",\"structured_output\":{\"subjects\":[$ids]}"
  elif grep -q "What the user typed" "$dir/prompt-$n.txt"; then
    if grep -q DOUBT "$dir/prompt-$n.txt"; then
      result "" false '{}' ',"structured_output":{"does_what_was_asked":true,"does_only_that":false,"concerns":["它多做了一件事"]}'
    else
      result "" false '{}' ',"structured_output":{"does_what_was_asked":true,"does_only_that":true,"concerns":[]}'
    fi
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

grep -o 'COPY [^ <]* [^ <]*' "$dir/prompt-$n.txt" | head -1 | while read -r _ from to; do
  mkdir -p "$(dirname "$to")"
  rm -rf "$to"
  cp -R "$from" "$to"
done

if [ -n "$mcp" ]; then
  if grep -q TOOLS "$dir/prompt-$n.txt"; then
    rpc '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' > "$dir/tools-$n.txt"
  fi
  k=0
  grep -o 'CALL [^<]*' "$dir/prompt-$n.txt" | while read -r _ name rest; do
    k=$((k + 1))
    args=""
    for pair in $rest; do
      args="$args${args:+,}\"${pair%%=*}\":\"${pair#*=}\""
    done
    rpc "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"$name\",\"arguments\":{$args}}}" > "$dir/call-$n-$k.txt"
  done
fi

printf '{"type":"system","subtype":"init","session_id":"%s","model":"fake","tools":["Read"],"mcp_servers":[]}\n' "$session"
if grep -q FAIL "$dir/prompt-$n.txt"; then
  result "$session" true "it failed" ',"errors":["fake failure"]'
  exit 0
fi
printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"fake "}}}\n'
printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"reply %s"}}}\n' "$n"
printf '{"type":"assistant","session_id":"%s","message":{"content":[{"type":"text","text":"fake reply %s"}]}}\n' "$session" "$n"
result "$session" false "fake reply $n" ''
