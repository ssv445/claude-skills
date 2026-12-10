---
name: chrome-wrapper
description: Use when an agent needs the real internet through a logged-in browser — dashboards, consoles, accounts, research, scraping — via a chrome-wrapper identity driven by agent-browser over CDP. Covers taking your own window, keeping the CDP attach alive, daemon lifetime, and diagnosing a logged-out identity. Not for testing your own projects (use plain agent-browser).
---

# chrome-wrapper — driving a persistent Chrome identity

`chrome-wrapper` (see `bin/install-chrome-wrapper.md`) manages isolated Chrome **identities**: one identity = one set of logins, its own profile, its own fixed CDP port, its own macOS app. You drive one with `agent-browser --cdp <port>`.

## Which browser

| Pointing at | Use | Why |
|---|---|---|
| Your own project (localhost, preview/staging, e2e, build screenshots) | plain `agent-browser` | Throwaway logged-out profile: no user cookies leak into a test, no test mutates real sessions. |
| The real internet (logged-in accounts, dashboards, research, scraping) | `chrome-wrapper-<identity>` | Logins persist, headless-safe (works under `claude -p`), never touches the user's daily Chrome. |

## The recipe — always your own session and your own window

```bash
PORT=$(chrome-wrapper-<identity> --port); S="job-$$"
W=$(chrome-wrapper-<identity> --window "$S")                   # NEW minimized window, yours alone, session bound, pages see it as visible
agent-browser --session "$S" --cdp "$PORT" open https://…      # navigates YOUR tab
chrome-wrapper-<identity> --close-window "$W"                  # done: closes your window and every tab in it
```

**Why a window, not `tab new`.** `agent-browser tab new` opens in whichever window Chrome last focused — measured: the user's own — so parallel agents' tabs pile into one window and get closed, refocused and navigated by each other. Never reuse a window or tab you did not open.

**One tab, navigated.** Stay in your one tab and move with `open <url>` (read a link's `href`, then `open` it). Never `tab new` or `click --new-tab` — measured: from a minimized window the new tab lands in the user's window, outside what `--close-window` cleans up. Need two pages at once? Open a second `--window` with a second session.

**Why minimized.** Agent windows stay out of the user's way. open, click, eval, snapshot and screenshot all work in a minimized window and leave it minimized. `--window "$S"` binds your session to the new tab quietly, without activating it. Never bind with `agent-browser … tab <id>` yourself, and never switch tabs: activating a tab un-minimizes the window, takes the user's keyboard focus away from their own app, and drops a stray blank tab into another window (measured: ~4.8s of stolen focus per bind). If `--window` warns `quiet bind failed`, it fell back to that bind: say so in your report. Off-screen placement doesn't work: macOS clamps the window onto whatever display sits there.

**Why pages still see it as visible.** Minimized alone, a page reads `document.visibilityState` "hidden": timers drop to ~1/s, animation frames stop, and video never starts (measured on YouTube: 0s of playback in 10s). Instagram, YouTube and Google Ads stall that way. So `--window` also starts a small keeper process that holds Chrome's focus emulation on your tab: the page reads "visible" and `hasFocus()` true, and plays and loads at full speed (measured: 10s of playback in 10s, on YouTube and on Instagram Reels). It is page-side only; the user's keyboard focus stays in their own app. The keeper survives navigation and exits when you `--close-window`.

**Muted (2026-12-07).** The same keeper mutes your window so background work never makes noise on the user's machine: every `<video>`/`<audio>` is forced muted (it keeps playing, so pages behave as before; a player may show its muted icon), Web Audio is silenced, and spoken text (`speechSynthesis`) runs at volume 0 with its start/end events intact (2026-12-10). It covers the first tab, tabs and popups opened from it, and their iframes (an embedded YouTube player included). The user's own windows of the same identity are not touched. Don't unmute anything. If the user asks to hear a page, tell them; Chrome has no per-tab unmute we can drive.

If `--window` warns `continuing without focus emulation or mute`, the window still works but pages see it as hidden and play sound — expect media and heavy apps to stall, and say so in your report.

**Always close it.** Run `--close-window` when you finish, including on failure — a leaked window is clutter the user has to clean up. `--close-window` only closes windows `--window` opened (tracked in `~/.chrome-wrapper/agent-windows`), so a wrong id cannot close the user's window.

**A human check is the one time your window comes to the front.** A CAPTCHA, "verify it's you", "unusual traffic" or passkey prompt needs the user, so put it in front of them, tell them (site + identity), and wait. Never solve, bypass or reload around it:

```bash
chrome-wrapper-<identity> --raise --window "$W"     # restore your window, activate your tab, bring the app to the front
# ...user clears the check...
chrome-wrapper-<identity> --minimize --window "$W"  # put it back, then continue
```

`--raise`/`--minimize` also take a url substring (`--raise google.com/sorry`) instead of `--window`. Bare `--raise` looks for known human-check URLs (google.com/sorry, /challenge, recaptcha, hcaptcha, including CAPTCHA iframes) in agent windows only, and exits 1 if none is open. Both refuse when more than one tab matches (one CAPTCHA page plus its frames counts once). Prefer `--window "$W"`: a substring can match another agent's tab or the user's own. `--minimize` always needs a selector, because once the check clears the URL has usually moved on.

**Flags need their `--`.** `chrome-wrapper-<identity> <url>` navigates whatever tab the default agent-browser session adopts, usually the user's. So the per-identity command refuses an unknown flag, and any bare word with no dot and no scheme (`raise`, `stop`, `localhost`), with "did you mean --raise?". Write `http://localhost`, not `localhost`.

**Why `--pin-tab`.** Without it, a session whose tab disappears silently falls back to another tab — someone else's — and keeps driving it. With it, the next command fails loudly with `tab_gone`.

**Why a unique `--session`.** `--cdp` attaches; it does not launch. A fresh session adopts the *first* page target in the list — measured: an old tab of the user's, not the focused one and not a new one. Every agent on the default session steers that same tab.

**Why `--cdp "$PORT"` on every command, not just the first.** agent-browser daemons self-shut after idling. If one is reaped mid-task, the next bare `--session` command silently spawns a fresh daemon with *no* attach — its own logged-out browser, wrong identity, the exact failure this tool exists to prevent. Repeating `--cdp` makes the respawn re-attach.

## Daemon lifetime

agent-browser's default 1h **idle** self-shutdown exempts user-attached (`--cdp`) browsers, so attached daemons never die — one machine leaked 35 of them, living up to 6 days. Setting `AGENT_BROWSER_IDLE_TIMEOUT_MS=3600000` explicitly (shell env, Claude Code `settings.json` env, and any job runner's env) drops the exemption. It is idle time, not age: an active session keeps resetting the timer, so only parked daemons die.

## Diagnosing failure

- **Logged-out browser** = wrong identity or wrong port. Stop and ask; never fall back to another identity or to plain agent-browser — they are not interchangeable.
- **Identity not running** → run `chrome-wrapper-<identity>` first. `--port` reads the registry; it does not launch.
- **Logged in yesterday, logged out today, history intact** → a signing problem, not an account problem. `chrome-wrapper signing-identity`; any bundle `NOT pinned` needs `chrome-wrapper rebuild <name>` with the user at a terminal to answer the keychain prompt.
- `chrome-wrapper new` / `rm` and every sign-in need the user at a terminal. They refuse to run unattended by design — ask, never script around them, never handle credentials.

## Why not claude-in-chrome

The `claude-in-chrome` extension only pairs in interactive sessions. Anything built on it silently degrades under `claude -p` — a nightly job ran in fallback mode for 25 days without once failing loudly. chrome-wrapper + agent-browser works headless.
