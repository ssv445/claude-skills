#!/bin/bash
# Tests for claude-thread's session bookkeeping. Runs against an isolated HOME,
# never touches ~/.claude-thread. Usage: bin/claude-thread.test.sh [wrapper-path]
#
# Every case here failed at least once for real: A and D are the restart bug
# (the session you were working in loses to an idle one), C/E-H are the Zed
# thread binding and the parking that keeps restored tabs from launching claude.
set -u
WRAPPER="${1:-$(dirname "$0")/claude-thread}"
# absolute: the account tests run the wrapper from inside other folders
WRAPPER="$(cd "$(dirname "$WRAPPER")" && pwd)/$(basename "$WRAPPER")"
# run from a profile session these would leak in (and the profile tests would
# create profiles in the real folder) — the suite must not depend on its caller
unset CLAUDE_PROFILES_ROOT CLAUDE_CONFIG_DIR CLAUDE_THREAD_ARGS CLAUDE_PROFILE CLAUDE_BIN
# run from inside a cld tmux session, the wrapper calls below would think they
# are that session and re-tag it with the sandbox folder (@cld_dir), so its
# tab could no longer find it (hit 2026-12-20: cld-manager and
# remote-session-helper tagged ~/.ct-test.*/www/acme). Zed's vars would make
# it probe the real tab's title. The ps/reattach tests use a private server.
unset CT_IN_TMUX CT_TERMINAL_ID TMUX TMUX_PANE ZED_TERM
# project_list deliberately skips temp paths, and mktemp -d hands out
# /var/folders on macOS — so that one sandbox has to live under the real HOME
ORIG_HOME="$HOME"
A=aaaaaaaa-0000-0000-0000-000000000001
B=bbbbbbbb-0000-0000-0000-000000000002

pass=0; fail=0
check() { # <name> <expected> <got>
  if [ "$2" = "$3" ]; then echo "  PASS  $1"; pass=$((pass+1))
  else echo "  FAIL  $1 — expected '$2', got '$3'"; fail=$((fail+1)); fi
}

# ── session bookkeeping (state()) ──────────────────────────────────────────
state_tests() {
  local SB; SB=$(mktemp -d); export HOME="$SB/home"
  local PROJ="$HOME/.claude/projects/-tmp-proj"
  mkdir -p "$PROJ" "$HOME/.claude-thread"
  awk '/^state\(\) \{$/,/^\}$/' "$WRAPPER" > "$SB/state.sh"
  # shellcheck disable=SC1090
  . "$SB/state.sh"

  seed() { # <uuid> <last_used_age_sec> <mtime_age_sec>
    : > "$PROJ/$1.jsonl"
    python3 - "$PROJ/$1.jsonl" "$3" <<'EOF'
import os, sys, time
t = time.time() - float(sys.argv[2])
os.utime(sys.argv[1], (t, t))
EOF
    python3 - "$1" "$2" <<'EOF'
import json, os, sys, time
p = os.path.expanduser("~/.claude-thread/state.json")
st = json.load(open(p)) if os.path.exists(p) else {}
st.setdefault("sessions", {})[sys.argv[1]] = {
    "cwd": "/tmp/proj", "status": "ended", "pid": 999999,
    "last_used": time.time() - float(sys.argv[2]), "started": 0}
json.dump(st, open(p, "w"), indent=2)
EOF
  }
  # claim() mutates last_used, so restore a baseline between cases — otherwise
  # they contaminate each other and the later ones prove nothing
  baseline() { cp "$HOME/.claude-thread/state.json" "$SB/baseline.json"; }
  reset()    { cp "$SB/baseline.json" "$HOME/.claude-thread/state.json"; }
  claim()    { state claim /tmp/proj "$PROJ" "$1"; }

  # the restart case: the session you were in was hard-killed, so `state end`
  # never ran and its last_used is frozen at session start (11 days ago); the
  # idle one was closed cleanly a minute ago
  seed "$A" 950000 30
  seed "$B" 60     864000
  baseline
  check "A: resumes the session you were actually working in" "$A" "$(claim '')"

  reset
  local g1 g2; g1=$(claim ""); g2=$(claim "")
  if [ -n "$g1" ] && [ -n "$g2" ] && [ "$g1" != "$g2" ]; then
    echo "  PASS  B: parallel tabs get distinct sessions"; pass=$((pass+1))
  else
    echo "  FAIL  B: got '$g1' and '$g2'"; fail=$((fail+1))
  fi

  reset
  python3 - "$B" <<'EOF'
import json, os, sys, time
p = os.path.expanduser("~/.claude-thread/state.json")
st = json.load(open(p))
st.setdefault("threads", {})["term-xyz"] = {
    "session": sys.argv[1], "cwd": "/tmp/proj", "updated": time.time()}
json.dump(st, open(p, "w"), indent=2)
EOF
  check "C: bound tab returns to its own session, not the freshest" "$B" "$(claim 'term-xyz')"

  reset
  check "D: unknown thread id falls back to most-active" "$A" "$(claim 'term-never-seen')"

  reset
  python3 - "$A" "$B" <<'EOF'
import json, os, sys, time
p = os.path.expanduser("~/.claude-thread/state.json")
st = json.load(open(p))
th = st.setdefault("threads", {})
th["term-xyz"] = {"session": sys.argv[2], "cwd": "/tmp/proj", "updated": time.time()}
th["term-abc"] = {"session": sys.argv[1], "cwd": "/tmp/proj", "updated": time.time()}
json.dump(st, open(p, "w"), indent=2)
EOF
  check "E: restored tab is told what it holds, without claiming it" \
        "$B" "$(state bound term-xyz "$PROJ")"

  state hold "$A" term-abc >/dev/null
  check "F: a parked session is not claimable by another tab" "$B" "$(claim '')"
  check "G: a parked session is not offered to a second tab either" \
        "" "$(state bound term-abc "$PROJ")"

  python3 - "$A" <<'EOF'
import json, os, sys
p = os.path.expanduser("~/.claude-thread/state.json")
st = json.load(open(p))
st["sessions"][sys.argv[1]]["pid"] = 999999   # the parked shell died
json.dump(st, open(p, "w"), indent=2)
EOF
  check "H: closing a parked tab releases its session" \
        "$A" "$(state bound term-abc "$PROJ")"

  # a session moved to a different tab must not stay claimed by the old one,
  # or both tabs park on it after a restart
  reset
  python3 - "$B" <<'EOF'
import json, os, sys, time
p = os.path.expanduser("~/.claude-thread/state.json")
st = json.load(open(p))
st.setdefault("threads", {})["term-old"] = {
    "session": sys.argv[1], "cwd": "/tmp/proj", "updated": time.time()}
json.dump(st, open(p, "w"), indent=2)
EOF
  state start "$B" /tmp/proj term-new >/dev/null   # same session, different tab
  check "M: rebinding a session drops the previous tab's claim" \
        "" "$(state bound term-old "$PROJ")"
  local n; n=$(python3 -c "
import json, os
th = json.load(open(os.path.expanduser('~/.claude-thread/state.json')))['threads']
print(sum(1 for v in th.values() if v['session'] == '$B'))")
  check "N: exactly one tab holds that session" "1" "$n"

  # cld restore: a running claude that died without `state end` (Zed quit,
  # restart) is listed as interrupted; a held one or a clean exit is not
  python3 - "$A" "$B" <<'EOF'
import json, os, sys
p = os.path.expanduser("~/.claude-thread/state.json")
st = json.load(open(p))
st["sessions"][sys.argv[1]].update(status="running", pid=999999)
st["sessions"][sys.argv[2]].update(status="held", pid=999999)
st["sessions"][sys.argv[2]].pop("interrupted", None)
json.dump(st, open(p, "w"), indent=2)
EOF
  check "R1: a running session whose process died is interrupted" \
        "$A	/tmp/proj" "$(state interrupted)"
  check "R2: still listed on the next call (prune already ran)" \
        "$A	/tmp/proj" "$(state interrupted)"
  state start "$A" /tmp/proj "" >/dev/null
  check "R3: running again → not listed" "" "$(state interrupted)"
  python3 - "$A" <<'EOF'
import json, os, sys
p = os.path.expanduser("~/.claude-thread/state.json")
st = json.load(open(p)); st["sessions"][sys.argv[1]].update(status="running", pid=999999)
json.dump(st, open(p, "w"), indent=2)
EOF
  state interrupted >/dev/null
  state end "$A" >/dev/null
  check "R4: a clean exit clears it" "" "$(state interrupted)"

  # relative cwds: prune drops ended records and tab bindings that have one;
  # start/claim store an absolute path even when handed "."
  python3 - <<'EOF'
import json, os, time
p = os.path.expanduser("~/.claude-thread/state.json")
st = json.load(open(p))
st["sessions"]["rel-ended"] = {"cwd": ".", "status": "ended", "pid": 1}
st.setdefault("threads", {})["term-rel"] = {
    "session": "rel-ended", "cwd": ".", "updated": time.time()}
json.dump(st, open(p, "w"), indent=2)
EOF
  state interrupted >/dev/null
  local rel; rel=$(python3 -c "
import json, os
st = json.load(open(os.path.expanduser('~/.claude-thread/state.json')))
print('rel-ended' in st['sessions'], 'term-rel' in st['threads'], '$A' in st['sessions'])")
  check "AC1: prune drops a relative-cwd record and its tab, keeps the rest" \
        "False False True" "$rel"
  mkdir -p "$SB/relproj"
  (cd "$SB/relproj" && state start rel-new . term-rel2 >/dev/null)
  rel=$(python3 -c "
import json, os
st = json.load(open(os.path.expanduser('~/.claude-thread/state.json')))
print(st['sessions']['rel-new']['cwd'], st['threads']['term-rel2']['cwd'])")
  check "AC2: start with '.' stores the absolute folder" \
        "$(cd "$SB/relproj" && pwd -P) $(cd "$SB/relproj" && pwd -P)" "$rel"
  rm -rf "$SB"
}

# ── the parked prompt itself (lazy_resume()) ───────────────────────────────
lazy_tests() {
  local SB; SB=$(mktemp -d); export HOME="$SB/home"
  local U="cafe1234-0000-0000-0000-00000000beef"
  local PROJ="$HOME/.claude/projects/-tmp-proj"
  mkdir -p "$PROJ" "$HOME/.claude-thread"
  printf '%s\n' '{"type":"user","message":{"content":"how do I make the sidebar lazy"}}' \
    > "$PROJ/$U.jsonl"
  python3 - "$U" <<'EOF'
import json, os, sys, time
p = os.path.expanduser("~/.claude-thread/state.json")
json.dump({"sessions": {sys.argv[1]: {"cwd": "/tmp/proj", "status": "ended",
           "pid": 999999, "last_used": time.time()-500, "started": 0}},
           "threads": {"term-t1": {"session": sys.argv[1], "cwd": "/tmp/proj"}}},
          open(p, "w"), indent=2)
EOF
  # everything above the sc dispatch is the function library, no entry code
  awk '/^# ── sc-managed launches/{exit} {print}' "$WRAPPER" > "$SB/lib.sh"
  # shellcheck disable=SC1090
  . "$SB/lib.sh"
  PROJ_DIR="$PROJ"; ARCHIVE_DIR="$HOME/.claude-thread/archived"; TERMINAL_ID="term-t1"

  echo "q" | lazy_resume "$U" > "$SB/out.txt" 2>&1
  local out; out=$(cat "$SB/out.txt")
  if grep -q "how do I make the sidebar lazy" <<<"$out"; then
    echo "  PASS  I: parked tab shows the conversation, not a uuid"; pass=$((pass+1))
  else echo "  FAIL  I: no preview in parked prompt"; fail=$((fail+1)); fi
  if grep -q "Enter=resume" <<<"$out"; then
    echo "  PASS  J: parked tab offers resume"; pass=$((pass+1))
  else echo "  FAIL  J: no resume prompt"; fail=$((fail+1)); fi
  if pgrep -f "claude --resume $U" >/dev/null; then
    echo "  FAIL  K: claude was launched by a parked tab"; fail=$((fail+1))
  else echo "  PASS  K: parked tab launched no claude process"; pass=$((pass+1)); fi
  # escape sequences must be interpreted, not printed literally
  if grep -qE '\\x[0-9a-f]{2}' <<<"$out"; then
    echo "  FAIL  L: raw byte escapes leaked into the prompt"; fail=$((fail+1))
  else echo "  PASS  L: prompt renders its glyphs"; pass=$((pass+1)); fi
  rm -rf "$SB"
}

# ── project picker (project_list / project_menu) ───────────────────────────
project_tests() {
  local SB; SB=$(mktemp -d "$ORIG_HOME/.ct-test.XXXXXX"); export HOME="$SB/home"
  mkdir -p "$HOME/.claude/projects" "$HOME/.claude-thread" "$SB/realproj"
  mk() { # <dirname> <cwd-recorded-in-transcript> <age_sec>
    local d="$HOME/.claude/projects/$1"
    mkdir -p "$d"
    printf '{"type":"user","cwd":"%s","message":{"content":"hello there"}}\n' "$2" \
      > "$d/dead0000-0000-0000-0000-00000000000$3.jsonl"
    python3 - "$d/dead0000-0000-0000-0000-00000000000$3.jsonl" "$3" <<'EOF'
import os, sys, time
t = time.time() - float(sys.argv[2]) * 3600
os.utime(sys.argv[1], (t, t))
EOF
  }
  mk real "$SB/realproj" 1                       # exists -> keep
  mk scratch /private/tmp/claude-501/sub 2       # subagent scratch -> drop
  mk gone "$SB/deleted-long-ago" 3               # folder removed -> drop

  awk '/^# ── sc-managed launches/{exit} {print}' "$WRAPPER" > "$SB/lib.sh"
  # shellcheck disable=SC1090
  . "$SB/lib.sh"

  local out; out=$(project_list)
  local n; n=$(printf '%s\n' "$out" | grep -c . )
  check "O: lists only usable projects (1 of 3)" "1" "$n"
  if grep -q "realproj" <<<"$out"; then
    echo "  PASS  P: keeps a project whose folder still exists"; pass=$((pass+1))
  else echo "  FAIL  P: dropped the live project"; fail=$((fail+1)); fi
  if grep -q "/private/tmp" <<<"$out"; then
    echo "  FAIL  Q: subagent scratch dir leaked into the list"; fail=$((fail+1))
  else echo "  PASS  Q: skips subagent scratch dirs"; pass=$((pass+1)); fi
  if grep -q "deleted-long-ago" <<<"$out"; then
    echo "  FAIL  R: offered a project whose folder is gone"; fail=$((fail+1))
  else echo "  PASS  R: skips projects whose folder is gone"; pass=$((pass+1)); fi

  # picking a project must switch the tab to it and show ITS sessions
  local menu; menu=$( (printf '1\nq\n' | project_menu) 2>&1 )
  if grep -q "claude sessions: $SB/realproj" <<<"$menu"; then
    echo "  PASS  S: picking a project opens that project's session menu"; pass=$((pass+1))
  else
    echo "  FAIL  S: did not hand off to the project's menu"; fail=$((fail+1))
    printf '%s\n' "$menu" | sed 's/^/          /' | head -6
  fi
  rm -rf "$SB"
}

# ── accounts (profiles) ────────────────────────────────────────────────────
profile_tests() {
  local SB; SB=$(mktemp -d "$ORIG_HOME/.ct-test.XXXXXX"); export HOME="$SB/home"
  mkdir -p "$HOME/.claude/projects" "$HOME/.claude/skills" "$HOME/.claude/sessions" \
           "$HOME/.claude/daemon" "$HOME/.claude-thread" "$SB/bin" "$SB/www/acme/sub" "$SB/www/acme2" \
           "$SB/www/worktrees/acme-x" "$SB/www/worktrees/other"
  : > "$HOME/.claude/CLAUDE.md"
  printf '%s\n' '{"mcpServers":{"gsc":{"type":"http","url":"http://x/gsc"}},
    "projects":{"'"$SB/www/acme"'":{"mcpServers":{"pw":{"command":"pw"}}}}}' > "$HOME/.claude.json"
  # fake claude: `auth status` reports a login when the profile has a marker
  # file; any other call prints which config dir and args it got
  cat > "$SB/bin/claude" <<'EOF'
#!/bin/bash
if [ "$1" = auth ] && [ "$2" = status ]; then
  if [ -z "${CLAUDE_CONFIG_DIR:-}" ] || [ -e "$CLAUDE_CONFIG_DIR/.loggedin" ]; then
    echo '{"loggedIn": true}'; else echo '{"loggedIn": false}'; fi
  exit 0
fi
echo "CFG=${CLAUDE_CONFIG_DIR:-main}"
printf 'ARG=%s\n' "$@"
prev=""
for a in "$@"; do
  [ "$prev" = --mcp-config ] && echo "MCPFILE=$a" && echo "MCP=$(tr -d '\n ' < "$a")"
  prev="$a"
done
EOF
  chmod +x "$SB/bin/claude"
  awk '/^# ── account commands/{exit} {print}' "$WRAPPER" > "$SB/lib.sh"
  # shellcheck disable=SC1090
  . "$SB/lib.sh"
  CLAUDE_BIN="$SB/bin/claude"; TERMINAL_ID=""; unset CLAUDE_PROFILE

  profile_cmd new dev >/dev/null
  profile_cmd new acme >/dev/null
  : > "$PROFILES_ROOT/dev/.loggedin"; : > "$PROFILES_ROOT/acme/.loggedin"
  check "T1: new links what you author" "$HOME/.claude/CLAUDE.md" "$(readlink "$PROFILES_ROOT/dev/CLAUDE.md")"
  check "T2: new links transcripts, so worklog still sees them" \
        "$HOME/.claude/projects" "$(readlink "$PROFILES_ROOT/dev/projects")"
  check "T3: shares the peer registry, so agents on any account see each other" \
        "$HOME/.claude/sessions" "$(readlink "$PROFILES_ROOT/dev/sessions")"
  check "T3b: but never the background-agent manager" "no" \
        "$([ -e "$PROFILES_ROOT/dev/daemon" ] && echo yes || echo no)"
  check "T4: 'main' is refused as a profile name" "1" \
        "$(profile_cmd new main >/dev/null; echo $?)"

  profile_cmd map dev "$SB/www/worktrees/*" >/dev/null
  profile_cmd map acme "$SB/www/acme" >/dev/null
  profile_cmd map acme "$SB/www/worktrees/acme-*" >/dev/null
  check "U1: a mapped folder routes to its profile" "acme" "$(profile_which "$SB/www/acme")"
  check "U2: and so does anything below it" "acme" "$(profile_which "$SB/www/acme/sub")"
  check "U3: a sibling sharing the prefix does not" "" "$(profile_which "$SB/www/acme2")"
  check "U4: a glob route matches" "dev" "$(profile_which "$SB/www/worktrees/other")"
  check "U5: the longer route wins" "acme" "$(profile_which "$SB/www/worktrees/acme-x")"
  check "U6: an unmapped folder is main" "" "$(profile_which "$SB")"
  profile_cmd map acme "$SB/www/acme" >/dev/null
  check "U7: re-mapping does not duplicate a route" "1" \
        "$(grep -c "^$SB/www/acme	" "$PROFILE_MAP")"

  local out
  out=$(cd "$SB" && claude_cmd "" --resume x)
  check "V1: main launches on ~/.claude" "CFG=main" "$(head -1 <<<"$out")"
  if grep -qx "ARG=--remote-control" <<<"$out"; then
    echo "  PASS  V2: main keeps Remote Control"; pass=$((pass+1))
  else echo "  FAIL  V2: main lost --remote-control"; fail=$((fail+1)); fi
  local bgflag
  for bgflag in --bg -p; do
    out=$(cd "$SB" && claude_cmd "" "$bgflag" hi)
    if grep -qx "ARG=--remote-control" <<<"$out"; then
      echo "  FAIL  V2b: main $bgflag got --remote-control"; fail=$((fail+1))
    else echo "  PASS  V2b: main $bgflag gets no --remote-control"; pass=$((pass+1)); fi
    if grep -qx 'ARG={"remoteControlAtStartup":false}' <<<"$out"; then
      echo "  PASS  V2c: and $bgflag overrides remoteControlAtStartup"; pass=$((pass+1))
    else echo "  FAIL  V2c: $bgflag lacks the remoteControlAtStartup override"; fail=$((fail+1)); fi
  done
  out=$(cd "$SB/www/acme" && claude_cmd acme --resume x)
  check "V3: a profile launches on its own folder" "CFG=$PROFILES_ROOT/acme" "$(head -1 <<<"$out")"
  if grep -qx "ARG=--remote-control" <<<"$out"; then
    echo "  FAIL  V4: a profile got --remote-control"; fail=$((fail+1))
  else echo "  PASS  V4: a profile gets no --remote-control flag"; pass=$((pass+1)); fi
  check "V5: and its settings turn Remote Control off at startup" "False" \
        "$(python3 -c "import json;print(json.load(open('$PROFILES_ROOT/acme/launch-settings.json'))['remoteControlAtStartup'])")"
  check "V6: it gets main's MCP servers plus main's for that folder" "gsc,pw" \
        "$(sed -n 's/^MCP=//p' <<<"$out" | python3 -c "import json,sys;print(','.join(sorted(json.load(sys.stdin)['mcpServers'])))")"
  local mf mf2 mf3; mf=$(sed -n 's/^MCPFILE=//p' <<<"$out")
  # A --bg launch returns at once, and the daemon re-reads this path on every
  # worker respawn (e.g. after an auto-update), so the file must outlive the launch.
  check "V6b: the MCP file outlives the launch, so a --bg respawn can read it" "kept" \
        "$([ -n "$mf" ] && [ -e "$mf" ] && echo kept || echo "gone:$mf")"
  mf2=$(cd "$SB/www/acme" && claude_cmd acme --bg x | sed -n 's/^MCPFILE=//p')
  check "V6b2: the same folder reuses one file, so files don't pile up" "$mf" "$mf2"
  mf3=$(cd "$SB/www/acme/sub" && claude_cmd acme x | sed -n 's/^MCPFILE=//p')
  check "V6b3: another folder gets its own file, so parallel tabs don't clash" "differ" \
        "$([ -n "$mf3" ] && [ "$mf3" != "$mf" ] && echo differ || echo "same:$mf3")"
  # folder trust follows main: main trusts $SB/www (a parent), so a launch in
  # acme/sub marks that folder trusted in the profile; an untrusted folder stays untrusted
  local tj
  python3 -I - "$HOME/.claude.json" "$SB/www" <<'PY'
import json, sys
p, www = sys.argv[1:3]
c = json.load(open(p)); c["projects"][www] = {"hasTrustDialogAccepted": True}
json.dump(c, open(p, "w"))
PY
  printf '%s\n' '{"oauthAccount":{"x":1},"projects":{}}' > "$PROFILES_ROOT/acme/.claude.json"
  chmod 600 "$PROFILES_ROOT/acme/.claude.json"
  (cd "$SB/www/acme/sub" && claude_cmd acme x >/dev/null)
  tj="$PROFILES_ROOT/acme/.claude.json"
  check "V6e: a folder main trusts (via a parent) is trusted in the profile" "True" \
        "$(python3 -c "import json;print(json.load(open('$tj'))['projects']['$SB/www/acme/sub'].get('hasTrustDialogAccepted'))")"
  check "V6f: and the profile's other keys survive" "1" \
        "$(python3 -c "import json;print(json.load(open('$tj'))['oauthAccount']['x'])")"
  check "V6g: and .claude.json stays 0600" "600" "$(stat -f %Lp "$tj")"
  (cd "$SB" && claude_cmd acme x >/dev/null)
  check "V6h: a folder main does not trust stays untrusted" "absent" \
        "$(python3 -c "import json;print('present' if '$SB' in json.load(open('$tj'))['projects'] else 'absent')")"
  out=$(cd "$SB" && CLAUDE_CONFIG_DIR="$PROFILES_ROOT/acme" claude_cmd "" x)
  check "V6c: main ignores a CLAUDE_CONFIG_DIR inherited from a profile shell" \
        "CFG=main" "$(head -1 <<<"$out")"
  mkdir "$HOME/.claude/plans"
  (cd "$SB/www/acme" && claude_cmd acme x >/dev/null)
  check "V6d: a shared folder created after 'profile new' is linked at launch" \
        "$HOME/.claude/plans" "$(readlink "$PROFILES_ROOT/acme/plans")"
  rm "$PROFILES_ROOT/acme/.loggedin"
  out=$(cd "$SB/www/acme" && claude_cmd acme --resume x); local rc=$?
  check "V7: a logged-out profile is refused, not launched" "3" "$rc"
  if grep -q "^CFG=" <<<"$out"; then
    echo "  FAIL  V8: claude ran on a logged-out profile"; fail=$((fail+1))
  else echo "  PASS  V8: and says how to log in"; pass=$((pass+1)); fi
  : > "$PROFILES_ROOT/acme/.loggedin"

  # a session keeps the account it started on
  local S1=11111111-0000-0000-0000-000000000001 S2=22222222-0000-0000-0000-000000000002
  state start "$S1" "$SB/www/acme" "" dev >/dev/null; state end "$S1" >/dev/null
  check "W1: a resume keeps its recorded profile over the folder's" "dev" \
        "$(cd "$SB/www/acme" && resolve_profile "$S1")"
  check "W2: a new session takes the folder's profile" "acme" \
        "$(cd "$SB/www/acme" && resolve_profile "$S2")"
  check "W3: cld main overrides both" "" \
        "$(cd "$SB/www/acme" && CLAUDE_PROFILE=main resolve_profile "$S1")"
  state start "$S2" "$SB/www/acme" "" main >/dev/null; state end "$S2" >/dev/null
  check "W4: a session recorded on main stays on main in a mapped folder" "" \
        "$(cd "$SB/www/acme" && resolve_profile "$S2")"
  check "W5: the picker can tag profile sessions (main untagged)" "$S1	dev" "$(state profiles)"

  # a session from before profiles: transcript exists, nothing recorded
  local OLD=33333333-0000-0000-0000-000000000003 ACME_PROJ
  ACME_PROJ="$HOME/.claude/projects/$(cd "$SB/www/acme" && pwd | sed 's/[^a-zA-Z0-9]/-/g')"
  mkdir -p "$ACME_PROJ"
  printf '%s\n' '{"type":"user","message":{"content":"old work"}}' > "$ACME_PROJ/$OLD.jsonl"
  check "W6: an older session with no record resumes on main, not the route" "" \
        "$(cd "$SB/www/acme" && PROJ_DIR="$ACME_PROJ" resolve_profile "$OLD")"

  # the launch paths themselves, not just the resolver
  out=$(cd "$SB/www/acme" && PROJ_DIR="$ACME_PROJ" run_claude "$S1" --resume "$S1" 2>&1)
  check "X1: run_claude resumes on the recorded profile" "1" \
        "$(grep -c "CFG=$PROFILES_ROOT/dev$" <<<"$out")"
  local S4=44444444-0000-0000-0000-000000000004
  (cd "$SB/www/acme" && PROJ_DIR="$ACME_PROJ" run_claude "$S4" --session-id "$S4" >/dev/null 2>&1)
  check "X2: run_claude records a new session's account" "acme" "$(state profile "$S4")"

  # whole-script passthrough: --continue follows the newest session's account,
  # a bare --resume opens our picker instead of claude's account-blind one
  state start "$OLD" "$SB/www/acme" "" dev >/dev/null; state end "$OLD" >/dev/null
  out=$(cd "$SB/www/acme" && CLAUDE_BIN="$SB/bin/claude" bash "$WRAPPER" --continue </dev/null 2>&1)
  check "X3: --continue runs on the newest session's account" "1" \
        "$(grep -c "CFG=$PROFILES_ROOT/dev$" <<<"$out")"
  # sc's bare --resume with a session to recover: Enter resumes it on its account
  out=$( (cd "$SB/www/acme" && printf '\n' | CLAUDE_BIN="$SB/bin/claude" bash "$WRAPPER" --resume) 2>&1)
  check "X4: a recovered bare --resume runs on the session's account" "1" \
        "$(grep -c "CFG=$PROFILES_ROOT/dev$" <<<"$out")"
  # nothing to recover: our picker, never claude's account-blind one
  rm "$HOME/.claude-thread/state.json"
  out=$( (cd "$SB/www/acme" && echo q | CLAUDE_BIN="$SB/bin/claude" bash "$WRAPPER" --resume) 2>&1)
  if grep -q "claude sessions:" <<<"$out" && ! grep -q "CFG=" <<<"$out"; then
    echo "  PASS  X5: a bare --resume with nothing to recover opens our picker"; pass=$((pass+1))
  else echo "  FAIL  X5: bare --resume launched claude directly"; fail=$((fail+1))
    printf '%s\n' "$out" | head -8 | sed 's/^/          /'; fi

  # cld @<account>
  check "Y1: @ takes any unique start of a name" "acme" "$(profile_pick ac 2>/dev/null)"
  check "Y2: @main and @m are the main account" "main main" \
        "$(profile_pick main 2>/dev/null) $(profile_pick m 2>/dev/null)"
  profile_cmd new dev2 >/dev/null
  check "Y3: an exact name wins over a longer one" "dev" "$(profile_pick dev 2>/dev/null)"
  profile_pick de >/dev/null 2>&1; check "Y4: an ambiguous start is refused" "1" "$?"
  profile_pick zz >/dev/null 2>&1; check "Y5: an unknown name is refused" "1" "$?"
  check "Y6: bare @ asks; Enter takes this folder's account" "acme" \
        "$(cd "$SB/www/acme" && printf '\n' | profile_pick '' 2>/dev/null)"
  check "Y7: and a number picks that row (1 = main)" "main" \
        "$(cd "$SB/www/acme" && echo 1 | profile_pick '' 2>/dev/null)"
  out=$(cd "$SB" && CLAUDE_BIN="$SB/bin/claude" bash "$WRAPPER" @ac --print hi </dev/null 2>&1)
  check "Y8: cld @acme launches on acme in an unmapped folder" "1" \
        "$(grep -c "CFG=$PROFILES_ROOT/acme$" <<<"$out")"
  out=$(cd "$SB" && CLAUDE_BIN="$SB/bin/claude" bash "$WRAPPER" @ac agents </dev/null 2>&1)
  check "Y9: cld @acme agents asks acme's own manager, with no launch flags" \
        "CFG=$PROFILES_ROOT/acme|ARG=agents" "$(paste -sd'|' - <<<"$out")"
  out=$(cd "$SB/www/acme" && CLAUDE_CONFIG_DIR=x CLAUDE_BIN="$SB/bin/claude" bash "$WRAPPER" @main stop 1 </dev/null 2>&1)
  check "Y10: cld @main stop goes to main's manager" "CFG=main|ARG=stop|ARG=1" "$(paste -sd'|' - <<<"$out")"

  # cld spawn: queue here, the next new tab in that folder starts it
  local BRIEF="$SB/brief.md" req
  printf 'Review the PR.\nSay `hi` to $USER.\n' > "$BRIEF"
  req() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$SPAWN_DIR/$1.json" "$2"; }
  (cd "$SB/www/acme" && spawn_cmd w1 --brief "$BRIEF" >/dev/null)
  check "Z1: spawn queues on the folder's account" "acme $(cd "$SB/www/acme" && pwd -P)" \
        "$(req w1 profile) $(req w1 cwd)"
  (cd "$SB/www/acme" && CLAUDE_PROFILE=main spawn_cmd w2 --brief "$BRIEF" >/dev/null)
  check "Z2: and on an explicit account" "main" "$(req w2 profile)"
  (cd "$SB" && spawn_cmd w3 --brief "$SB/nope.md" >/dev/null); r1=$?
  : > "$SB/empty.md"; (cd "$SB" && spawn_cmd w3 --brief "$SB/empty.md" >/dev/null); r2=$?
  check "Z3: a missing or empty brief is refused" "1 1" "$r1 $r2"
  (cd "$SB" && spawn_cmd 'Bad Name' --brief "$BRIEF" >/dev/null); r1=$?
  (cd "$SB" && spawn_cmd w1 --brief "$BRIEF" >/dev/null); r2=$?
  check "Z4: a bad name or one already waiting is refused" "1 1" "$r1 $r2"
  check "Z5: another folder's tab takes nothing" "" "$(cd "$SB/www/acme2" && spawn_take)"
  printf 'edited\n' > "$BRIEF"
  # w2 (queued on main, in a folder routed to acme) becomes the oldest, so the
  # launch must take the queued account, not the folder's
  touch -t 202001010000 "$SPAWN_DIR/w2.json"
  out=$(cd "$SB/www/acme" && CLAUDE_BIN="$SB/bin/claude" bash "$WRAPPER" </dev/null 2>&1)
  check "Z6: a new tab here starts the oldest one, named, on its queued account, with the queued brief" \
        "CFG=main|ARG=-n|ARG=w2|ARG=Review the PR.|Say \`hi\` to \$USER." \
        "$(grep -E '^(.*CFG=|ARG=-n$|ARG=w2$|ARG=Review|Say)' <<<"$out" | sed 's/^.*CFG=/CFG=/' | paste -sd'|' -)"
  check "Z7: and it is gone from the queue; the next one waits" "yes no" \
        "$([ -e "$SPAWN_DIR/w1.json" ] && echo yes || echo no) $([ -e "$SPAWN_DIR/w2.json" ] && echo yes || echo no)"
  s=$(grep -A1 '^ARG=--session-id$' <<<"$out" | tail -1 | cut -d= -f2)
  check "Z8: its account is recorded, so a resume stays on it" "main" "$(state profile "$s")"
  (cd "$SB" && CLAUDE_BIN="$SB/bin/claude" bash "$WRAPPER" @dev spawn w9 --brief "$BRIEF" >/dev/null 2>&1)
  check "Z9: cld @dev spawn queues on dev" "dev" "$(req w9 profile)"
  check "Z9b: cld spawn lists what's waiting" "w1 acme|w9 dev" \
        "$(cd "$SB" && spawn_cmd 2>&1 | awk '{print $1, $2}' | sort | paste -sd'|' -)"
  (cd "$SB" && spawn_cmd --cancel w9 >/dev/null)
  check "Z10: --cancel removes it" "no" "$([ -e "$SPAWN_DIR/w9.json" ] && echo yes || echo no)"
  rm -rf "$SB"
}

# ── quota (statusline cache → cld quota) ───────────────────────────────────
quota_tests() {
  local SB; SB=$(mktemp -d "$ORIG_HOME/.ct-test.XXXXXX"); export HOME="$SB/home"
  mkdir -p "$HOME/.claude" "$SB/bin"
  cat > "$SB/bin/claude" <<'EOF'
#!/bin/bash
if [ "$1" = auth ] && [ "$2" = status ]; then
  # a distinct email per account: quota --pick skips a profile whose email
  # matches main's (signed in to main's own account), and two missing emails match
  if [ -z "${CLAUDE_CONFIG_DIR:-}" ]; then echo '{"loggedIn": true, "email": "main@test"}'
  elif [ -e "$CLAUDE_CONFIG_DIR/.loggedin" ]; then
    echo "{\"loggedIn\": true, \"email\": \"$(basename "$CLAUDE_CONFIG_DIR")@test\"}"
  else echo '{"loggedIn": false}'; fi
  exit 0
fi
# the probe: log which account ran, answer with a rate_limit_event like the real one
if [ "$1" = -p ]; then
  echo "${CLAUDE_CONFIG_DIR:-main}" >> "$PROBE_LOG"
  # an account whose plan ended: a result with an error, no rate_limit_event
  [ -n "${PROBE_DEAD:-}" ] && { echo '{"type":"result","is_error":true}'; exit 1; }
  printf '{"type":"system"}\n{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","unifiedWindows":{"seven_day":{"utilization":%s,"resetsAt":%s}}}}\n{"type":"result"}\n' \
    "${PROBE_UTIL:-0.3}" "$(( $(date +%s) + 7200 ))"
fi
EOF
  chmod +x "$SB/bin/claude"
  awk '/^# ── account commands/{exit} {print}' "$WRAPPER" > "$SB/lib.sh"
  # shellcheck disable=SC1090
  . "$SB/lib.sh"
  CLAUDE_BIN="$SB/bin/claude"
  export PROBE_LOG="$SB/probes"; : > "$PROBE_LOG"
  local SL; SL="$(dirname "$WRAPPER")/statusline.sh"
  local later=$(( $(date +%s) + 3600 )) past=$(( $(date +%s) - 60 ))
  mkdir -p "$PROFILES_ROOT/dev"; : > "$PROFILES_ROOT/dev/.loggedin"

  # usage <dir> <7d%> [resets_at] — the statusline writes the cache. A stray
  # five_hour window in the input must not affect the pick (that limit is gone).
  usage() {
    printf '{"rate_limits":{"five_hour":{"used_percentage":99,"resets_at":%s},"seven_day":{"used_percentage":%s,"resets_at":%s}}}' \
      "$later" "$2" "${3:-$later}" | CLAUDE_CONFIG_DIR="$1" "$SL" >/dev/null
  }
  usage "$PROFILES_ROOT/dev" 41.5
  check "Q1: statusline caches the 7-day window in that account's folder" "41.5" \
        "$(python3 -c "import json;print(json.load(open('$PROFILES_ROOT/dev/usage.json'))['seven_day']['used_percentage'])")"
  check "Q1b: and drops the 5-hour window" "no" \
        "$(python3 -c "import json;print('yes' if 'five_hour' in json.load(open('$PROFILES_ROOT/dev/usage.json')) else 'no')")"
  echo '{"model":{"display_name":"x"}}' | CLAUDE_CONFIG_DIR="$HOME/.claude" "$SL" >/dev/null
  check "Q2: no rate_limits in the input → no cache written" "no" \
        "$([ -e "$HOME/.claude/usage.json" ] && echo yes || echo no)"

  usage "$HOME/.claude" 10
  check "Q3: a profile with headroom wins over main" "dev" "$(quota_cmd --pick)"
  usage "$PROFILES_ROOT/dev" 95
  check "Q4: a profile past the limit loses to main" "main" "$(quota_cmd --pick)"
  check "Q4b: fresh readings are not re-probed" "0" "$(wc -l < "$PROBE_LOG" | tr -d ' ')"
  usage "$PROFILES_ROOT/dev" 95 "$past"
  check "Q5: without a probe, a window past its resets_at counts as empty" "dev" \
        "$(quota_cmd --pick --no-probe)"
  check "Q5b: a reading older than its reset is re-probed, once" "$PROFILES_ROOT/dev" \
        "$(quota_cmd --pick >/dev/null; cat "$PROBE_LOG")"
  check "Q5c: and the fresh reading replaces it" "30.0" \
        "$(python3 -c "import json;print(json.load(open('$PROFILES_ROOT/dev/usage.json'))['seven_day']['used_percentage'])")"
  usage "$PROFILES_ROOT/dev" 10 "$past"
  check "Q5d: a re-probe that finds the new window full is respected" "main" \
        "$(PROBE_UTIL=0.95 quota_cmd --pick)"
  : > "$PROBE_LOG"
  rm "$PROFILES_ROOT/dev/.loggedin"
  check "Q6: a logged-out profile is never picked" "main" "$(quota_cmd --pick)"
  : > "$PROFILES_ROOT/dev/.loggedin"; usage "$PROFILES_ROOT/dev" 99; usage "$HOME/.claude" 97
  check "Q7: everything full → none" "none" "$(quota_cmd --pick)"
  rm "$PROFILES_ROOT/dev/usage.json"
  check "Q8: a profile with no reading yet still beats main" "dev" "$(quota_cmd --pick --no-probe)"
  check "Q9: the table names every account" "2" "$(quota_cmd --no-probe | grep -cE '^(main|dev) ')"
  check "Q10: the table shows main's next reset with a countdown" "1" \
        "$(quota_cmd --no-probe | grep -E '^main ' | grep -cE '\(in 0h 5[0-9]m\)')"
  usage "$HOME/.claude" 50 "$past"
  check "Q11: a passed reset says so" "1" "$(quota_cmd --no-probe | grep -E '^main ' | grep -c 'already reset')"
  check "Q11b: --no-probe never runs an agent" "0" "$(wc -l < "$PROBE_LOG" | tr -d ' ')"
  usage "$HOME/.claude" 50   # fresh again, so only dev's missing reading is probed below

  # dev has no reading here: the probe fills it
  check "Q12: a missing reading is probed and picked" "dev" "$(quota_cmd --pick)"
  check "Q13: the probe's 7-day utilization is cached as a %" "30.0" \
        "$(python3 -c "import json;print(json.load(open('$PROFILES_ROOT/dev/usage.json'))['seven_day']['used_percentage'])")"
  check "Q14: the probe ran once, on that account's config dir" "$PROFILES_ROOT/dev" "$(cat "$PROBE_LOG")"
  quota_cmd >/dev/null
  check "Q15: an account with a reading is not probed again" "1" "$(wc -l < "$PROBE_LOG" | tr -d ' ')"
  rm "$PROFILES_ROOT/dev/usage.json"
  check "Q16: a probe that reports the limit hit is respected" "main" "$(PROBE_UTIL=1 quota_cmd --pick)"
  rm "$PROFILES_ROOT/dev/usage.json" "$PROFILES_ROOT/dev/.loggedin"; : > "$PROBE_LOG"
  quota_cmd >/dev/null
  check "Q17: a logged-out profile is never probed" "0" "$(wc -l < "$PROBE_LOG" | tr -d ' ')"
  : > "$PROFILES_ROOT/dev/.loggedin"; usage "$HOME/.claude" 50
  usage "$PROFILES_ROOT/dev" 10 "$past"
  check "Q18: a profile whose probe fails is not picked (plan ended)" "main" \
        "$(PROBE_DEAD=1 quota_cmd --pick)"
  check "Q18b: the table says why" "1" \
        "$(PROBE_DEAD=1 quota_cmd | grep -E '^dev ' | grep -c 'check failed')"
  rm "$PROFILES_ROOT/dev/usage.json"
  check "Q18c: nor one with no reading whose probe fails" "main" "$(PROBE_DEAD=1 quota_cmd --pick)"
  check "Q18d: once a probe works again it is picked" "dev" "$(quota_cmd --pick)"
  rm -rf "$SB"; export HOME="$ORIG_HOME"; unset PROBE_LOG
}

# ── usage (forwards to agent-top) ──────────────────────────────────────────
usage_tests() {
  local SB; SB=$(mktemp -d "$ORIG_HOME/.ct-test.XXXXXX")
  mkdir -p "$SB/bin"
  # a stand-in agent-top that echoes what it was given
  printf '#!/bin/bash\necho "agent-top $*"\n' > "$SB/bin/agent-top"
  chmod +x "$SB/bin/agent-top"
  awk '/^# ── account commands/{exit} {print}' "$WRAPPER" > "$SB/lib.sh"
  # shellcheck disable=SC1090
  . "$SB/lib.sh"
  check "K1: cld usage forwards every argument to agent-top usage" "agent-top usage 7d --by account" \
        "$(PATH="$SB/bin:$PATH" usage_cmd 7d --by account)"
  check "K2: without agent-top it says so and fails" "1" \
        "$(PATH=/usr/bin:/bin usage_cmd >/dev/null 2>&1; echo $?)"
  rm -rf "$SB"
}

# ── cld ps: listing and ending cld's tmux sessions ─────────────────────────
# On a private tmux server (-L), never the desk one. Fake claudes: argv0
# "claude", like the real process. polite exits on SIGTERM; stubborn ignores it.
ps_tests() {
  local SB REAL; SB=$(mktemp -d)
  REAL=$(command -v tmux 2>/dev/null || echo /opt/homebrew/bin/tmux)
  [ -x "$REAL" ] || { echo "  SKIP  ps tests: no tmux"; return; }
  mkdir -p "$SB/bin"
  printf '#!/bin/bash\nexec %s -L %s "$@"\n' "$REAL" "cldtest-$$" > "$SB/bin/tmux"
  chmod +x "$SB/bin/tmux"
  printf '#!/bin/bash\n(exec -a claude sleep 9999)\n' > "$SB/polite"
  printf 'trap "" TERM\nwhile :; do sleep 1; done\n' > "$SB/ignore"
  printf '#!/bin/bash\n(exec -a claude bash %s)\n' "$SB/ignore" > "$SB/stubborn"
  chmod +x "$SB/polite" "$SB/stubborn"
  local T="$SB/bin/tmux"
  "$T" new-session -d -s cld-polite -c / "$SB/polite"
  "$T" set-option -t cld-polite @cld_dir /tmp/p
  "$T" new-session -d -s cld-stubborn -c / "$SB/stubborn"
  "$T" set-option -t cld-stubborn @cld_dir /tmp/s
  "$T" new-session -d -s cld-untagged -c / "sleep 9999"   # not made by cld
  "$T" new-session -d -s other -c / "sleep 9999"
  "$T" set-option -t other @cld_dir /tmp/o                 # not named cld-*
  sleep 0.5
  awk '/^# ── account commands/{exit} {print}' "$WRAPPER" > "$SB/lib.sh"
  # shellcheck disable=SC1090
  . "$SB/lib.sh"
  local out
  out=$(PATH="$SB/bin:$PATH" TMUX= ps_cmd)
  check "P1: lists only sessions cld made (cld-* and tagged)" "2" "$(printf '%s\n' "$out" | grep -c ' idle ')"
  out=$(PATH="$SB/bin:$PATH" TMUX= ps_cmd sweep)
  check "P2: a 24h sweep leaves fresh sessions alone" "STATUS: ok — ended 0 of 2 cld sessions" \
        "$(printf '%s\n' "$out" | tail -1)"
  out=$(PATH="$SB/bin:$PATH" TMUX= ps_cmd sweep --hours 0 --dry-run)
  check "P3: --dry-run ends nothing" "4" "$("$T" ls 2>/dev/null | wc -l | tr -d ' ')"
  out=$(PATH="$SB/bin:$PATH" TMUX= ps_cmd sweep --hours 0)
  check "P4: SIGTERM ends a claude that exits; its session closes" "no" \
        "$("$T" has-session -t =cld-polite 2>/dev/null && echo yes || echo no)"
  check "P5: a claude that ignores SIGTERM is left running, reported partial" \
        "yes|STATUS: partial — ended 1 of 2 cld sessions, 1 left running" \
        "$("$T" has-session -t =cld-stubborn 2>/dev/null && echo yes || echo no)|$(printf '%s\n' "$out" | tail -1)"
  check "P6: sessions cld didn't make are never touched" "yes yes" \
        "$("$T" has-session -t =cld-untagged && echo yes) $("$T" has-session -t =other && echo yes)"
  check "P7: end refuses an unknown session" "1" \
        "$(PATH="$SB/bin:$PATH" TMUX= ps_cmd end 9 >/dev/null; echo $?)"
  "$T" kill-server 2>/dev/null
  rm -rf "$SB"
}

# ── a Zed tab reattaches its own tmux session ──────────────────────────────
# Zed restart: tmux keeps Claude running, the restored tab runs cld again with
# its old terminal_id. It must go straight back to the conversation it held,
# not stop at the "which session?" prompt (2026-12-20: every tab stopped there).
# Private tmux server; a stub tmux records attach-session instead of attaching.
reattach_tests() {
  local SB REAL; SB=$(mktemp -d); export HOME="$SB/home"
  REAL=$(command -v tmux 2>/dev/null || echo /opt/homebrew/bin/tmux)
  [ -x "$REAL" ] || { echo "  SKIP  reattach tests: no tmux"; return; }
  mkdir -p "$SB/bin" "$HOME/.claude-thread" "$SB/proj"
  local SOCK="cldtest-r$$" U1=cccccccc-0000-0000-0000-000000000003 U2=dddddddd-0000-0000-0000-000000000004
  printf '#!/bin/bash\nexec %s -L %s "$@"\n' "$REAL" "$SOCK" > "$SB/bin/tmux"
  printf '#!/bin/bash\n[ "$1" = attach-session ] && { echo "ATTACH $*"; exit 0; }\nexec %s -L %s "$@"\n' \
    "$REAL" "$SOCK" > "$SB/bin/tmux-stub"
  # a fake claude like cld's: a child of the pane's shell, args "claude … --resume <uuid>"
  printf 'while :; do sleep 1; done\n' > "$SB/loop"
  printf '#!/bin/bash\n(exec -a claude bash %s --resume "$1")\n' "$SB/loop" > "$SB/fake"
  chmod +x "$SB/bin/tmux" "$SB/bin/tmux-stub" "$SB/fake"
  local T="$SB/bin/tmux" P; P=$(cd "$SB/proj" && pwd -P)
  "$T" new-session -d -s cld-mine -c "$P" "$SB/fake $U1"
  "$T" set-option -t cld-mine @cld_dir "$P"
  "$T" new-session -d -s cld-other -c "$P" "$SB/fake $U2"
  "$T" set-option -t cld-other @cld_dir "$P"
  sleep 0.5
  local f
  for f in state tmux_session_of uuid_in_session tmux_hop; do
    awk -v f="$f" '$0 ~ "^" f "\\(\\) \\{" {p=1} p {print} p && /^\}$/ {exit}' "$WRAPPER" >> "$SB/lib.sh"
  done
  # shellcheck disable=SC1090
  . "$SB/lib.sh"
  local TMUX_BIN="$SB/bin/tmux-stub" TERMINAL_ID=tab-1 out
  # seed: both conversations known, tab-1 last showed U1
  python3 - "$U1" "$U2" "$P" <<'EOF'
import json, os, sys, time
u1, u2, cwd = sys.argv[1:]
p = os.path.expanduser("~/.claude-thread/state.json")
s = {u: {"cwd": cwd, "status": "ended", "pid": 999999, "last_used": time.time()} for u in (u1, u2)}
json.dump({"sessions": s, "threads": {"tab-1": {"session": u1, "cwd": cwd, "updated": time.time()}}},
          open(p, "w"))
EOF
  check "RA1: state live — the tab's conversation, running now" "$U1" "$(state live tab-1)"
  check "RA2: state live — nothing for an unknown tab" "" "$(state live tab-9)"
  out=$(cd "$P" && TMUX= tmux_hop </dev/null)
  check "RA3: a restored tab reattaches its own session, no prompt" \
        "ATTACH attach-session -t =cld-mine" "$out"
  "$T" kill-session -t =cld-mine
  sleep 0.3
  check "RA4: state live — empty once that conversation stopped" "" "$(state live tab-1)"
  out=$(cd "$P" && TMUX= tmux_hop </dev/null)
  check "RA5: its conversation gone, the tab offers the others instead" "yes" \
        "$(printf '%s\n' "$out" | grep -q 'still running in this folder' && echo yes)"
  out=$(cd "$P" && TMUX= tmux_hop <<< "")
  check "RA6: picking one from the list attaches it" "ATTACH attach-session -t =cld-other" \
        "$(printf '%s\n' "$out" | grep -o 'ATTACH.*')"
  check "RA7: …and binds the tab to it, so the next restart skips the prompt" "$U2" "$(state live tab-1)"
  TERMINAL_ID=""
  out=$(cd "$P" && TMUX= tmux_hop </dev/null)
  check "RA8: a tab with no terminal_id still gets the list" "yes" \
        "$(printf '%s\n' "$out" | grep -q 'still running in this folder' && echo yes)"
  "$T" kill-server 2>/dev/null
  rm -rf "$SB"
}

# ── a claude that switched conversation inside Claude (/resume, /clear) ────
# Its argv still names the one it started with; Claude's registry
# (~/.claude/sessions/<pid>.json) names the one it is on now. cld must follow
# the registry (2026-12-20, wh-manager: three live claudes had switched).
switch_tests() {
  local SB REAL; SB=$(mktemp -d); export HOME="$SB/home"
  REAL=$(command -v tmux 2>/dev/null || echo /opt/homebrew/bin/tmux)
  [ -x "$REAL" ] || { echo "  SKIP  switch tests: no tmux"; return; }
  mkdir -p "$SB/bin" "$HOME/.claude-thread" "$HOME/.claude/sessions" "$SB/proj"
  local SOCK="cldtest-s$$" U1=eeeeeeee-0000-0000-0000-000000000005 U2=ffffffff-0000-0000-0000-000000000006
  printf '#!/bin/bash\nexec %s -L %s "$@"\n' "$REAL" "$SOCK" > "$SB/bin/tmux"
  printf 'while :; do sleep 1; done\n' > "$SB/loop"
  printf '#!/bin/bash\n(exec -a claude bash %s --resume "$1")\n' "$SB/loop" > "$SB/fake"
  chmod +x "$SB/bin/tmux" "$SB/fake"
  local T="$SB/bin/tmux" P; P=$(cd "$SB/proj" && pwd -P)
  "$T" new-session -d -s cld-sw -c "$P" "$SB/fake $U1"
  sleep 0.5
  local pane cpid
  pane=$("$T" display-message -p -t "=cld-sw:" '#{pane_pid}')
  cpid=$(pgrep -P "$pane" -f '^claude ' | head -1)
  local f
  for f in state tmux_session_of uuid_in_session watch_switch; do
    awk -v f="$f" '$0 ~ "^" f "\\(\\) \\{" {p=1} p {print} p && /^\}$/ {exit}' "$WRAPPER" >> "$SB/lib.sh"
  done
  # shellcheck disable=SC1090
  . "$SB/lib.sh"
  local TMUX_BIN="$T"
  # cld launched U1 in this pane (the pane's process is the wrapper), tab-1 shows it
  python3 - "$U1" "$P" "$pane" <<'EOF'
import json, os, sys, time
u1, cwd, pane = sys.argv[1], sys.argv[2], int(sys.argv[3])
p = os.path.expanduser("~/.claude-thread/state.json")
json.dump({"sessions": {u1: {"cwd": cwd, "status": "running", "pid": pane,
                             "last_used": time.time(), "profile": "dev"}},
           "threads": {"tab-1": {"session": u1, "cwd": cwd, "updated": time.time()}}},
          open(p, "w"))
EOF
  check "SW1: before a switch, argv decides: U1 is in the session" "$U1" "$(uuid_in_session cld-sw)"
  # now Claude records that this process moved to U2
  printf '{"sessionId": "%s"}\n' "$U2" > "$HOME/.claude/sessions/$cpid.json"
  check "SW2: the session now holds U2" "$U2" "$(uuid_in_session cld-sw)"
  check "SW3: U2 is found in its tmux session; U1 is not" "cld-sw|" \
        "$(tmux_session_of "$U2")|$(tmux_session_of "$U1")"
  check "SW4: the tab follows the switch" "$U2" "$(state live tab-1)"
  local js; js="$HOME/.claude-thread/state.json"
  check "SW5: state moved: U1 ended, U2 running on the same account" "ended running dev" \
        "$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["sessions"]; print(s[sys.argv[2]]["status"], s[sys.argv[3]]["status"], s[sys.argv[3]].get("profile"))' "$js" "$U1" "$U2")"
  kill "$cpid" 2>/dev/null; "$T" kill-server 2>/dev/null
  sleep 0.3
  check "SW6: cut off now → restore offers U2, not U1" "$U2" "$(state interrupted | cut -f1)"
  # a clean exit: run_claude ends the id it launched (U1); U2 must end with it
  # (the wrapper is alive when it calls end: stand in with this shell's pid)
  python3 - "$js" "$U1" "$U2" "$$" <<'EOF'
import json, sys
p, u1, u2, w = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
st = json.load(open(p))
st["sessions"][u1]["pid"] = w
st["sessions"][u2].update(status="running", pid=w)
st["sessions"][u2].pop("interrupted", None); json.dump(st, open(p, "w"))
EOF
  state end "$U1" >/dev/null
  check "SW7: ending the launched id also ends what it switched to" "" "$(state interrupted)"

  # switch, then quit before any state call: the registry file is gone, only
  # the watcher's copy (seen/<wrapper pid>) knows. U3 has no record at all yet.
  local U3=99999999-0000-0000-0000-000000000009
  python3 - "$js" "$U1" "$$" <<'EOF'
import json, sys
p, u1, w = sys.argv[1], sys.argv[2], int(sys.argv[3])
st = json.load(open(p))
st["sessions"][u1].update(status="running", pid=w, profile="dev")
json.dump(st, open(p, "w"))
EOF
  mkdir -p "$HOME/.claude-thread/seen"
  printf '%s\n' "$U3" > "$HOME/.claude-thread/seen/$$"
  state end "$U1" >/dev/null
  check "SW8: a switch then a clean quit records the new one, on the same account, ended" \
        "ended dev no" \
        "$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["sessions"][sys.argv[2]]; print(s["status"], s.get("profile"), "yes" if "interrupted" in s else "no")' "$js" "$U3")"
  check "SW9: …and clears the watcher's file" "no" \
        "$([ -e "$HOME/.claude-thread/seen/$$" ] && echo yes || echo no)"

  # the same, but the wrapper died too (Zed quit): restore must offer U3
  local U4=88888888-0000-0000-0000-000000000008 dead
  bash -c 'exit 0' & dead=$!; wait "$dead"
  python3 - "$js" "$U1" "$dead" <<'EOF'
import json, sys
p, u1, w = sys.argv[1], sys.argv[2], int(sys.argv[3])
st = json.load(open(p))
st["sessions"][u1].update(status="running", pid=w)
json.dump(st, open(p, "w"))
EOF
  printf '%s\n' "$U4" > "$HOME/.claude-thread/seen/$dead"
  check "SW10: cut off after a switch → restore offers the one it switched to" "$U4" \
        "$(state interrupted | cut -f1)"

  # the watcher: a wrapper whose child has a registry file gets it copied
  printf 'sleep 30 & wait\n' > "$SB/wrap"
  bash "$SB/wrap" & local W=$!
  sleep 0.3
  local kid; kid=$(pgrep -P "$W" | head -1)
  printf '{"sessionId":"%s"}\n' "$U2" > "$HOME/.claude/sessions/$kid.json"
  watch_switch "$W" & local WS=$!
  sleep 6
  check "SW11: the watcher copies the conversation the child is on" "$U2" \
        "$(cat "$HOME/.claude-thread/seen/$W" 2>/dev/null)"
  printf '{"sessionId":"%s"}\n' "$U3" > "$HOME/.claude/sessions/$kid.json"
  sleep 5.5
  check "SW11b: …and a later switch too" "$U3" "$(cat "$HOME/.claude-thread/seen/$W" 2>/dev/null)"
  kill "$kid" "$W" 2>/dev/null; wait "$W" 2>/dev/null
  sleep 5.5
  check "SW12: the watcher stops once its wrapper is gone" "no" \
        "$(kill -0 "$WS" 2>/dev/null && echo yes || echo no)"
  kill "$WS" 2>/dev/null
  rm -rf "$SB"
}

echo "── $WRAPPER ──"
state_tests
lazy_tests
project_tests
profile_tests
quota_tests
usage_tests
ps_tests
reattach_tests
switch_tests
echo "  → $pass passed, $fail failed"
exit $((fail > 0))
