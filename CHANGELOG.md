# Changelog

## v1.3.4 — 2026-12-30
- **Fix: "sign in again" warnings when the login was fine.** A resumed session
  shows its old conversation again, and an old "Login reached its time limit"
  or "Remote Control disconnected" line in it was taken as current. Now only
  what appears after the session last connected counts.

## v1.3.3 — 2026-12-30
- **Fix: the device could get stuck offline at "Trust this folder?"** Newer
  Claude Code asks it as a menu (No, cancel / Yes, I trust this folder), and
  the device only answered questions in its first 90 seconds. When
  remote-control restarted later (after an update or a new sign-in), the
  question stayed unanswered: the device was offline, and choosing it in the
  app made empty "Chat on <host>" sessions that never opened. The device now
  answers these questions whenever they appear.

## v1.3.2 — 2026-12-23
- **After signing in again, every session reconnects**, not only the ones
  whose screen says "Remote Control disconnected". A session can lose the
  app without that message (on edify02 one stayed cut off and was counted
  as working). Busy sessions are still left until they finish.
- **Reconnected sessions start again in the same run.** A session whose old
  Claude was slow to close was counted as "working" and only came back with
  the 5-minute check; it is now stopped properly and started at once.
- More disconnect messages are recognised ("Remote Control stopped",
  "could not verify the signed-in account").
- New `claude-live restart <name|all>`.
- The installer waits longer for the device after a restart, and no longer
  calls it a problem when it needs a few more minutes.

## v1.3.1 — 2026-12-23
- **Fix: the sign-in code still couldn't be pasted** (Linux, Ubuntu and
  others where sudo uses its own terminal, `use_pty`). When the script ran
  under sudo with its input coming from curl, sudo cut it off from the
  keyboard. Now the script hands sudo the keyboard when it re-runs itself,
  and reads it the one way that works under sudo.
- Run as `curl ... | sudo bash` from a terminal, the script now stops at once
  and shows the command to use (`curl ... | bash`, without sudo), instead of
  getting stuck at the sign-in.

## v1.3.0 — 2026-12-23
- **Re-running on a server that is already set up asks one question**:
  "check and fix" (default) or "set up again". Check and fix updates the
  scripts, asks to sign in only where a login has run out, restarts the
  device only when it isn't connected or after a new sign-in, and
  reconnects only the sessions that dropped. Settings are kept and working
  sessions are not restarted. No other questions.
- **Set up again offers your previous answers** (users, permission mode,
  max sessions, days) as the defaults, instead of resetting them (Linux and
  macOS).

## v1.2.9 — 2026-12-23
- **Renamed sessions keep their new name.** A session renamed in the app (or
  with `/rename`) always stayed live, but claude-live kept its own copy of
  the old name and used it when restarting the session, which could bring
  it back under the old name. It now starts each session with its latest
  name, and `claude-live list` picks up renames within 5 minutes.

## v1.2.8 — 2026-12-23
- **Fix: the sign-in code couldn't be pasted during install** (Linux). At
  "Paste code here if prompted >" nothing you typed or pasted got through,
  and Ctrl+C didn't stop it. The installer ran the sign-in through a second
  `sudo`, which left it in the background, cut off from the keyboard. It now
  uses `runuser` (or `su` where that's missing). The same fix applies to
  adding an extra account during install.

## v1.2.7 — 2026-12-21
- **Login that ran out:** sessions used to keep running but show as
  disconnected in the app, while `claude-live list` still said "live".
  Now `claude-live list` warns at the top when the login has run out (or
  when it runs out within 3 days, if Claude reports the date), and shows
  such sessions as `disconnected`.
- **Reconnects by itself after you sign in again:** the 5-minute check
  restarts disconnected sessions once there is a newer sign-in (it skips a
  session that is still working). `claude-live start` does it right away.
- The device no longer gives up after 20 failed starts. It keeps trying, and
  tries again straight after a new sign-in.
- Re-running the installer also asks you to sign in when the login has run
  out, not only when signed out.

## v1.2.6 — 2026-12-10
- New: `claude-live new "<name>" [folder]` starts a new live session on the
  server. You can use it from the app right away, and it keeps the same app
  entry through every restart (sessions started from the app move to a new
  entry once, at their first restart).

## v1.2.5 — 2026-12-10
- **Real names for sessions started from the Claude app.** They used to be
  kept as `<host> <id>`. Now they use the session's title, or the start of
  its first message, and switch to the title as soon as one appears.
- Sessions already saved under a `<host> <id>` name are renamed the same way
  on the next sync (every 5 minutes). Running sessions are not restarted.

## v1.2.4 — 2026-11-20
- **Sessions started from the Claude app** (through the machine's device) are
  now kept live and come back after restarts, like terminal sessions.
- **Package updates no longer cut sessions off:** Ubuntu/Debian's
  `needrestart` is told not to restart the Claude services after updates.

## v1.2.3 — 2026-11-19
- Cleaner installer screen: title box, numbered questions with a short
  explanation under each, spacing between them, and tidy progress lines
  ([ok] / [!]) and a summary at the end.

## v1.2.2 — 2026-11-19
- Choice 2 now asks for just the person's name for each Linux user
  (e.g. `ravi`), instead of `user:name`.

## v1.2.1 — 2026-11-19
- Linux, run without `sudo`: the second download now times out and retries
  instead of hanging silently, and says to use `| sudo bash` if GitHub is slow.

## v1.2.0 — 2026-11-19
- **Several people on one server.** The installer asks how people use Claude:
  1. one Claude account per Linux user, or
  2. extra people's Claude accounts on the *same* Linux user (same home and
     files, each signs in with their own account and sees only their own
     sessions).
- New commands: `claude-live account add | login | remove | list`,
  `claude-live --account <name> …`, and `claude-as <name>`.
- Helper scripts are swapped in safely, so re-running the installer doesn't
  disturb sessions that are running.
- The installer shows its version.

## v1.1.0 — 2026-11-19
- **Sign-in during install:** if a user isn't signed in, the installer asks
  them to sign in right away.
- **Waits for sign-in:** the device no longer gives up after 20 tries; it
  connects by itself as soon as the user signs in.
- **Every 5 minutes:** picks up new sessions (terminal or desktop app) and
  restarts any live session that stopped.

## v1.0.0 — 2026-11-19
- One installer for Linux (systemd) and macOS (launchd).
- Remote Control device per user, so the machine shows under *Devices*.
- Sessions used in the last 30 days kept live and reconnected after reboots.
- Start-up questions answered automatically; older autostart services
  disabled.
