# claude-always-live

Keep Claude Code sessions live on your servers and Macs. Every session stays
connected to Remote Control, comes back by itself after a reboot, and the
machine shows under **Devices** in the Claude app so you can start new
sessions on it from your phone.

## What the script does

For each user you choose, it:

1. Installs **tmux** and **Claude Code** if they are missing, and if a user
   isn't signed in, asks you to sign in right there (use the same Claude
   account as your phone app).
2. Starts a **Remote Control device** for that user, so the machine appears
   under *Devices* in the Claude app.
3. Finds that user's sessions used in the last 30 days (up to 8 by default)
   and keeps each one **live with Remote Control on**, in its own tmux session.
4. **Every 5 minutes** picks up new sessions (started in a terminal or the
   desktop app), restarts any live session that stopped, and after you sign
   in again reconnects sessions that lost the app.
5. Sets this up as background services (systemd on Linux, launchd on macOS),
   so after every reboot the device and all sessions reconnect on their own.
6. Answers Claude's start-up questions ("trust this folder?",
   "enable Remote Control?") automatically, so nothing waits at a prompt.
7. Turns off older Claude autostart services at boot, if it finds them.

Sessions stay live until you remove them with `claude-live remove`.
Running the script again is safe: it updates everything, keeps your session
list, and never starts a session that is already open.

## Install — one command for every machine

Latest version: see [CHANGELOG.md](CHANGELOG.md). To install a fixed
version, put the tag in the link instead of `main`, e.g. `.../v1.2.0/install.sh`.

Linux servers (Ubuntu, Debian, RHEL/Rocky/Alma, Fedora, openSUSE), AWS / Google
Cloud / Azure VMs, and Macs all use the same command:

```bash
curl -fsSL https://raw.githubusercontent.com/sreekanthvp7/claude-always-live/main/install.sh | bash
```

The script checks which system it is on:

- **Linux:** asks for sudo itself and sets up every user you choose (systemd).
  Run it **without** `sudo` in front of `bash`: with `... | sudo bash`, sudo
  cuts the script off from the keyboard, so you can't answer the questions
  or paste the sign-in code. (The script stops and tells you if you do.)
- **macOS:** run it as the Mac user, **without** sudo (launchd). Turn on
  automatic login (System Settings → Users & Groups) so it starts after a
  restart; that isn't possible while FileVault is on.
  Uninstall: `bash install.sh --uninstall`

It asks a few questions; pressing Enter keeps the default:

| Question | Default | Notes |
|---|---|---|
| Users to set up (Linux) | users who already use Claude | Leave out service accounts |
| Permission mode | `auto` | Recommended. Never `bypassPermissions` |
| Max live sessions per user | based on RAM, max 8 | ~300-450 MB each |
| Keep sessions used within N days | 30 | |
| Keep the Mac awake (macOS) | yes | |
| Start now | yes | |
| How people use Claude (Linux) | 1 | 1 = own Linux user each, 2 = extra accounts on the same user |

## Running it again on a server that is already set up

Use the same command. On Linux it asks one question instead:

- **1 – check and fix** (press Enter): updates the scripts, asks you to sign
  in only where a login has run out, restarts the device only if it isn't
  connected (or after a new sign-in), and reconnects only the sessions that
  dropped. Your settings stay as they are, and sessions that work keep
  running. This is the one to use when sessions show as disconnected.
- **2 – set up again**: all the questions, with your previous answers as the
  defaults. Restarts every session.

## After install

```bash
# Link the machine to your Claude account: sign in once per user, with the
# SAME account as your Claude phone app. Open the link it prints, sign in,
# paste the code back. The device and sessions then start by themselves.
sudo -iu <user> claude auth login

# If the server had an older Claude autostart, stop it once
# (the script already disabled it for the next boot)
sudo systemctl stop claude-remote

# Check everything is running (as the user). It also warns at the top
# when the Claude login has run out.
claude-live list
```

## More than one person on a server

The installer asks how people use Claude on the server:

| Choice | How it works | When to use |
|---|---|---|
| **1** – one account per Linux user | Each person gets their own Linux user (`sudo adduser ravi`) and signs in with their own Claude account | Best: separate files and permissions |
| **2** – several accounts on the same user | Extra people sign in with their own Claude account but work as the same Linux user (e.g. `ubuntu`), same home and files | When everyone must work in the same folders |

Either way, each person's sessions show **only in their own Claude app**,
and the server shows under their *Devices* (e.g. `server1-ubuntu-ravi`).

With choice 2, as that Linux user:

```bash
claude-live account add ravi      # Ravi signs in with HIS Claude account
claude-live account list
claude-as ravi                    # Ravi uses Claude in a terminal
claude-live --account ravi list   # Ravi's live sessions
claude-live account remove ravi   # stop Ravi's device and sessions
```

Note: with choice 2 everyone's Claude can change everyone's files on that
user, and two people editing the same file at once can overwrite each other.

## Day-to-day (as each user)

| Command | What it does |
|---|---|
| `claude-live list` | Show sessions: **live**, **disconnected** (running, but the app can't reach it) or **stopped**. Warns when the login has run out |
| `claude-live sync` | Pick up new sessions used recently |
| `claude-live new "<name>" [folder]` | Start a new live session (best for long work: it keeps the same app entry for good) |
| `claude-live add <id> [name]` | Keep a specific session live |
| `claude-live remove <name>` | Stop a session for good |
| `claude-live attach <name>` | Open a session's terminal (`Ctrl-b d` to leave) |
| `claude-live start` | Start any sessions that aren't running, and reconnect disconnected ones now |
| `claude-live restart <name>` | Restart one session (or `all`), e.g. one the app shows with a crossed-out screen icon |
| `claude-live refresh` | What the 5-minute check runs: new sessions, restart stopped ones, reconnect after a new sign-in |

## ⚠️ Take care

- **Your Claude account is now a key to the server.** Anyone who can use it
  (phone, web) can run commands on the machine as those users. Turn on
  2-step verification.
- **`auto` mode acts without asking each time.** A safety check still
  blocks risky actions, but if a user has passwordless sudo, Claude effectively
  has root. Never choose `bypassPermissions` on a server.
- **This runs as root and comes from this repo.** Whoever can push here
  controls what runs on every server that installs it. Keep the GitHub account
  secure, and never commit passwords, keys or tokens (the repo is public).
- **Sessions started from the app move to a new entry once.** The first time
  the machine restarts, the app's original entry for that session stays
  "disconnected" and the same conversation comes back as a new entry with
  the same name and full history. Carry on in the new one and delete the old
  one. From then on it keeps the same entry through every restart.
  To avoid even that once, start long work with `claude-live new "<name>"`.
- **"Chat on <server>" entries after a reconnect.** If the app no longer has
  a session's old entry (deleted, or expired), it comes back as a new entry
  named "Chat on <server>", without its earlier messages shown in the app.
  The conversation is still on the server and Claude carries on from it.
  Rename the entry in the app to keep track of it.
- **Renaming a session is fine** (in the app, or with `/rename` in its
  terminal). It stays live, and after a restart it comes back under the new
  name; `claude-live list` shows the new name within 5 minutes.
- **Deleting a session in the app doesn't stop it on the server.** Use
  `claude-live remove <name>`.
- **RAM:** each live session uses about 300-450 MB. Lower "max sessions" on
  small VMs.
- **Logins run out.** A Claude login has a time limit. When it runs out, the
  sessions keep running on the server but show as disconnected in the app,
  and `claude-live list` says *"The Claude login has run out"*. Sign in again
  as that user (`sudo -iu <user> claude auth login`, or for an extra account
  `claude-live account login <name>`). The device and sessions then reconnect
  by themselves within 5 minutes (right away: `claude-live start`). Or run
  the install command again and press Enter: it signs in and reconnects in
  one go. A login lasts about 4 weeks; `claude-live list` shows the date. A
  long-lived token from `claude setup-token` doesn't help here: Remote
  Control only works with a normal sign-in.
- **Each extra account (choice 2) can run anything that Linux user can.**
  Only add people you trust with that user's files.
- **Only pick real users.** Don't set it up for service accounts (webmin,
  monitoring tools, etc.).
- **macOS:** automatic login means anyone with physical access gets your
  desktop.
