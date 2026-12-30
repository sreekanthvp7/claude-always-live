#!/bin/bash
# =============================================================================
#  claude-always-live — keep Claude Code sessions live on Linux servers and Macs
#  https://github.com/sreekanthvp7/claude-always-live   (version: see VERSION below)
#
#  ONE COMMAND, ANY MACHINE (Linux server, AWS / Google Cloud / Azure VM, Mac):
#     curl -fsSL https://raw.githubusercontent.com/sreekanthvp7/claude-always-live/main/install.sh | bash
#  On Linux it asks for sudo itself. On a Mac run it as the Mac user (no sudo).
#
#  WHAT IT DOES (for every chosen user)
#    1. Installs tmux and Claude Code if missing.
#    2. Runs a Remote Control "device", so the machine shows under Devices in
#       the Claude app and you can start new sessions on it from your phone.
#    3. Keeps that user's sessions (used in the last 30 days, max 8) live with
#       Remote Control on, each in its own tmux session.
#    4. Starts all of it again after every reboot (systemd on Linux, launchd
#       on macOS), and answers Claude's start-up questions automatically.
#    5. Turns off older Claude autostart services at boot, if it finds them.
#  Safe to re-run: updates everything, keeps session lists, never starts a
#  session that is already open.
#
#  AFTER INSTALL
#     claude-live list              # sessions and whether they are running
#     claude-live sync              # pick up sessions started since
#     claude-live remove <name>     # stop a session for good
#     claude-live attach <name>     # see its terminal (Ctrl-b d to leave)
#  Linux, if a user isn't signed in yet:
#     sudo -iu <user> claude auth login   # same account as your phone app
#     (device + sessions then start by themselves within a minute)
#  Linux, if the server had an older Claude autostart, stop it once
#  (it is already disabled for the next boot):
#     sudo systemctl stop claude-remote
#  macOS uninstall:   bash install.sh --uninstall
#
#  NON-INTERACTIVE
#     Linux: curl -fsSL <url> | sudo USERS="alice bob" PERMISSION_MODE=auto \
#              MAX_SESSIONS=8 MAX_AGE_DAYS=30 START_NOW=1 bash
#     macOS: curl -fsSL <url> | PERMISSION_MODE=auto MAX_SESSIONS=6 \
#              MAX_AGE_DAYS=30 NO_SLEEP=1 START_NOW=1 bash
#
#  TAKE CARE
#   - Anyone who can use your Claude account (phone/web) can run commands on
#     this machine as these users. Turn on 2-step verification for it.
#   - Permission mode "auto" lets Claude act without asking each time. A user
#     with passwordless sudo gives Claude root. Never use bypassPermissions.
#   - This runs as root on Linux and is fetched from GitHub: whoever can push
#     to the repo controls what runs on every machine. Keep that account
#     secure and never put passwords or keys in the repo (it is public).
#   - Deleting a session in the app does not stop it here; use
#     `claude-live remove`. Each live session uses ~300-450 MB RAM.
#   - If a user's Claude login expires, their sessions stop reconnecting
#     until they sign in again.
#   - Only choose real users, not service accounts.
#   - macOS needs automatic login to start after a restart (not possible with
#     FileVault on); anyone with physical access then gets your desktop.
# =============================================================================
set -euo pipefail
VERSION="1.3.4"
SELF_URL="https://raw.githubusercontent.com/sreekanthvp7/claude-always-live/main/install.sh"
OS=$(uname)

# ---- screen layout ---------------------------------------------------------
LINE="  ------------------------------------------------------------------"
banner() { echo; echo "$LINE"; printf '   %s\n' "$@"; echo "$LINE"; }
step()   { printf '\n  ==> %s\n' "$1"; }       # a stage of the install
info()   { printf '      %s\n' "$@"; }         # detail lines under a stage
ok()     { printf '      [ok] %s\n' "$1"; }
warn()   { printf '      [!]  %s\n' "$1"; }

# Where to read the keyboard from: stdin if it is the terminal, else /dev/tty
# (piped from curl, not under sudo). Under sudo the keyboard only works through
# stdin as inherited: opening the terminal again fails with an input/output
# error, so "curl ... | sudo bash" has no keyboard at all.
kbd() { if [ -t 0 ]; then echo stdin
  elif [ -z "${SUDO_USER:-}" ] && [ -r /dev/tty ] && : 2>/dev/null </dev/tty; then echo /dev/tty; fi; }
kread() { # kread VAR "prompt"  read one line from the keyboard
  local k; k=$(kbd); [ -n "$k" ] || return 1
  if [ "$k" = stdin ]; then read -r -p "$2" "$1"; else read -r -p "$2" "$1" <"$k"; fi; }
QN=0
ask() { # ask VAR "title" "default" [hint lines...]  (reads the keyboard even when piped)
  local var=$1 q=$2 def=$3 ans="" h tty=""; shift 3
  if [ -n "${!var:-}" ]; then return; fi
  tty=$(kbd)
  if [ -n "$tty" ]; then
    QN=$((QN+1))
    printf '\n  %2d. %s\n' "$QN" "$q"
    for h in "$@"; do printf '      %s\n' "$h"; done
    kread ans "      > [${def:-none}] " || true
  fi
  printf -v "$var" '%s' "${ans:-$def}"
}

# =============================================================================
#  Helper scripts (same on Linux and macOS). Written into $1.
# =============================================================================
write_helpers() {
local DIR=$1

# Shared by all helpers: which Claude account we are working for.
#   (none)            the user's own login in ~/.claude
#   CLAUDE_ACCOUNT=x  an extra login for the same user in ~/.claude-x
# Each account has its own device, its own sessions and its own tmux servers.
cat > "$DIR/claude-account.inc.new" <<'EOF'
BASE="$HOME/.config/claude-sessions"
ACCT=${CLAUDE_ACCOUNT:-}
if [ -n "$ACCT" ]; then
  export CLAUDE_CONFIG_DIR="$HOME/.claude-$ACCT"
  CDIR=$CLAUDE_CONFIG_DIR; CONF="$BASE/$ACCT"; SFX="-$ACCT"
else
  unset CLAUDE_CONFIG_DIR
  CDIR="$HOME/.claude"; CONF="$BASE"; SFX=""
fi
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
MAX_SESSIONS=8; MAX_AGE_DAYS=30; PERMISSION_MODE=auto
[ -f "$BASE/live.conf" ] && source "$BASE/live.conf"
[ -n "$ACCT" ] && [ -f "$CONF/live.conf" ] && source "$CONF/live.conf"
DEV="tmux -L claude-device$SFX"      # the device's tmux server
T="tmux -L claude-live$SFX"          # the sessions' tmux server
signed_in() { claude auth status 2>/dev/null | grep -q '"loggedIn": true'; }
# When this login was made or last renewed: the newest credentials file
# (0 when there is none, as on macOS, where the login is in the Keychain).
login_time() { local f m t=0
  for f in "$CDIR"/.credentials.json*; do [ -f "$f" ] || continue
    m=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null) || continue
    [ "${m:-0}" -gt "$t" ] 2>/dev/null && t=$m
  done; echo "$t"; }
EOF

cat > "$DIR/claude-session.sh.new" <<'EOF'
#!/bin/bash
# Runs one saved Claude session (by ID) with Remote Control, inside tmux.
# Started by `claude-live`. Config: ~/.config/claude-sessions/[account/]<slug>.env
slug="$1"
source "$(dirname "$0")/claude-account.inc"
source "$CONF/$slug.env"
cd "${WORKDIR:-$HOME}" 2>/dev/null || cd "$HOME"
# Answer the "trust this folder" question only if it is on screen.
( for i in $(seq 1 30); do sleep 2
    if tmux capture-pane -p 2>/dev/null | grep -q "Yes, I trust this folder"; then
      tmux send-keys Down; sleep 1; tmux send-keys Enter; break; fi
  done ) &
# Use its latest name: if it was renamed (in the app or with /rename) since
# claude-live saved its name, starting it with the old one could undo that.
f=$(ls "$CDIR"/projects/*/"$SESSION_ID".jsonl 2>/dev/null | head -1)
if [ -n "$f" ]; then
  t=$(grep -aoE '"customTitle":"[^"]*"' "$f" | tail -1 | cut -d'"' -f4)
  [ -n "$t" ] && RC_NAME=$t
fi
# A session made by `claude-live new` has no saved conversation until its
# first message: start it under its fixed ID; after that, resume it.
if [ -n "$f" ]; then
  claude --resume "$SESSION_ID" --remote-control "$RC_NAME" \
         --permission-mode "${PERMISSION_MODE:-auto}"
else
  claude --session-id "$SESSION_ID" --remote-control "$RC_NAME" \
         --permission-mode "${PERMISSION_MODE:-auto}"
fi
exec bash   # keep the window open if Claude exits
EOF

cat > "$DIR/claude-device.sh.new" <<'EOF'
#!/bin/bash
# Remote Control device: this machine appears under "Devices" in the Claude
# app of the signed-in account, so new sessions can be started on it remotely.
source "$(dirname "$0")/claude-account.inc"
cd "$HOME"
# Not signed in yet? Wait (checking every 30s) until it is, so no restart is
# needed after `claude auth login`.
wait_login() {
  until signed_in; do
    if [ -n "$ACCT" ]; then echo "Waiting for sign-in: claude-live account login $ACCT"
    else echo "Waiting for sign-in: run  claude auth login  as $(id -un)"; fi
    sleep 30
  done
}
wait_login
# Answer the start-up questions whenever they are on screen, for as long as
# this runs: each restart of remote-control (after an update, a lost login)
# can ask again, and an unanswered question leaves the device offline while
# the app still lets you start "Chat on <host>" sessions that never open.
#   "Trust /home/<user>? [y/N]", "Enable Remote Control? (y/n)", and the menu
#   "Trust this folder?  ❯ No, cancel / Yes, I trust this folder"
( while sleep 3; do
    tail4=$(tmux capture-pane -p 2>/dev/null | grep -v '^[[:space:]]*$' | tail -4)
    last=$(printf '%s\n' "$tail4" | tail -1)
    case "$last" in
      "Trust "*"? [y/N]"*|"Enable Remote Control? (y/n)"*) tmux send-keys y Enter; sleep 5; continue ;;
    esac
    if printf '%s\n' "$tail4" | grep -q '❯ *Yes, I trust this folder'; then
      tmux send-keys Enter; sleep 5
    elif printf '%s\n' "$tail4" | grep -q 'Yes, I trust this folder'; then
      tmux send-keys Down; sleep 1; tmux send-keys Enter; sleep 5
    fi
  done ) &
trap 'kill $! 2>/dev/null' EXIT
# Run it again whenever it stops (a registration left over from before a
# reboot can block it for a few minutes: "This folder is already served ...";
# a login that ran out stops it until you sign in again). Every 30s at first,
# then every 5 minutes, or as soon as the login changes. It never gives up.
n=0
while :; do
  wait_login; t0=$(date +%s)
  claude remote-control --permission-mode "${PERMISSION_MODE:-auto}" \
         --no-create-session-in-dir \
         --remote-control-session-name-prefix "$(hostname -s)-$(id -un)$SFX"
  [ $(( $(date +%s) - t0 )) -gt 600 ] && n=0   # it ran for a while: count afresh
  n=$((n+1))
  if [ "$n" -le 10 ]; then echo "remote-control stopped; retrying in 30s ..."; sleep 30
  else
    echo "remote-control stopped; retrying within 5 minutes, or as soon as you sign in again ..."
    lt=$(login_time)
    for i in $(seq 1 10); do sleep 30; [ "$(login_time)" = "$lt" ] || break; done
  fi
done
EOF

cat > "$DIR/claude-as.new" <<'EOF'
#!/bin/bash
# claude-as <account> [claude options]  — use Claude in a terminal as one of
# this user's extra accounts (its own login, sessions and history).
[ -n "${1:-}" ] || { echo "usage: claude-as <account> [claude options]"; exit 1; }
CLAUDE_ACCOUNT=$1; shift
source "$(dirname "$0")/claude-account.inc"
[ -d "$CDIR" ] || { echo "No account '$ACCT'. Add it: claude-live account add $ACCT"; exit 1; }
exec claude "$@"
EOF

cat > "$DIR/claude-live.new" <<'EOF'
#!/bin/bash
# claude-live — keep this user's Claude Code sessions live with Remote Control.
#   claude-live list              show sessions (all accounts) and their state,
#                                 and warn when the Claude login has run out
#   claude-live sync              add sessions used in the last MAX_AGE_DAYS
#   claude-live start [slug]      start all (or one) that are not running, and
#                                 reconnect those that lost the app
#   claude-live new <name> [folder]  start a new live session (same app
#                                 entry for good; folder defaults to here)
#   claude-live add <id> [name]   keep a session live (also un-removes it)
#   claude-live remove <slug|id|name>   stop it and never reopen it
#   claude-live attach <slug>     open its terminal (Ctrl+B then D to leave)
#   claude-live refresh           pick up new sessions, start any that stopped,
#                                 and reconnect them after a new sign-in
#                                 (runs every 5 minutes by itself)
#
#  More than one Claude account for this same user (same home, same files):
#   claude-live account add <name>      add one and sign it in
#   claude-live account login <name>    sign it in again
#   claude-live account remove <name>   stop it (its login folder is kept)
#   claude-live account list
#   claude-live --account <name> <command>   run any command above for it
#   claude-as <name>              use Claude in a terminal as that account
#
#   claude-live boot | stop-all | devices-start | devices-stop   (services)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
if [ "${1:-}" = "--account" ]; then export CLAUDE_ACCOUNT=$2; shift 2; fi
source "$HERE/claude-account.inc"
mkdir -p "$CONF"
REMOVED="$CONF/removed"; touch "$REMOVED"
ACCOUNTS="$BASE/accounts"; touch "$ACCOUNTS"
HOST=$(hostname -s)

accounts()  { grep -E '^[a-z0-9_-]+$' "$ACCOUNTS" 2>/dev/null || true; }
# run "$@" once for the user's own login and once per extra account
each()      { local a; CLAUDE_ACCOUNT= "$0" "$@"
              for a in $(accounts); do "$0" --account "$a" "$@"; done; }
envs()      { ls "$CONF"/*.env 2>/dev/null; }
known()     { grep -qx "SESSION_ID=$1" "$CONF"/*.env 2>/dev/null; }
removed()   { grep -qx "$1" "$REMOVED"; }
short()     { printf '%s' "$1" | cut -c1-$2; }
label()     { [ -n "$ACCT" ] && echo "account $ACCT" || echo "$(id -un)'s own login"; }
# Running = any live Claude process has it open (terminal, desktop app, phone).
# Claude records these in <config dir>/sessions/<pid>.json
running()   { local f p
  pgrep -u "$(id -u)" -f -- "--(resume|session-id) $1" >/dev/null && return 0
  for f in "$CDIR"/sessions/*.json; do
    [ -f "$f" ] && grep -q "\"sessionId\":\"$1\"" "$f" || continue
    p=$(basename "$f" .json); kill -0 "$p" 2>/dev/null && return 0
  done; return 1; }
field()     { grep -aoE "\"$2\":\"[^\"]*\"" "$1" | tail -1 | cut -d'"' -f4; }
clean()     { printf '%s' "$1" | tr -d '"$`\\' | cut -c1-60; }
# newest session logs first (GNU find on Linux, BSD stat on macOS)
recent()    { if find --version >/dev/null 2>&1; then
    find "$CDIR/projects" -mindepth 2 -maxdepth 2 -name '*.jsonl' \
         -mtime "-$MAX_AGE_DAYS" -printf '%T@ %p\n' 2>/dev/null
  else
    find "$CDIR/projects" -mindepth 2 -maxdepth 2 -name '*.jsonl' \
         -mtime "-$MAX_AGE_DAYS" -exec stat -f '%m %N' {} + 2>/dev/null
  fi | sort -rn | cut -d' ' -f2-; }
device_ready() { $DEV capture-pane -p -t device 2>/dev/null | grep -q 'Ready'; }
device_start() { $DEV has-session -t device 2>/dev/null && return 0
  $DEV new-session -d -s device env CLAUDE_ACCOUNT="$ACCT" "$HERE/claude-device.sh"; }

# What a tmux session shows ($1 = its name; $2 = tmux server, default the
# sessions' one), and when it started (epoch seconds, 0 if it isn't there).
screen()    { local t=${2:-$T}; $t capture-pane -p -J -S -200 -t "=$1:" 2>/dev/null; }
started()   { local t=${2:-$T} v; v=$($t display-message -p -t "=$1:" '#{session_created}' 2>/dev/null); echo "${v:-0}"; }
# Claude is running there but lost its link to the app, e.g. when the login ran out:
#   "Remote Control disconnected - OAuth token unavailable - run /login ..."
# Only what came after the last "connected" line counts: a resumed session
# shows its old conversation again, old warnings included.
recent_screen() { screen "$1" "${2:-}" | awk '/remote-control is active|Ready · /{b=""; next} {b=b $0 "\n"} END{printf "%s", b}'; }
dropped()   { recent_screen "$1" | grep -qE 'Remote Control (disconnected|stopped|could not verify)|to restore Remote Control|/remote-control to reconnect'; }
# It says the login ran out, and nobody has signed in since it started.
ran_out_in() { local lt; recent_screen "$1" "${2:-}" | grep -qE 'reached its time limit|OAuth token unavailable' || return 1
  lt=$(login_time); [ "$lt" -eq 0 ] || [ "$lt" -le "$(started "$1" "${2:-}")" ]; }
login_cmd() { if [ -n "$ACCT" ]; then echo "claude-live account login $ACCT"; else echo "claude auth login"; fi; }
# When the login runs out ("loginExpiresAt" in `claude auth status`, given as
# $1), in epoch seconds; nothing if it has no end or the value can't be read.
login_ends() { local v
  v=$(printf '%s' "$1" | grep -o '"loginExpiresAt": *[^,}]*' | sed 's/^[^:]*: *//; s/[" ]//g')
  case "$v" in
    ''|null) ;;
    *[!0-9]*) date -d "$v" +%s 2>/dev/null \
                || { v=${v%%.*}; date -j -u -f '%Y-%m-%dT%H:%M:%S' "${v%Z}" +%s 2>/dev/null; } ;;
    *) [ ${#v} -gt 11 ] && v=$((v / 1000)); echo "$v" ;;
  esac; }
when()      { date -d "@$1" '+%a %d %b %Y %H:%M' 2>/dev/null || date -r "$1" '+%a %d %b %Y %H:%M'; }
# The login has run out: its end date has passed, or a session or the device
# says so ($1 = output of `claude auth status`, read here if not given).
login_out() { local a=${1:-} e s
  [ -n "$a" ] || a=$(claude auth status 2>/dev/null)
  e=$(login_ends "$a")
  [ -n "$e" ] && [ "$e" -gt 1000000000 ] && [ "$e" -le "$(date +%s)" ] && return 0
  for s in $($T list-sessions -F '#{session_name}' 2>/dev/null); do ran_out_in "$s" && return 0; done
  ran_out_in device "$DEV"; }

# Stop the Claude of session $1 (ID $2) and wait until it has exited, so it
# can be started again at once (a tmux kill alone can leave it closing).
stop_slug() { local pp kids i
  pp=$($T display-message -p -t "=$1:" '#{pane_pid}' 2>/dev/null)
  kids=$([ -n "$pp" ] && pgrep -P "$pp" | tr '\n' ' ')
  $T kill-session -t "=$1" 2>/dev/null
  for i in $(seq 1 15); do running "$2" || return 0; sleep 1; done
  [ -n "$kids" ] && kill $kids 2>/dev/null
  for i in $(seq 1 10); do running "$2" || return 0; sleep 1; done
  [ -n "$kids" ] && kill -9 $kids 2>/dev/null; sleep 1; }

# Restart a session that lost its link to the app, so it connects again with
# the current login. Not while it is working (its conversation was written in
# the last 3 minutes). $2 = 0: now (`claude-live start`); -1: whatever its
# screen says (just after a new sign-in, when every session started before it
# runs on the old login). Otherwise (the 5-minute check) only once someone
# has signed in since it started and it has run for $2 seconds; on macOS,
# where the login can't be seen, every 30 min.
reconnect_one() {
  local e=$1 wait=$2 slug; slug=$(basename "$e" .env)
  $T has-session -t "=$slug" 2>/dev/null || return 0
  [ "$wait" -lt 0 ] || dropped "$slug" || return 0
  ( source "$e"; now=$(date +%s); st=$(started "$slug"); lt=$(login_time)
    if [ "$wait" -gt 0 ]; then
      if [ "$lt" -gt 0 ]; then [ "$lt" -gt "$st" ] || exit 0
      else wait=1800; fi
      [ $((now - st)) -ge "$wait" ] || exit 0
    fi
    f=$(log_of "$SESSION_ID")
    if [ -n "$f" ] && [ -n "$(find "$f" -mmin -3 2>/dev/null)" ]; then
      [ "$wait" -le 0 ] && echo "  ! $slug is busy; it reconnects once it has finished"
      exit 0
    fi
    stop_slug "$slug" "$SESSION_ID"
    echo "  ~ $slug reconnecting ($RC_NAME)" )
}

# Warnings about the login, shown at the top of `claude-live list`.
login_note() { local a e nd=0 s
  a=$(claude auth status 2>/dev/null)
  if ! printf '%s' "$a" | grep -q '"loggedIn": true'; then
    echo "!! Not signed in. Sign in with the same account as your Claude app:"
    echo "     $(login_cmd)"; return
  fi
  for s in $(envs); do dropped "$(basename "$s" .env)" && nd=$((nd+1)); done
  if login_out "$a"; then
    echo "!! The Claude login has run out, so the sessions can't reach the app."
    echo "   Sign in again (same account as your Claude app):  $(login_cmd)"
    echo "   They then reconnect by themselves within 5 minutes (right away: claude-live start)."
  elif [ "$nd" -gt 0 ]; then
    echo "!! $nd session(s) running but not connected to the app. Reconnect them:  claude-live start"
  fi
  e=$(login_ends "$a")
  if [ -n "$e" ] && [ "$e" -gt "$(date +%s)" ]; then
    if [ $(( e - $(date +%s) )) -lt 259200 ]; then
      echo "!! The login runs out $(when "$e"). Sign in again before then:  $(login_cmd)"
    else echo "   Login runs out: $(when "$e")"; fi
  fi
}

write_env() { # id name workdir [auto]   auto=1: placeholder name, replace
  local id=$1 name workdir=$3 slug; slug=$(short "$1" 8)   # it once a title shows up
  name=$(clean "$2")
  if grep -qx "RC_NAME=\"$name\"" "$CONF"/*.env 2>/dev/null; then name="$name $(short "$id" 4)"; fi
  printf 'SESSION_ID=%s\nRC_NAME="%s"\nWORKDIR=%s\nNAME_AUTO=%s\n' "$id" "$name" "$workdir" "${4:-0}" > "$CONF/$slug.env.new"
  mv "$CONF/$slug.env.new" "$CONF/$slug.env"
  echo "  + $slug  $name"
}
# Session name: its title (set in the app or by Claude), else the start of its
# first message. Sessions started from the app often get their title later.
title_of()  { local n; n=$(field "$1" customTitle); [ -z "$n" ] && n=$(field "$1" aiTitle); printf '%s' "$n"; }
first_msg() { grep -a -m1 '"type":"user"' "$1" | grep -aoE '"(content|text)":"[^"<\\][^"\\]{2,}' \
                | head -1 | cut -d'"' -f4 | cut -c1-40 | sed 's/[[:space:]]*$//'; }
log_of()    { ls "$CDIR"/projects/*/"$1".jsonl 2>/dev/null | head -1; }
rename_auto() { # keep each session's saved name up to date
  local e f t a
  for e in $(envs); do
    ( SESSION_ID= RC_NAME= WORKDIR= NAME_AUTO=; source "$e"
      f=$(log_of "$SESSION_ID"); [ -n "$f" ] || exit 0
      # a name someone gave it (renamed in the app, or /rename) always wins
      t=$(field "$f" customTitle); a=0
      if [ -z "$t" ]; then
        # otherwise only placeholder names change (older versions wrote
        # "<host> <id>" without NAME_AUTO)
        [ "$NAME_AUTO" = 1 ] || [ "$RC_NAME" = "$HOST $(short "$SESSION_ID" 8)" ] || exit 0
        t=$(field "$f" aiTitle)
        [ -z "$t" ] && { t=$(first_msg "$f"); a=1; }
      fi
      [ -n "$t" ] || exit 0
      case "$RC_NAME" in "$(clean "$t")"|"$(clean "$t") "????) exit 0 ;; esac
      sed "/^RC_NAME=/d;/^NAME_AUTO=/d" "$e" > "$e.new" && mv "$e.new" "$e"
      write_env "$SESSION_ID" "$t" "$WORKDIR" "$a" >/dev/null
      echo "  ~ $(basename "$e" .env)  now named: $(clean "$t")" )
  done
}

sync() {
  local count f id name wd auto
  rename_auto
  count=$(envs | wc -l | tr -d ' ')
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    [ "$count" -ge "$MAX_SESSIONS" ] && { echo "  (limit $MAX_SESSIONS reached)"; break; }
    id=$(basename "$f" .jsonl)
    [[ $id =~ ^[0-9a-f-]{36}$ ]] || continue
    known "$id" && continue; removed "$id" && continue
    # interactive sessions only: terminal, desktop app, or started from the
    # Claude app through this machine's device (log starts with session-owner)
    if ! grep -qE '"entrypoint":"(cli|claude-desktop)"' "$f"; then
      head -c 300 "$f" | grep -q '"type":"session-owner"' || continue
    fi
    grep -q '"type":"user"' "$f" || continue
    name=$(title_of "$f"); auto=0
    [ -z "$name" ] && { name=$(first_msg "$f"); auto=1; }
    [ -z "$name" ] && name="$HOST $(short "$id" 8)"
    wd=$(field "$f" cwd); [ -d "$wd" ] || wd=$HOME
    write_env "$id" "$name" "$wd" "$auto"; count=$((count+1))
  done < <(recent)
}

start_one() {
  local e=$1 slug; slug=$(basename "$e" .env)
  ( source "$e"
    if running "$SESSION_ID"; then echo "  = $slug already running"; exit; fi
    $T kill-session -t "$slug" 2>/dev/null
    $T new-session -d -s "$slug" env CLAUDE_ACCOUNT="$ACCT" "$HERE/claude-session.sh" "$slug" \
      && echo "  > $slug started ($RC_NAME)" )
}

boot_one() { # wait for sign-in and the network, let the device claim its
             # folder first (a session in a parent folder would block it)
  until signed_in; do sleep 30; done
  for i in $(seq 1 60); do curl -s -o /dev/null --max-time 5 https://api.anthropic.com && break; sleep 2; done
  for i in $(seq 1 60); do device_ready && break; sleep 2; done
  sync; for e in $(envs); do start_one "$e"; sleep 3; done
}

case "${1:-list}" in
  sync)  sync ;;
  start) # start what isn't running, and reconnect sessions that lost the app
         if [ -n "${2:-}" ]; then reconnect_one "$CONF/$2.env" 0; start_one "$CONF/$2.env"
         else
           for e in $(envs); do reconnect_one "$e" 0; done
           for e in $(envs); do start_one "$e"; sleep 3; done
         fi ;;
  refresh) # every 5 min: add sessions started since (terminal, desktop app),
         # restart any live session that stopped, and after a new sign-in
         # reconnect the ones that lost the app. Quiet unless it acts.
         if [ -z "$ACCT" ] && [ -z "${CLAUDE_ACCOUNT+x}" ]; then
           for a in $(accounts); do "$0" --account "$a" refresh; done
         fi
         signed_in || exit 0
         device_start
         # the device stopped at a login that ran out, and someone has signed
         # in since: start it again
         if ! device_ready \
            && screen device "$DEV" | grep -qE 'reached its time limit|OAuth token (unavailable|expired)|re-login required|Please run /login' \
            && [ "$(login_time)" -gt "$(started device "$DEV")" ]; then
           echo "  ~ device restarting after the new sign-in"
           $DEV kill-session -t =device 2>/dev/null; device_start
           for i in $(seq 1 30); do device_ready && break; sleep 2; done
         fi
         device_ready || exit 0
         sync | grep -v '^$' || true
         for e in $(envs); do reconnect_one "$e" 600; done
         for e in $(envs); do start_one "$e" | grep -v 'already running' || true; done ;;
  device-ok) device_ready ;;   # the device is connected (used by the installer)
  reconnect-all) # after a new sign-in (used by the installer)
         for e in $(envs); do reconnect_one "$e" -1; done ;;
  restart) [ -n "${2:-}" ] || { echo "usage: claude-live restart <slug|id|name|all>"; exit 1; }
         for e in $(envs); do
           ( source "$e"; s=$(basename "$e" .env)
             if [ "$2" = all ] || [ "$s" = "$2" ] || [ "$SESSION_ID" = "$2" ] || [ "$RC_NAME" = "$2" ]; then
               stop_slug "$s" "$SESSION_ID"; start_one "$e"; fi )
         done ;;
  login-ok) # signed in, and the login hasn't run out (used by the installer)
         a=$(claude auth status 2>/dev/null)
         printf '%s' "$a" | grep -q '"loggedIn": true' && ! login_out "$a" ;;
  boot)  if [ -z "$ACCT" ]; then        # service: every account, in parallel
           for a in $(accounts); do "$0" --account "$a" boot & done
         fi
         boot_one; wait ;;
  devices-start) each device-start ;;
  device-start)  device_start ;;
  devices-stop)  each device-stop ;;
  device-stop)   $DEV kill-server 2>/dev/null; true ;;
  stop-all) if [ -z "$ACCT" ]; then for a in $(accounts); do "$0" --account "$a" stop-all; done; fi
         $T kill-server 2>/dev/null; true ;;
  attach) exec $T attach -t "$2" ;;
  new)   [ -n "${2:-}" ] || { echo "usage: claude-live new <name> [folder]"; exit 1; }
         wd=$(cd "${3:-$PWD}" 2>/dev/null && pwd) || { echo "No such folder: $3"; exit 1; }
         id=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen | tr 'A-F' 'a-f')
         [[ $id =~ ^[0-9a-f-]{36}$ ]] || { echo "Could not make a session ID"; exit 1; }
         write_env "$id" "$2" "$wd" 0
         start_one "$CONF/$(short "$id" 8).env"
         echo "  Open it in the Claude app, or here: claude-live attach $(short "$id" 8)" ;;
  add)   [ -n "${2:-}" ] || { echo "usage: claude-live add <session-id> [name]"; exit 1; }
         grep -vx "$2" "$REMOVED" > "$REMOVED.tmp" || true; mv "$REMOVED.tmp" "$REMOVED"
         f=$(ls "$CDIR"/projects/*/"$2".jsonl 2>/dev/null | head -1)
         wd=$HOME; [ -n "$f" ] && { w=$(field "$f" cwd); [ -d "$w" ] && wd=$w; }
         if [ -n "${3:-}" ]; then known "$2" || write_env "$2" "$3" "$wd" 0
         else known "$2" || write_env "$2" "$HOST $(short "$2" 8)" "$wd" 1; fi
         start_one "$CONF/$(short "$2" 8).env" ;;
  remove) [ -n "${2:-}" ] || { echo "usage: claude-live remove <slug|id|name>"; exit 1; }
         for e in $(envs); do
           ( source "$e"; s=$(basename "$e" .env)
             if [ "$s" = "$2" ] || [ "$SESSION_ID" = "$2" ] || [ "$RC_NAME" = "$2" ]; then
               echo "$SESSION_ID" >> "$REMOVED"; $T kill-session -t "$s" 2>/dev/null
               pkill -u "$(id -u)" -f -- "--(resume|session-id) $SESSION_ID" 2>/dev/null
               rm -f "$e"; echo "  - removed $s ($RC_NAME)"; fi )
         done ;;
  account)
    n=${3:-}
    case "${2:-list}" in
      add|login)
        [[ $n =~ ^[a-z0-9_-]+$ ]] || { echo "usage: claude-live account add <name>   (a-z 0-9 _ -)"; exit 1; }
        grep -qx "$n" "$ACCOUNTS" || echo "$n" >> "$ACCOUNTS"
        mkdir -p "$HOME/.claude-$n" "$BASE/$n"
        echo "Sign in for account '$n' with THAT person's Claude account (the one in"
        echo "their phone app): open the link shown, sign in, paste the code back here."
        CLAUDE_CONFIG_DIR="$HOME/.claude-$n" claude auth login || true
        "$0" --account "$n" device-start
        nohup "$0" --account "$n" boot >/dev/null 2>&1 &
        echo "Account '$n' added. Its device shows in that account's app as $HOST-$(id -un)-$n"
        echo "Use it in a terminal with:  claude-as $n" ;;
      remove)
        [ -n "$n" ] || { echo "usage: claude-live account remove <name>"; exit 1; }
        "$0" --account "$n" stop-all; "$0" --account "$n" device-stop
        grep -vx "$n" "$ACCOUNTS" > "$ACCOUNTS.tmp" || true; mv "$ACCOUNTS.tmp" "$ACCOUNTS"
        echo "Account '$n' stopped and removed. Its login is kept in ~/.claude-$n"
        echo "(delete that folder to sign it out for good)." ;;
      list|*)
        echo "$(id -un)'s own login (~/.claude)"
        for a in $(accounts); do echo "$a (~/.claude-$a)"; done ;;
    esac ;;
  list|*)
    # live = running and linked to the app; disconnected = running, but the
    # app can't reach it (see the note above the table); stopped = not running
    show() { echo "== $(label)"
      login_note
      printf '%-10s %-13s %-36s %s\n' SLUG STATE SESSION_ID NAME
      for e in $(envs); do ( source "$e"; s=$(basename "$e" .env); st=stopped
        if running "$SESSION_ID"; then st=live; dropped "$s" && st=disconnected; fi
        printf '%-10s %-13s %-36s %s\n' "$s" "$st" "$SESSION_ID" "$RC_NAME" ); done; }
    show
    if [ -z "$ACCT" ] && [ -z "${CLAUDE_ACCOUNT+x}" ]; then
      for a in $(accounts); do echo; "$0" --account "$a" list | sed '/^attach:/d;/^$/d'; done
    fi
    echo; echo "attach: claude-live [--account <name>] attach <slug>   (leave with Ctrl+B then D)" ;;
esac
EOF
# swap in the new files (a new file, not an overwrite, so running copies of
# these scripts keep working)
local x
for x in claude-session.sh claude-device.sh claude-live claude-as claude-account.inc; do
  chmod 755 "$DIR/$x.new"; mv -f "$DIR/$x.new" "$DIR/$x"
done
chmod 644 "$DIR/claude-account.inc"
}

# =============================================================================
#  Linux (systemd): runs as root, sets up any number of users
# =============================================================================
install_linux() {
if [ "$(id -u)" -ne 0 ]; then
  echo; echo "  ==> Needs root: re-running with sudo (type your password if asked)"
  # give sudo the keyboard as its input, not the curl pipe: with a pipe,
  # sudo cuts the script off from the keyboard (no answers, no sign-in code)
  K=$(kbd); [ "$K" = stdin ] && K=/dev/stdin; [ -n "$K" ] || K=/dev/null
  if [ -f "${BASH_SOURCE[0]:-}" ]; then exec sudo -E bash "${BASH_SOURCE[0]}" "$@" <"$K"; fi
  # Piped from curl: fetch a copy to run with sudo (time-limited, retried)
  TMP=$(mktemp)
  if ! curl -fsSL --connect-timeout 15 --max-time 60 --retry 3 "$SELF_URL" -o "$TMP"; then
    echo "!! Could not download the script again (GitHub slow?). Try again, or run:"
    echo "   curl -fsSL $SELF_URL -o install.sh && sudo bash install.sh"
    exit 1
  fi
  exec sudo -E bash "$TMP" "$@" <"$K"
fi
# Run as "curl ... | sudo bash" from a terminal: the keyboard can't reach us.
if [ ! -t 0 ] && [ -n "${SUDO_USER:-}" ] && [ -z "${USERS:-}" ] \
   && : 2>/dev/null </dev/tty; then
  echo
  echo "  [!]  Run this without sudo. With  ... | sudo bash  sudo cuts the script"
  echo "       off from the keyboard, so questions and the sign-in code can't be typed."
  echo "       Use this instead (it asks for sudo itself):"
  echo
  echo "         curl -fsSL $SELF_URL | bash"
  echo
  exit 1
fi

write_units() { # systemd services, timer, needrestart rule; retire old units
cat > /etc/systemd/system/claude-device@.service <<EOF
[Unit]
Description=Claude Code Remote Control device for %i
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=%i
WorkingDirectory=~
# one device per Claude account of this user (each in its own tmux server)
ExecStart=/usr/local/bin/claude-live devices-start
ExecStop=/usr/local/bin/claude-live devices-stop
RemainAfterExit=yes
TimeoutStartSec=60

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/claude-live@.service <<'EOF'
[Unit]
Description=Claude Code live sessions for %i (Remote Control)
After=network-online.target claude-device@%i.service
Wants=network-online.target

[Service]
Type=oneshot
User=%i
WorkingDirectory=~
ExecStart=/usr/local/bin/claude-live boot
ExecStop=/usr/local/bin/claude-live stop-all
RemainAfterExit=yes
TimeoutStartSec=infinity

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/claude-sync@.service <<'UNIT'
[Unit]
Description=Claude Code: pick up new sessions and restart stopped ones for %i

[Service]
Type=oneshot
User=%i
WorkingDirectory=~
ExecStart=/usr/local/bin/claude-live refresh
# keep sessions/devices it (re)starts running after this check finishes
KillMode=process
UNIT

cat > /etc/systemd/system/claude-sync@.timer <<'UNIT'
[Unit]
Description=Every 5 minutes: keep %i's Claude sessions live

[Timer]
OnBootSec=5min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
UNIT

# Package updates on Ubuntu/Debian run "needrestart", which restarts services
# that use updated libraries. Restarting these would cut off live sessions.
mkdir -p /etc/needrestart/conf.d
cat > /etc/needrestart/conf.d/claude-always-live.conf <<'NR'
# claude-always-live: never restart the Claude services after package updates
$nrconf{override_rc}{qr(^claude-(device|live|sync)@)} = 0;
NR

# Older single-session units from earlier setups: stop them starting at boot
# (left running now so no open session is cut off).
for u in claude-remote.service $(systemctl list-unit-files --no-legend 'claude-session@*' 'claude-ubuntu@*' 2>/dev/null | awk '{print $1}') \
         $(systemctl list-units --all --no-legend 'claude-session@*' 'claude-ubuntu@*' 2>/dev/null | awk '{print $1}'); do
  case $u in *@.service) continue;; esac
  systemctl disable "$u" >/dev/null 2>&1 || true
done
systemctl daemon-reload
}

# Run a command as user $1 on this keyboard (sign-in, adding an account).
# Not with a second sudo: inside the installer's own sudo, that leaves the
# command in the background, where it never gets the keys you type (the
# sign-in code could not be pasted, and Ctrl+C did not stop it).
on_tty_as() { local u=$1; shift
  if [ -t 0 ]; then   # keyboard is stdin: pass it straight on
    if command -v runuser >/dev/null; then runuser -l "$u" -c "$*"; else su - "$u" -c "$*"; fi
  elif command -v runuser >/dev/null; then runuser -l "$u" -c "$*" </dev/tty >/dev/tty 2>&1
  else su - "$u" -c "$*" </dev/tty >/dev/tty 2>&1; fi; }

tty_ok()  { [ -n "$(kbd)" ]; }
# claude-live as user $1 (no keyboard needed)
live_as() { local u=$1; shift; sudo -iu "$u" /usr/local/bin/claude-live "$@"; }
# Offer to sign user $1 (home $2) in right now; $3 = extra account name.
# Fails if there is no keyboard or it was skipped.
sign_in() { local u=$1 h=$2 a=${3:-} ans cmd="'$2/.local/bin/claude' auth login"
  tty_ok || return 1
  if [ -n "$a" ]; then
    warn "$u's extra account '$a' is not signed in, or its login has run out."
    cmd="CLAUDE_CONFIG_DIR='$h/.claude-$a' $cmd"
  else warn "$u is not signed in to Claude, or the login has run out."; fi
  info "Sign in with the SAME account as your Claude phone app:" \
       "open the link shown, sign in, then paste the code back here."
  echo
  kread ans "      > Press Enter to sign in now, or type skip: " || ans=skip
  [ "$ans" != "skip" ] || return 1
  on_tty_as "$u" "$cmd" || true
}
finish_notes() {
  if [ -n "$NEED_LOGIN" ]; then
    step "Still to do: sign in for:$NEED_LOGIN"
    for U in $NEED_LOGIN; do
      info "sudo -iu $U claude auth login     # open the link, sign in, paste the code"
    done
    info "The device and sessions then start, or reconnect, by themselves within 5 minutes."
  fi
  if systemctl is-active --quiet claude-remote 2>/dev/null; then
    step "Old autostart still running"
    info "Once the new sessions show in the app, stop it:" \
         "sudo systemctl stop claude-remote"
  fi
}

# Re-run on a server that is already set up: fix only what is broken.
# Settings are kept, and sessions that work are not restarted.
check_and_fix() {
  local U H a accts renewed fresh out n gone r s
  step "Updating the scripts (running sessions are not touched)"
  write_helpers /usr/local/bin
  write_units
  ok "now v$VERSION; settings kept"
  NEED_LOGIN=""
  for U in $SET_UP; do
    id "$U" >/dev/null 2>&1 || { step "User $U"; warn "user $U no longer exists, skipped"; continue; }
    H=$(getent passwd "$U" | cut -d: -f6)
    step "User $U"
    sudo -u "$U" mkdir -p "$H/.config/claude-sessions"
    [ -f "$H/.config/claude-sessions/live.conf" ] \
      || printf 'PERMISSION_MODE=%s\nMAX_SESSIONS=%s\nMAX_AGE_DAYS=%s\n' "$S_PERM" "${S_MAX:-8}" "$S_AGE" \
           | sudo -u "$U" tee "$H/.config/claude-sessions/live.conf" >/dev/null
    systemctl enable "claude-device@$U" "claude-live@$U" >/dev/null 2>&1 || true
    systemctl enable --now "claude-sync@$U.timer" >/dev/null 2>&1 || true
    # 1. the login
    renewed=0; fresh=""   # fresh = the logins signed in just now ("-" = own)
    if live_as "$U" login-ok; then ok "signed in"
    else
      sign_in "$U" "$H" || true
      if ! live_as "$U" login-ok; then
        NEED_LOGIN="$NEED_LOGIN $U"; warn "not signed in: skipped for now"; continue
      fi
      renewed=1; fresh="-"; ok "signed in again"
    fi
    accts=$(sed -n '/^[a-z0-9_-][a-z0-9_-]*$/p' "$H/.config/claude-sessions/accounts" 2>/dev/null || true)
    for a in $accts; do
      live_as "$U" --account "$a" login-ok && continue
      sign_in "$U" "$H" "$a" || true
      if live_as "$U" --account "$a" login-ok; then renewed=1; fresh="$fresh $a"; ok "extra account '$a' signed in again"
      else warn "extra account '$a' not signed in: later run as $U:  claude-live account login $a"; fi
    done
    # 2. the device: restart it only if it isn't connected, or after a new
    #    sign-in (it can't use the new login until it starts again)
    if [ "$renewed" = 1 ] || ! live_as "$U" device-ok; then
      info "Restarting the device ..."
      systemctl restart "claude-device@$U" || warn "could not restart claude-device@$U"
      for n in $(seq 1 45); do live_as "$U" device-ok && break; sleep 2; done
      if live_as "$U" device-ok; then ok "device connected"
      else info "device still connecting: after a restart its old connection" \
                "can take a few minutes to clear. It keeps trying by itself."; fi
    else ok "device connected"
    fi
    # 3. the sessions: pick up new ones, reconnect the ones that dropped
    #    (after a new sign-in: every one started before it, as all of them
    #    ran on the old login), start the ones that stopped; leave the rest
    for a in "" $accts; do
      r=0; case " $fresh " in *" ${a:--} "*) r=1 ;; esac
      out=$( { set -- ${a:+--account "$a"}
               live_as "$U" "$@" sync
               [ "$r" = 1 ] && live_as "$U" "$@" reconnect-all
               live_as "$U" "$@" start; } 2>&1 || true)
      printf '%s\n' "$out" | grep -E '^  [-+~>!]' | sed 's/^  /      /' || true
      # reconnected but its old Claude was still closing: not started yet
      gone=""
      for n in $(printf '%s\n' "$out" | sed -n 's/^  ~ \([^ ]*\) reconnecting.*/\1/p'); do
        printf '%s\n' "$out" | grep -q "^  > $n started" || gone="$gone $n"
      done
      [ -z "$gone" ] || warn "still closing, so not started yet:$gone (the 5-minute check starts them)"
      n=0
      for s in $(printf '%s\n' "$out" | sed -n 's/^  = \([^ ]*\) already running.*/\1/p'); do
        case " $gone " in *" $s "*) ;; *) n=$((n+1)) ;; esac
      done
      ok "${a:+account $a: }$n session(s) were already running and left as they are"
    done
  done
  banner "Done: checked and fixed" "Settings and working sessions were kept."
  finish_notes
  step "Check it (as each user)"
  info "claude-live list                 sessions and their state"
  echo
}

ALL_USERS=$(awk -F: '$3>=1000 && $3<60000 && $7!~/(nologin|false)$/ {printf "%s:%s ",$1,$6}' /etc/passwd)
DEFAULT_USERS=""   # suggest only users who already use Claude; else everyone
for e in $ALL_USERS; do [ -d "${e#*:}/.claude" ] && DEFAULT_USERS="$DEFAULT_USERS${e%%:*} "; done
[ -n "$DEFAULT_USERS" ] || for e in $ALL_USERS; do DEFAULT_USERS="$DEFAULT_USERS${e%%:*} "; done

# Already set up on this server? (users whose services start at boot)
SET_UP=$(ls /etc/systemd/system/multi-user.target.wants/ 2>/dev/null \
         | sed -n 's/^claude-live@\(.*\)\.service$/\1/p' | tr '\n' ' ')
SET_UP=${SET_UP% }
# The answers given last time: kept by "check and fix", and offered as the
# defaults when setting up again
S_PERM=auto; S_MAX=""; S_AGE=30
for u in $SET_UP; do
  f="$(getent passwd "$u" | cut -d: -f6)/.config/claude-sessions/live.conf"
  [ -f "$f" ] || continue
  v=$(sed -n 's/^PERMISSION_MODE=//p' "$f")
  case "$v" in auto|acceptEdits|default|bypassPermissions|dontAsk|plan) S_PERM=$v ;; esac
  v=$(sed -n 's/^MAX_SESSIONS=//p' "$f"); [[ $v =~ ^[0-9]+$ ]] && S_MAX=$v
  v=$(sed -n 's/^MAX_AGE_DAYS=//p' "$f"); [[ $v =~ ^[0-9]+$ ]] && S_AGE=$v
  break
done

banner "Claude Code always-live  v$VERSION" "$(hostname)  |  Linux" \
       "Press Enter to keep the value shown in [brackets]."
if [ -n "$SET_UP" ] && [ -z "${USERS:-}" ]; then
  ask MODE "Already set up on this server for: $SET_UP" "1" \
      "1 = check and fix (recommended): update, sign in again where the" \
      "    login ran out, reconnect sessions that dropped. Keeps your" \
      "    settings and every session that is working. No other questions." \
      "2 = set up again: go through all the questions (restarts every session)"
fi
if [ "${MODE:-2}" = "1" ]; then check_and_fix; return; fi

ask USERS "Linux users to set up" "${SET_UP:-${DEFAULT_USERS% }}" \
    "Space separated. Only real people, not service accounts."
ask PERMISSION_MODE "Permission mode" "$S_PERM" \
    "auto (recommended) | acceptEdits | default | bypassPermissions"
MEM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
SUGGEST=$(( (MEM_MB - 1024) / 500 )); [ "$SUGGEST" -lt 1 ] && SUGGEST=1; [ "$SUGGEST" -gt 8 ] && SUGGEST=8
ask MAX_SESSIONS "Max live sessions per user" "${S_MAX:-$SUGGEST}" \
    "This server has ${MEM_MB} MB RAM; each session uses about 300-450 MB."
ask MAX_AGE_DAYS "Keep sessions used within the last N days" "$S_AGE"
ask START_NOW "Start everything now?" "1" \
    "1 = yes    0 = only at next boot"
ask SHARE_MODE "How do people use Claude on this server?" "1" \
    "1 = one Claude account per Linux user" \
    "2 = also other people's Claude accounts on the SAME Linux user" \
    "    (same home and files; each signs in with their own account)"
EXTRA_ACCOUNTS=${EXTRA_ACCOUNTS:-}   # non-interactive form: "user:name user:name"
if [ "$SHARE_MODE" = "2" ] && [ -z "$EXTRA_ACCOUNTS" ]; then
  for U in $USERS; do
    x=""; ask x "Extra people on the Linux user '$U'" "" \
      "Names, space separated, e.g.  ravi anu" \
      "Each gets their own settings folder (~/.claude-<name>) and signs in" \
      "with their own Claude account. Press Enter for none."
    for n in $x; do EXTRA_ACCOUNTS="$EXTRA_ACCOUNTS $U:$n"; done
  done
fi

step "Installing packages (tmux, curl)"
MISSING=""
for c in tmux curl pgrep; do command -v $c >/dev/null || MISSING="$MISSING $c"; done
MISSING=${MISSING/pgrep/procps}
if [ -n "$MISSING" ]; then
  if command -v apt-get >/dev/null; then        # Ubuntu, Debian
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $MISSING
  elif command -v dnf >/dev/null; then          # Amazon Linux 2023, RHEL/Rocky/Alma 8+, Fedora
    dnf install -y -q ${MISSING/procps/procps-ng}
  elif command -v yum >/dev/null; then          # Amazon Linux 2, CentOS 7
    yum install -y -q ${MISSING/procps/procps-ng}
  elif command -v zypper >/dev/null; then       # SUSE (Azure / Google Cloud images)
    zypper --non-interactive install $MISSING
  else
    echo "!! Please install:$MISSING  then re-run"; exit 1
  fi
fi
TMUX_BIN=$(command -v tmux)

write_helpers /usr/local/bin

write_units


NEED_LOGIN=""
for U in $USERS; do
  id "$U" >/dev/null 2>&1 || { step "User $U"; warn "user $U does not exist, skipped"; continue; }
  H=$(getent passwd "$U" | cut -d: -f6)
  step "User $U"
  if [ ! -x "$H/.local/bin/claude" ]; then
    info "Installing Claude Code for $U ..."
    sudo -iu "$U" bash -c 'curl -fsSL https://claude.ai/install.sh | bash' >/dev/null
  fi
  sudo -u "$U" mkdir -p "$H/.config/claude-sessions"
  printf 'PERMISSION_MODE=%s\nMAX_SESSIONS=%s\nMAX_AGE_DAYS=%s\n' "$PERMISSION_MODE" "$MAX_SESSIONS" "$MAX_AGE_DAYS" \
    | sudo -u "$U" tee "$H/.config/claude-sessions/live.conf" >/dev/null
  systemctl enable "claude-device@$U" "claude-live@$U" >/dev/null 2>&1
  systemctl enable --now "claude-sync@$U.timer" >/dev/null 2>&1
  # Not signed in, or the login has run out? Offer to sign in right now
  # (needs a keyboard).
  live_as "$U" login-ok || sign_in "$U" "$H" || true
  # Extra Claude accounts for this same user (same home and files, own login)
  for pair in $EXTRA_ACCOUNTS; do
    [ "${pair%%:*}" = "$U" ] || continue
    n=${pair#*:}
    [[ $n =~ ^[a-z0-9_-]+$ ]] || { warn "skipped extra account '$n': use only a-z 0-9 _ -"; continue; }
    echo; info "Extra account '$n' (settings folder ~/.claude-$n)"
    if tty_ok; then
      on_tty_as "$U" "/usr/local/bin/claude-live account add $n" || true
    else
      warn "no keyboard: later run as $U:  claude-live account add $n"
    fi
  done
  if sudo -iu "$U" "$H/.local/bin/claude" auth status 2>/dev/null | grep -q '"loggedIn": true'; then
    LOGIN_OK=1; sudo -iu "$U" /usr/local/bin/claude-live login-ok || LOGIN_OK=0
    sudo -iu "$U" /usr/local/bin/claude-live sync | sed 's/^  /      /'
    if [ "$START_NOW" = "1" ]; then
      systemctl restart "claude-device@$U"
      systemctl restart --no-block "claude-live@$U"
    fi
    if [ "$LOGIN_OK" = 1 ]; then ok "ready: device + live sessions"
    else NEED_LOGIN="$NEED_LOGIN $U"; warn "the Claude login has run out: sessions can't reach the app"; fi
  else
    NEED_LOGIN="$NEED_LOGIN $U"
    warn "not signed in yet"
  fi
done

banner "Done" \
       "Starts at every boot:  claude-device@<user>, claude-live@<user>" \
       "Every 5 minutes:       claude-sync@<user>.timer (new sessions, restarts)"
finish_notes
step "Manage sessions (as each user)"
info "claude-live list                 sessions and their state" \
     "claude-live remove <name>        stop one for good" \
     "claude-live account add <name>   another person's account on this user"
echo
}

# =============================================================================
#  macOS (launchd): runs as the logged-in user, sets up that user
# =============================================================================
install_mac() {
[ "$(id -u)" -ne 0 ] || { echo "On macOS run this as your Mac user, without sudo."; exit 1; }
local BIN="$HOME/.local/bin" AGENTS="$HOME/Library/LaunchAgents" CONF="$HOME/.config/claude-sessions"
local UID_N; UID_N=$(id -u)
local LABELS="com.claude.device com.claude.live com.claude.sync"
export PATH="$BIN:/opt/homebrew/bin:/usr/local/bin:$PATH"

if [ "${1:-}" = "--uninstall" ]; then
  for l in $LABELS; do
    launchctl bootout "gui/$UID_N/$l" 2>/dev/null || true
    rm -f "$AGENTS/$l.plist"
  done
  tmux -L claude-device kill-server 2>/dev/null || true
  tmux -L claude-live kill-server 2>/dev/null || true
  rm -f "$BIN/claude-live" "$BIN/claude-session.sh" "$BIN/claude-device.sh"
  echo "Removed. Session list kept in $CONF (delete it if not needed)."
  exit 0
fi

MEM_MB=$(( $(sysctl -n hw.memsize) / 1048576 ))
SUGGEST=$(( (MEM_MB - 4096) / 500 )); [ "$SUGGEST" -lt 1 ] && SUGGEST=1; [ "$SUGGEST" -gt 8 ] && SUGGEST=8
banner "Claude Code always-live  v$VERSION" \
       "$(scutil --get ComputerName 2>/dev/null || hostname -s)  |  macOS  |  user $(id -un)" \
       "Press Enter to keep the value shown in [brackets]."
# answers given last time are the defaults
local S_PERM=auto S_MAX=$SUGGEST S_AGE=30 v
if [ -f "$CONF/live.conf" ]; then
  v=$(sed -n 's/^PERMISSION_MODE=//p' "$CONF/live.conf")
  case "$v" in auto|acceptEdits|default|bypassPermissions|dontAsk|plan) S_PERM=$v ;; esac
  v=$(sed -n 's/^MAX_SESSIONS=//p' "$CONF/live.conf"); [[ $v =~ ^[0-9]+$ ]] && S_MAX=$v
  v=$(sed -n 's/^MAX_AGE_DAYS=//p' "$CONF/live.conf"); [[ $v =~ ^[0-9]+$ ]] && S_AGE=$v
fi
ask PERMISSION_MODE "Permission mode" "$S_PERM" \
    "auto (recommended) | acceptEdits | default | bypassPermissions"
ask MAX_SESSIONS "Max live sessions" "$S_MAX" \
    "This Mac has ${MEM_MB} MB RAM; each session uses about 300-450 MB."
ask MAX_AGE_DAYS "Keep sessions used within the last N days" "$S_AGE"
ask NO_SLEEP "Keep this Mac awake and restart it after a power cut?" "1" \
    "1 = yes (asks for your Mac password)    0 = no"
ask START_NOW "Start everything now?" "1" \
    "1 = yes    0 = at next login"

if ! command -v tmux >/dev/null; then
  if ! command -v brew >/dev/null; then
    echo "!! tmux is needed and Homebrew is not installed."
    echo "   Install Homebrew from https://brew.sh , then re-run this script."
    exit 1
  fi
  step "Installing tmux"; brew install tmux
fi
local TMUX_BIN; TMUX_BIN=$(command -v tmux)
if [ ! -x "$BIN/claude" ]; then
  step "Installing Claude Code"; curl -fsSL https://claude.ai/install.sh | bash
fi
mkdir -p "$BIN" "$AGENTS" "$CONF"
printf 'PERMISSION_MODE=%s\nMAX_SESSIONS=%s\nMAX_AGE_DAYS=%s\n' "$PERMISSION_MODE" "$MAX_SESSIONS" "$MAX_AGE_DAYS" > "$CONF/live.conf"

write_helpers "$BIN"

# AbandonProcessGroup keeps the tmux servers running after the launcher exits.
plist() { # label program args...
  local label=$1; shift
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
    echo '<plist version="1.0"><dict>'
    echo "  <key>Label</key><string>$label</string>"
    echo '  <key>ProgramArguments</key><array>'
    for a in "$@"; do echo "    <string>$a</string>"; done
    echo '  </array>'
    if [ -n "${INTERVAL:-}" ]; then
      echo "  <key>StartInterval</key><integer>$INTERVAL</integer>"
    else
      echo '  <key>RunAtLoad</key><true/>'
    fi
    echo '  <key>AbandonProcessGroup</key><true/>'
    echo "  <key>WorkingDirectory</key><string>$HOME</string>"
    echo '  <key>EnvironmentVariables</key><dict>'
    echo "    <key>PATH</key><string>$BIN:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>"
    echo '  </dict>'
    echo "  <key>StandardOutPath</key><string>/tmp/$label.$(id -un).log</string>"
    echo "  <key>StandardErrorPath</key><string>/tmp/$label.$(id -un).log</string>"
    echo '</dict></plist>'
  } > "$AGENTS/$label.plist"
}
plist com.claude.device "$BIN/claude-live" devices-start
plist com.claude.live   "$BIN/claude-live" boot
INTERVAL=300 plist com.claude.sync "$BIN/claude-live" refresh

if [ "$NO_SLEEP" = "1" ]; then
  step "Keeping the Mac awake (your password may be asked)"
  sudo pmset -a sleep 0 disksleep 0 autorestart 1 || echo "!! pmset failed; set it in System Settings > Energy"
  sudo pmset -a womp 1 2>/dev/null || true
fi

if ! "$BIN/claude-live" login-ok && [ -r /dev/tty ]; then
  step "Not signed in to Claude, or the login has run out"
  info "Sign in with the SAME account as your Claude phone app."
  read -r -p "      > Press Enter to sign in now, or type skip: " ans </dev/tty || ans=skip
  [ "$ans" = "skip" ] || claude auth login </dev/tty || true
fi
if claude auth status 2>/dev/null | grep -q '"loggedIn": true'; then
  claude-live sync
  if [ "$START_NOW" = "1" ]; then
    for l in $LABELS; do launchctl bootout "gui/$UID_N/$l" 2>/dev/null || true; done
    tmux -L claude-device kill-server 2>/dev/null || true
    launchctl bootstrap "gui/$UID_N" "$AGENTS/com.claude.device.plist"
    launchctl bootstrap "gui/$UID_N" "$AGENTS/com.claude.live.plist"
    launchctl bootstrap "gui/$UID_N" "$AGENTS/com.claude.sync.plist"
    banner "Done" "Started. Give it a minute, then run:  claude-live list"
  else
    banner "Done" "Everything starts at your next login."
  fi
else
  echo
  echo "!! Not signed in to Claude yet. Run:  claude auth login"
  echo "   then re-run this script."
fi

echo
local FV AUTO
FV=$(fdesetup status 2>/dev/null || true)
AUTO=$(defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null || true)
if [ "$AUTO" != "$(id -un)" ]; then
  echo "NOTE: automatic login is not set for $(id -un). After a restart nothing starts"
  echo "      until you log in. Set it in System Settings > Users & Groups."
  case "$FV" in *"On"*) echo "      (FileVault is on, which blocks automatic login.)";; esac
fi
echo "Manage sessions:  claude-live list | add <id> | remove <slug> | attach <slug>"
}

case "$OS" in
  Linux)  install_linux "$@" ;;
  Darwin) install_mac "$@" ;;
  *)      echo "Unsupported system: $OS (Linux and macOS only)"; exit 1 ;;
esac
