#!/bin/bash
# Tests that agents opening and closing windows at the same time keep each other's
# entries in the agent-windows list (2026-12-21: a lost entry made close refuse a window
# its own agent had opened, and left it open).
# Usage: bin/chrome-wrapper-windows.test.sh [cdp-port, default 9305 = the agent identity]
#        [script-under-test, default: this checkout's]
# Needs that browser running. Opens a few minimized blank windows and closes them again.
# The list lives in a temp folder, so the real one is never read or written.
set -u
PORT="${1:-9305}"
SRC="${2:-$(dirname "$0")/chrome-wrapper}"
N=6
curl -sf --max-time 2 "http://127.0.0.1:$PORT/json/version" >/dev/null \
  || { echo "FAIL: no browser on port $PORT"; exit 1; }
ROOT="$(mktemp -d)"
tabs=()
cleanup() { # whatever the script under test failed to close, by the ids we opened
  for t in ${tabs[@]+"${tabs[@]}"}; do curl -s "http://127.0.0.1:$PORT/json/close/$t" >/dev/null; done
  rm -rf "$ROOT"
}
trap cleanup EXIT
# Only the function: running the whole script would use the real list.
awk '/^window_cdp\(\) \{$/{on=1} on{print} on&&/^JS$/{getline; print; exit}' "$SRC" > "$ROOT/fn.sh"
. "$ROOT/fn.sh"
declare -F window_cdp >/dev/null || { echo "FAIL: window_cdp not found in $SRC"; exit 1; }

pass=0; fail=0
check() { # <name> <expected> <got>
  if [ "$2" = "$3" ]; then echo "  PASS  $1"; pass=$((pass+1))
  else echo "  FAIL  $1 — expected '$2', got '$3'"; fail=$((fail+1)); fi
}
open_all() { # <first> <last>, all at once
  local i pids=()
  for i in $(seq "$1" "$2"); do window_cdp create "$PORT" t > "$ROOT/tab.$i" & pids+=($!); done
  wait "${pids[@]}"
  for i in $(seq "$1" "$2"); do tabs+=("$(cat "$ROOT/tab.$i")"); done
}
closed_count() { grep -l '^closed window' "$ROOT"/close.* 2>/dev/null | wc -l | tr -d ' '; }

echo "testing $SRC on port $PORT with $N windows at a time"
open_all 1 "$N"
check "W1: $N windows opened at once are all listed" "$N" "$(grep -c '^t ' "$ROOT/agent-windows")"

# close the first batch while a second one opens
pids=()
for i in $(seq 1 "$N"); do
  window_cdp close "$PORT" t "$(cat "$ROOT/tab.$i")" > "$ROOT/close.$i" 2>&1 & pids+=($!)
done
open_all $((N+1)) $((2*N))
wait "${pids[@]}"
check "W2: all $N closed while others opened" "$N" "$(closed_count)"

for i in $(seq $((N+1)) $((2*N))); do
  window_cdp close "$PORT" t "$(cat "$ROOT/tab.$i")" > "$ROOT/close.$i" 2>&1
done
check "W3: the windows opened meanwhile close too" "$((2*N))" "$(closed_count)"

# the guard itself: a window that is not listed, or whose entry was closed, is refused
window_cdp create "$PORT" t > "$ROOT/tab.last"; last="$(cat "$ROOT/tab.last")"; tabs+=("$last")
entry="$(tail -1 "$ROOT/agent-windows")"
window_cdp close "$PORT" other "$last" > "$ROOT/refused" 2>&1
check "W4: another identity's window is refused" yes "$(grep -q 'refusing to close' "$ROOT/refused" && echo yes || echo no)"
echo "- $entry" >> "$ROOT/agent-windows"
window_cdp close "$PORT" t "$last" > "$ROOT/refused" 2>&1
check "W5: an entry marked closed is refused" yes "$(grep -q 'refusing to close' "$ROOT/refused" && echo yes || echo no)"
echo "$entry" >> "$ROOT/agent-windows"
window_cdp close "$PORT" t "$last" > "$ROOT/close.last" 2>&1
check "W6: listed again (a reused window id) it closes" yes "$(grep -q '^closed window' "$ROOT/close.last" && echo yes || echo no)"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
