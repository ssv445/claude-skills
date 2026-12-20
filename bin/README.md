# bin — helper scripts (not skills)

Plain scripts, symlink into `~/.local/bin`. Not Claude Code skills.

- **`claude-thread`** — session picker/resume wrapper (below)
- **`statusline.sh`** — Claude Code statusline hook (bottom)

---

## claude-thread

Bash wrapper around `claude` that adds the session management the terminal hosts lack:
menu to resume/archive/delete sessions per project, auto-resume on terminal recreation,
one state file tracking which session runs where.

## What it does

- **Source of truth**: claude's own `~/.claude/projects/<encoded-cwd>/*.jsonl` — no duplicate DB
- **Picker menu**: `Enter`=new, `<n>`=resume, `a<n>`=archive, `d<n>`=delete, `l`=archived/restore, `m`=show all, `q`=shell
- **Auto-resume**: recreated terminal claims the most recent free session for that cwd (2s countdown, any key = menu). PID-tracked in `~/.claude-thread/state.json` (flock'd) so parallel terminals never grab the same session
- **New sessions** get a pre-generated UUID via `claude --session-id` — tracked from birth
- **Filters**: hides `claude -p`/SDK sessions (entrypoint `sdk-cli`), empty sessions; previews skip caveat/slash-command noise; list capped at 15 (`m` = all)
- **Terminal title** = `<worktree>:<branch>` (understands Zed's `<base>/<name>/<repo>` worktree layout)
- **Archive** = move jsonl to `~/.claude-thread/archived/<encoded-cwd>/` — hidden from claude, restorable
- **Default flags**: `--dangerously-skip-permissions`, plus `--remote-control` on the main account only; extra flags via `CLAUDE_THREAD_ARGS`; binary via `CLAUDE_BIN`

## Accounts (profiles)

Run some work on another Claude subscription while keeping one setup. A profile is a
`CLAUDE_CONFIG_DIR` at `~/.claude-profiles/<name>`: it owns its login and per-process state,
and symlinks everything else (`CLAUDE.md`, settings, skills, plugins, memory, `projects/`)
to `~/.claude`. That is the layout Maestro documents for multi-account Claude Code.
Transcripts from every account still land in `~/.claude/projects`.

```bash
cld profile new shyam-dev
cld profile login shyam-dev                       # browser: sign in with THAT account
cld profile map shyam-dev '~/www/worktrees/*'     # folder or glob; longest route wins
cld profile list                                  # profiles, login state, routes
cld main                                          # force the main account here
cld @sun                                          # that account here (any unique start of its name)
cld @                                             # pick the account from a list
cld @sun --bg -n worker "<task>"                  # background agent on that account
cld @sun agents | attach <id> | logs <id> | stop <id>   # that account's background agents
cld ask "where is the Q3 pricing artifact?"       # read-only answer from main
cld usage [7d] [--by account|model]               # = agent-top usage: tokens + API-$ per project
cld quota                                         # each account's 7-day usage + next reset
                                                  #   (probes an account with no reading; --no-probe)
cld @"$(cld quota --pick)" --bg -n job "<task>"   # run on the account with headroom
cld spawn reviewer --brief .tmp/briefs/reviewer.md     # queue a long-lived agent here
cld @sun spawn reviewer --brief …                 # …on another account
cld spawn                                         # what's waiting (--cancel <name>)
cld ps                                            # cld sessions running in the desk tmux: idle, unseen, MB
cld ps end 2 3                                    # end those (SIGTERM; conversation stays resumable)
cld ps sweep [--hours 24] [--dry-run]             # by hand: end unseen ones idle that long
```

**Zed restart.** Quitting Zed leaves every front session running in tmux. When Zed
restores a tab, cld looks up the conversation that tab last showed (by Zed's
`terminal_id`) and, if it is still running, reattaches straight to it with no prompt.
Otherwise it lists that folder's unseen sessions; the one you pick becomes the tab's own,
so the next restart brings it back by itself. A Mac restart ends tmux too; `cld restore`
brings those sessions back.

**Switched conversations.** `/resume` or `/clear` inside Claude moves a running process to
another conversation, but its command line still names the first one. cld goes by
Claude's own registry (`~/.claude/sessions/<pid>.json`, `sessionId`), so restore, the tab
binding and "already running" all follow the conversation the process is on now. Claude
deletes that file when it exits, so while claude runs, cld copies the id every 5 s to
`~/.claude-thread/seen/<wrapper pid>`; a switch followed by a quit is still recorded.

**Idle sessions.** Front sessions live in tmux, so closing a tab leaves Claude running
(~300-500 MB each). `cld ps sweep` ends the ones no terminal is showing that have had no
output or input for 24 hours. It never runs on its own: Shyam decided against an
automatic sweep (2026-12-18), so don't schedule it. Ending sends SIGTERM rather than typing `/exit`, because keys sent into a pane nobody watches
could answer a dialog waiting there. A claude that ignores SIGTERM is reported and left
running. Only sessions cld made (`cld-*`, tagged `@cld_dir`) are touched.

**Spawned agents.** `cld spawn` queues a named agent for the current folder, with the
brief copied in. The next terminal thread you open in that folder (`cmd-n`) starts it
as a normal `cld` tab, so it has no idle limit, Zed restores it, and other agents reach
it by name through `ListAgents`/`SendMessage`. cld can't open the tab itself: Zed has no
command, link or extension API that starts a terminal thread.

- **New sessions** take the profile their folder maps to. **Resumed sessions** keep the
  account they started on, recorded in `state.json`. A remap never moves old sessions.
  `cld main`, `cld @<name>` or `CLAUDE_PROFILE=<name|main>` overrides both.
- **Quota.** No CLI reports claude.ai usage, so `statusline.sh` caches the 7-day
  `rate_limits` window Claude Code hands it into `<config dir>/usage.json` (percentage and
  reset time only; the 5-hour limit is gone, so it's ignored). A reading is as fresh as
  that account's last status-line render (background agents likely have none, so they may
  not refresh it). `--pick` prints the logged-in profile with the most headroom (under
  90%, `CLAUDE_QUOTA_LIMIT` to change), else `main`, else `none`. A logged-in account with
  no reading, or a reading older than its window's `resets_at`, gets **probed**:
  one Haiku message with no tools (`-p --output-format stream-json`), whose
  `rate_limit_event` carries the 7-day utilization — about $0.01, or $0 when the account is
  already at its limit. `--no-probe` skips it. If the probe fails, a missing reading
  stays `?` and a reset window counts as 0% (both treated as usable). Transcripts never record rate limits, so these two are the only sources. A
  usage-limit error is still the backstop.
- **Remote Control stays on main.** Profile launches drop `--remote-control` and pass
  `remoteControlAtStartup: false` through `--settings`, because the shared `settings.json` turns it on.
- **MCP servers come from main.** Each launch passes main's user servers, plus main's
  servers for that folder, through `--mcp-config`. Add a server once, on main.
- **Folder trust comes from main.** If main trusts the launch folder (or a parent of it),
  the launch marks that folder trusted in the profile's `.claude.json`, so a profile never
  re-asks. Trust a folder once, on main.
- **Agents talk across accounts.** `sessions/` (the local peer registry) is shared, so
  `ListAgents` and `SendMessage` reach agents on every profile over local sockets.
  `claude agents` and background-agent control stay per account.
- Not shared, per profile: `.claude.json` (login), `daemon/`, `jobs/`, `teams/`,
  `history.jsonl`, caches. Claude.ai-side things are per account: artifacts, connectors,
  Remote Control and the "Help improve Claude" setting. Turn that setting off in each account.
- A logged-out profile refuses to launch and names the command that fixes it.

## Install

Symlink so this repo copy stays the single source of truth (edits go live everywhere, git tracks real content):

```bash
ln -sf "$(pwd)/claude-thread" ~/.local/bin/claude-thread   # run from this dir
```

Or a standalone copy if you don't want the repo dependency:

```bash
cp claude-thread ~/.local/bin/claude-thread && chmod +x ~/.local/bin/claude-thread
```

## Host integrations

**Zed Terminal Threads** (`~/.config/zed/settings.json`):
```json
{ "agent": { "terminal_init_command": "$HOME/.local/bin/claude-thread" } }
```
Runs in every new terminal thread AND when Zed recreates saved threads on project reopen — that's the resume path.

**super.engineering** (`~/.superconductor/settings.json` → `tools.claude.command`):
```json
"/Users/<you>/.local/bin/claude-thread"
```
sc's wrapper override dispatch execs claude-thread with sc's args; PATH resolves `claude` back through sc's own wrapper so sc hook injection stays intact. sc-aware behavior: `--session-id`/`--resume <id>` pass through (tracked); bare `--resume` (sc forgot the tab) auto-resumes from state. NOTE: sc flushes settings.json on quit — edit the file only while sc is NOT running (see `~/.claude-thread/patch-sc-setting.sh` pattern: detached watcher patches after quit).

**Any terminal**: just run `claude-thread` in a project dir.

## statusline.sh (bonus)

Standalone Claude Code statusline hook (two lines: model / project / worktree / git, then context bar / cost / duration / diff). Self-contained, no tmux, requires `jq`. Modernized from claude-wormhole.

```bash
ln -sf "$(pwd)/statusline.sh" ~/.local/bin/statusline
```
```json
// ~/.claude/settings.json
{ "statusLine": { "type": "command", "command": "/Users/<you>/.local/bin/statusline" } }
```
