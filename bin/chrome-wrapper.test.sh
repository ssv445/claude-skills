#!/bin/bash
# Tests for chrome-wrapper's per-identity command guard.
# Usage: bin/chrome-wrapper.test.sh <identity> [script-under-test, default: this checkout's]
# Needs that identity running (exit 1 if not); it only reads the identity's targets.
#
# The case it guards (2026-12-06): `chrome-wrapper-shyambot raise` (no `--`) fell through
# to `open <url>`, whose default agent-browser session adopted a tab of the user's and sent
# it from a GA4 report to https://raise/. Every mistyped flag must now be refused.
#
# The test itself must never be able to do that harm, even against a regressed script, so
# `agent-browser` and `open` are stubs first on PATH that only record their arguments: a
# regression shows up as a recorded call, never as a navigated tab or a raised app.
set -u
ID="${1:?usage: $0 <identity> [script]}"
SRC="${2:-$(dirname "$0")/chrome-wrapper}"
SRC="$(cd "$(dirname "$SRC")" && pwd)/$(basename "$SRC")"
SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin"
export CW_TEST_CALLS="$SB/calls"; : > "$CW_TEST_CALLS"
for stub in agent-browser open; do
  printf '#!/bin/sh\nprintf "%%s\\n" "$(basename "$0") $*" >> "$CW_TEST_CALLS"\n' > "$SB/bin/$stub"
  chmod +x "$SB/bin/$stub"
done
export PATH="$SB/bin:$PATH"
ln -s "$SRC" "$SB/chrome-wrapper-$ID"     # the symlink form, pointing at the script under test
CW="$SB/chrome-wrapper-$ID"
PORT="$("$CW" --port)" || exit 1
# Empty would make the check below probe port 80, and anything listening there reads as "running".
[[ "$PORT" =~ ^[0-9]+$ ]] || { echo "FAIL: no CDP port for '$ID' (got '$PORT')"; exit 1; }
curl -sf --max-time 2 "http://127.0.0.1:$PORT/json/version" >/dev/null \
  || { echo "FAIL: '$ID' is not running on port $PORT; start it with chrome-wrapper-$ID"; exit 1; }

pass=0; fail=0
check() { # <name> <expected> <got>
  if [ "$2" = "$3" ]; then echo "  PASS  $1"; pass=$((pass+1))
  else echo "  FAIL  $1 — expected '$2', got '$3'"; fail=$((fail+1)); fi
}
snap() { curl -s "http://127.0.0.1:$PORT/json/list" | grep -E '"(id|url)"' | sort; }

before="$(snap)"
echo "testing $SRC against '$ID' ($(grep -c '"id"' <<<"$before") targets on port $PORT)"
for w in raise minimize window close-window port stop localhost; do
  out="$("$CW" "$w" 2>&1)"; rc=$?
  check "bare '$w' refused" 1 "$rc"
  check "bare '$w' suggests --$w" yes "$([[ "$out" == *"did you mean --$w?"* ]] && echo yes || echo no)"
done
for f in --raize -x; do
  "$CW" "$f" >/dev/null 2>&1; check "unknown flag '$f' refused" 1 "$?"
done
for h in -h --help; do
  out="$("$CW" "$h" 2>&1)"; rc=$?
  check "'$h' exits 0" 0 "$rc"
  check "'$h' prints usage" yes "$([[ "$out" == *"chrome-wrapper raise <name>"* ]] && echo yes || echo no)"
done
sleep 1
check "no agent-browser or open call made" "" "$(cat "$CW_TEST_CALLS")"
check "no target opened, closed or navigated" "$before" "$(snap)"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
