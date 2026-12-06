#!/bin/bash
# Tests for chrome-wrapper's per-identity command guard. Usage: bin/chrome-wrapper.test.sh <identity>
# Needs that identity running; it reads its targets but never opens, activates or navigates one.
#
# The case it guards (2026-12-06): `chrome-wrapper-shyambot raise` (no `--`) fell through
# to `open <url>`, whose default agent-browser session adopted a tab of the user's and sent
# it from a GA4 report to https://raise/. Every mistyped flag must now be refused, and the
# identity's targets must be exactly the same afterwards.
set -u
ID="${1:?usage: $0 <identity>}"
SRC="$(cd "$(dirname "$0")" && pwd)/chrome-wrapper"
SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
ln -s "$SRC" "$SB/chrome-wrapper-$ID"     # the symlink form, pointing at THIS checkout
CW="$SB/chrome-wrapper-$ID"
PORT="$("$CW" --port)" || exit 1
curl -sf --max-time 2 "http://127.0.0.1:$PORT/json/version" >/dev/null || { echo "SKIP: '$ID' is not running"; exit 0; }

pass=0; fail=0
check() { # <name> <expected> <got>
  if [ "$2" = "$3" ]; then echo "  PASS  $1"; pass=$((pass+1))
  else echo "  FAIL  $1 — expected '$2', got '$3'"; fail=$((fail+1)); fi
}
snap() { curl -s "http://127.0.0.1:$PORT/json/list" | grep -E '"(id|url)"' | sort; }

before="$(snap)"
echo "scanned $(grep -c '"id"' <<<"$before") targets on port $PORT"
for w in raise minimize window close-window port stop; do
  out="$("$CW" "$w" 2>&1)"; rc=$?
  check "bare '$w' refused" 1 "$rc"
  check "bare '$w' suggests --$w" yes "$([[ "$out" == *"did you mean --$w?"* ]] && echo yes || echo no)"
done
for f in --raize -x; do
  "$CW" "$f" >/dev/null 2>&1; check "unknown flag '$f' refused" 1 "$?"
done
sleep 1
check "no target opened, closed or navigated" "$before" "$(snap)"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
