# 005: A locked GPG key tells you, and fewer commands

- **Status:** Approved
- **Date:** 2027-01-01
- **Related:** [design 003](003-multiple-macs.md)

## Goal

1. A Mac that cannot read its Telegram secrets says so in its own topic, with the command that fixes it.
2. Nothing that `herd` starts stops a working bot while the key is locked.
3. Fewer top-level commands, and short names in Telegram.

Not goals: unlocking a key from Telegram, asking for a passphrase in the background, and refusing a
restart that launchd makes. launchd stops the old process before it starts the new one.

## Why it is silent today

GPG forgets the passphrase after its cache time and after every restart of the Mac. Then:

- Each job reads the secrets before it sends, and fails there. `run tempwatch` and `run update` even fail
  before they do their work. The running bot still has the token in memory, but nobody asks it.
- A bot that starts with a locked key exits. launchd starts it again every 10 seconds. After 10 minutes the
  gateway says "idle", without a reason.

## Approaches

How a bot without its token reaches the gateway:

| | Trade-off |
|---|---|
| A status key made from the token, saved on each Mac | Proves that the Mac once had the token. Saves a link key on disk for the first time |
| **The Tailscale identity alone (chosen)** | Saves nothing. An allowed Mac could send a false status about itself |
| No ping: the gateway only says "online, but herd is silent" | No new listener, but it can only guess the reason |

May updates restart the bot? **Yes, after the key check (chosen).** The alternative, updates only from a
terminal, costs a command on every Mac for each version and protects nothing more.

## What you see

| Situation | In Telegram |
|---|---|
| All connected | Nothing. 🟢 in `/list_clients` |
| The key locks, the bot runs | The normal problem report in the Mac's topic, with `Telegram secrets · unavailable` and the unlock command. Then every hour, not every 5 minutes. The next report after the unlock says healthy |
| An update is due, the key is locked | "⚪ Update skipped", with the unlock command |
| A client's bot restarts, the key is locked | Within about a minute, from the gateway, in the client's topic: "🔒 laptop restarted and cannot read its Telegram key. Run `herd unlock credentials` there". 🔒 in `/list_clients`. Its alerts follow through the gateway |
| The key is unlocked | The waiting bot goes on by itself: "▶️ laptop bot is back" from the bot, or "🟢 connected again" |
| Neither Telegram nor the gateway is reachable | "💤 idle, last seen 14:02" after 10 minutes, as now |
| The gateway's bot restarts, its key is locked | Each client says after 10 minutes that it cannot reach the gateway. The text adds: "If it just restarted, run `herd unlock credentials` there" |
| A single Mac's bot restarts, its key is locked | Nothing until the unlock, then the saved alerts. The menu bar shows the problem |

## Design

### Saved alerts

- `Telegram.notifier` returns a messenger that saves to a new table, `outbox`, when the key is locked. Any other
  failure still fails the job. So `tempwatch` measures again, and its alerts are kept.
- The running bot sends the saved alerts every 5 seconds, oldest first, and deletes each one after Telegram
  accepts it. A crash between the two can repeat an alert; it cannot lose one.
- A job that can read the key sends them too, because a `notifier` has no bot.
- The table keeps the newest 50 for 24 hours. A message that is more than 5 minutes late starts with its time.
- A health report replaces the saved one before it when the status is the same, so a night of repeats is one message.
- Only text is saved. The log file of a failed update stays on the Mac.
- While `Telegram secrets` is the only problem, the health check reports it every hour, as the
  reminder about Tailscale does (`Outage.interval`). Other problems keep their 5 minutes.

### Updates and restarts

- `run update` with a locked key skips the whole run, as now, but records `SKIPPED` and saves the alert.
  It does not try again by itself: send `/run_update` after the unlock, or wait for the next scheduled run.
- `herd install`, **Update and restart** and the menu bar app keep their check before they stop anything.

### A bot that waits

- `run bot` with a locked key stays up and tries to read the secrets every 30 seconds. Other failures, such as a
  missing secret, still exit.
- It writes `bot_ready` only after it connects, so the check after an update does not change.

### The ping

- A waiting client connects to TCP 47601 on each of the owner's Macs, each time it has tried its key. Only a gateway listens there,
  on its Tailscale address. There is no TLS: Tailscale encrypts the connection.
- The gateway accepts it only if `Tailnet.owned` confirms the device **and** you allowed that device before. The
  device ID comes from Tailscale, not from the message, so a Mac can speak only for itself.
- It carries up to 10 saved alerts as plain text, at most 3,800 characters each. The rest follow in the next ping. The gateway
  writes the 🔒 text itself. It adds no buttons and runs nothing. It answers each alert after Telegram accepted it, and
  the client then deletes it.
- The gateway never sends a command, topic or token on this port. A ping cannot add a Mac.
- It saves `locked` in the existing `announced` column, so a restart of the gateway repeats nothing. An older
  version reads any other value as "not connected".
- A locked Mac that then goes to sleep gets no idle message; `/list_clients` shows when it was last connected.
- Another account on one of the owner's Macs could listen on the port and read these alerts. They hold no secrets.
- A gateway with an older version does not listen there. The Mac then becomes idle, as now.
- A tailnet with its own access rules must allow the port.

### The error

``Cannot access GPG key FINGERPRINT; run `herd unlock credentials` in a terminal.``

Without a readable fingerprint: ``Cannot access the GPG key; …``. Logs and jobs use this text. The health report keeps its shorter
line, because the menu bar window turns it into a button that copies the command.

### The log

`/tmp/herdofmacs.jsonl` is readable for every account on the Mac. It moves to `$XDG_STATE_HOME/herdofmacs/herdofmacs.jsonl`,
by default `~/.local/state/herdofmacs/`, and only its owner can read it. launchd does not know `XDG_STATE_HOME`, so
`herd install` writes the full path into the jobs. An update does not rewrite the update job, so the old path must
work until the menu bar app has done that.

### Command names

| Before | After |
|---|---|
| `herd read status`, and the 9 other `read` commands | `herd get status` … `herd get temps` |
| `herd print completions` | `herd completions` |
| `herd repair config` | `herd check config --repair` |
| `/read_status`, `/read_vitals`, `/read_history`, `/read_cpu`, `/read_load`, `/read_memory`, `/read_swap`, `/read_thermals`, `/read_update_log` | `/status`, `/vitals`, `/history`, `/cpu`, `/load`, `/memory`, `/swap`, `/thermals`, `/update_log` |

- An old name runs nothing and replies with the new one, in both places.
- The `apple-temps` alias stays. `herd install` recognises completion files with the old and the new header.
- Update all Macs together. An older client does not know `/status`.

## Rules in AGENTS.md that change

- Commands: `completions` joins `version` and `help` as a name without a verb. Telegram has its own short names for
  the reports; the test keeps the table of both.
- "Keep both checks: the shared key, and `Tailnet.owned`" stays for commands. The status port has only the second,
  and may never carry a command.

## Order

1. Command names, with the migration note, README and website guide.
2. The error, saved alerts, updates and the waiting bot.
3. The log's new place.
4. The ping, design 003 and the website's [security model](https://herdofmacs.dev/security/).

Each is one pull request. The first goes into 0.14.0, the others into 0.15.0.

## Tests

No real credentials, network or jobs, as now:

- A locked key saves the alert; the bot sends it once, in order; a failed send keeps it.
- `tempwatch` measures with a locked key. `run update` starts no tool and records `SKIPPED`.
- The secrets problem alone is reported once an hour; with a second problem, every 5 minutes.
- The bot waits for a locked key, goes on after the unlock, and exits for other failures.
- The gateway refuses a ping from a device that is foreign, tagged, unknown, waiting or refused, and posts one
  message for many pings. A ping that holds a command runs nothing.
- Each old name replies with the new one.

By hand, on the gateway and the laptop: lock the key with `gpgconf --kill gpg-agent`, with the bot running and then restarted.
