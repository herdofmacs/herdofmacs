# 003: One Telegram chat for several Macs

- **Status:** Proposed. Choose option A, option B, or B first and A later.
- **Date:** 2026-12-30
- **Related:** [design 001](001-swift-cli.md), [issue 5](https://github.com/herdofmacs/herdofmacs/issues/5)

## Goal

Control every Mac from one Telegram chat, and know which ones are connected.

- The main Mac is an always-on Mac. It answers in the main chat. Every other Mac has its own topic.
- Adding a Mac takes a few minutes, including the tenth one.
- Macs that travel, sleep or lose their network are normal, not errors.

Not goals: choosing a new main Mac automatically, controlling Macs that belong to other
people, running shell commands from Telegram, and sending free text to a model.

## Why this needs a design

Telegram gives each bot one queue of incoming messages. If two Macs read it, each takes
messages meant for the other. Sending has no such limit: any Mac with the token can send.

So either each Mac has its own bot (A), or one Mac reads and passes commands on (B).

| | A: one bot per Mac | B: one bot, linked by Tailscale |
|---|---|---|
| Bots for 10 Macs | 10 | 1 |
| Chat | Private group with topics | Private chat with topics |
| To add a Mac | Create a bot, add it to the group, store its token | Install Tailscale, store the shared token, tap Allow |
| Needs | Internet | Internet, and Tailscale for commands |
| Main Mac is down | Other Macs still take commands | No Mac takes commands. Alerts still arrive |
| Tailscale is down on a Mac | No effect | That Mac takes no commands. Its alerts still arrive |
| A Mac is lost | Revoke its bot | Remove it from Tailscale, and replace the shared token on every Mac |
| New code | Less | More: a listener, a client and a queue |

**Recommendation: B.** Its daily cost does not grow with the number of Macs. A stays possible
for people without Tailscale, because both use the shared part below.

## Shared part

### Sending and listening are separate

`telegram.enabled` keeps its meaning: whether this Mac uses Telegram at all. A new setting
says where its commands come from:

```yaml
telegram:
  enabled: true
  commands: telegram   # telegram (default), main-mac (option B) or none
```

| Value | This Mac |
|---|---|
| `telegram` | Reads its bot's queue, as today |
| `main-mac` | Sends to Telegram, and gets its commands from the main Mac |
| `none` | Sends alerts only. The bot job is not installed |

In code, `BotTransport` splits into a sender and a source of updates. `BotLoop`, the
dispatcher and the commands stay the same for every source.

### Topics choose the Mac

- A command in a topic goes to that topic's Mac. A command in the main chat goes to the main Mac.
- A button goes to the Mac that sent it, so button data needs no Mac name.
- Alerts, replies, "typing" and log files go to the sending Mac's topic.
- If a topic was deleted, its Mac's messages go to the main chat with the Mac's name in front,
  and the topic is created again.

### Who may send commands

The sender must be the owner, and the chat must be the configured one. Today only the chat is
checked. Messages that do not start with `/` stay ignored.

### Commands expire after 1 hour

A command older than 1 hour is not run, and the Mac says so once in its topic. This covers
every command: an old `/update` is dangerous, and an old `/status` is useless. The Mac checks
the age just before running, so a Mac that sleeps in between is covered too.

### `/list_machines`

`herd list-machines` in a terminal, on the main Mac.

```
🟢 mini     main
🟢 studio   connected
💤 laptop   idle, last seen 23:14
```

- **Idle** means 10 minutes without contact, the limit that the menu bar already uses.
- The main Mac sends a silent message when a Mac joins, becomes idle and returns.
- A returning Mac must stay in contact for 2 minutes before the message is sent.
- A sleeping Mac wakes briefly by itself. It makes contact only when `pmset -g systemstate`
  lists `Graphics`, which should mean that it is fully awake.
- After the main Mac starts, it waits 10 minutes before it marks any Mac idle.
- State is saved only after Telegram accepts the message, as `PowerEvents` does.
- Other Macs do not send "bot is back" and "bot is pausing". Boot and shutdown messages stay.

A `machines` table in `herdofmacs.db` on the main Mac holds the name, ID, topic, first and
last contact, and the last announced state.

## Option A: one bot per Mac

```
Herd (private group: you and the bots)
├── General   mini      ← bot 1
├── studio    studio    ← bot 2
└── laptop    laptop    ← bot 3
```

Each Mac reads its own bot's queue and ignores messages outside its topic. No Mac needs to
reach another.

**Add a Mac:** create a bot in BotFather, make it an administrator of the group so that it
sees every message and can create its topic, store its token and the group's ID in dotsecenv,
then run `herd install`.

**Contact:** every 5 minutes, each bot sends the main Mac's bot a private message. Telegram has
allowed this since Bot API 10.0, if both bots turn on bot-to-bot communication. The main bot
accepts it only from bots the owner has allowed, and never answers, so no loop can start.

**Expiry of buttons:** Telegram does not say when a button was tapped. After more than an hour
without contact, a Mac ignores the taps that were waiting.

**Fewer steps later:** with Bot API 9.6, one bot can create others after the owner confirms.
That shortens the BotFather step, but each Mac still has its own bot and token.

## Option B: one bot, linked by Tailscale

```
             Telegram
      reads ↙  ↑ sends ↖ sends
      mini (main)       laptop, studio, …
         ↑    Tailscale    │
         └── "I'm laptop; anything for me?"
```

The other Macs always connect to the main Mac, never the reverse. A laptop behind any network
works, and nothing has to reach it.

### Finding the main Mac

One Mac is the main one because its `commands` setting is `telegram`. Macs do not vote: two
Macs that both believe they are the main one would take each other's messages.

1. A Mac reads `tailscale status --json` and keeps the online Macs that belong to the same user.
2. It asks each one on the herd port, 47600 by default: "are you the main Mac?"
3. It saves the Tailscale ID of the one that says yes, and uses only that Mac from then on.
4. If two say yes, it uses neither and reports both names.

Moving the main role: change the setting on both Macs, then run `herd find-main` on the others.

### Trust

There are no passwords or keys to manage. Tailscale encrypts the connection and knows who is calling.

- The main Mac listens only on its Tailscale address, never on Wi-Fi or `localhost`.
- For each connection it runs `tailscale whois` on the caller's address and port. The caller must
  belong to the same Tailscale user. Tagged servers and other people's devices are refused.
- The other Mac checks that the main Mac has the saved Tailscale ID.
- A new Mac is not trusted yet. The main chat shows "studio wants to join" with **Allow** and
  **Refuse**. Until then it receives nothing.
- Only the commands in `BotCommand.all` can be sent, and the receiving Mac validates them again.
  The link cannot run anything else.
- The token never travels over the link.

What remains: any program running on an allowed Mac, an agent included, can connect as that Mac
and take that Mac's commands. It cannot send commands to another Mac. While `herd` is stopped on
the main Mac, a program there could use its port and send bot commands to the others.

### The link

One connection stays open, and each line is a JSON message:

| From | Message | Meaning |
|---|---|---|
| Mac | `hello` | Protocol version, name, last command ID it finished |
| Main | `welcome` | Its topic, or `waiting` until it is allowed |
| Main | `command` | ID, time received, text |
| Mac | `done` | ID. The main Mac removes the command |
| Mac | `alive` | Every 30 seconds |

- `NWListener` and `NWConnection` provide it. `Network` is already used for Codex, and there
  is no new dependency. Lines are limited to 64 KiB.
- The Mac runs the command, saves its ID, sends `done`, then replies in Telegram itself. A
  repeated ID is skipped. This keeps today's rule that a failed reply never repeats a command.
- Different protocol versions are refused with a message that says which Mac to update.

### When something is down

| Problem | Result |
|---|---|
| The Mac is asleep or offline | The main Mac keeps the command for 1 hour and says: "laptop is offline. It runs this if it is back by 15:10." |
| Tailscale drops on one Mac | The same. It retries after 5 seconds, then less often, up to once a minute. Alerts still arrive |
| Tailscale's own servers are down | Macs that already know each other keep working |
| The Mac's Tailscale login expires | It becomes idle. The Mac itself reports the cause in its topic |
| The main Mac is down | No commands and no idle messages. Telegram keeps new commands, and those under 1 hour old run when it returns |
| No Tailscale installed | `herd install` explains it and leaves the Mac sending alerts only |

### Add a Mac

1. Sign in to Tailscale with the same account as the main Mac.
2. Install herdofmacs, store the shared token and chat ID in dotsecenv, and set `commands: main-mac`.
3. Run `herd install`. It finds the main Mac and asks to join.
4. Tap **Allow** in Telegram. The topic appears.

`/remove_machine` shows a button for each Mac, and removes the one you tap.

A tailnet with its own access rules needs one that allows TCP port 47600 between the owner's Macs.

## Effect on issue 5

Its CLI can keep using SSH from a laptop to an always-on Mac. Its Telegram part assumes that the
bot reaches other Macs over SSH. It would use this link instead, and the topic would replace `--machine`.

## Build order

1. **Test the unknowns** with throwaway code and a test bot. See below.
2. **Shared part:** split sending and listening, check the sender, expire commands, add topics.
3. **Option B:** the link, joining, then `/list_machines` and its messages.
4. **Option A:** only if people without Tailscale ask for it.

Each step is its own pull request, and a single-Mac installation behaves as before throughout.

## Tested and still unknown

Tested on 2026-12-30 on one Mac with Tailscale 1.106.5:

- A port opened on the Tailscale address is not reachable through `localhost`.
- `tailscale whois` identifies the caller of a live connection. This was the Mac calling itself.
- `tailscale status` and `tailscale whois` agree on the ID and user of a second Mac.

Still to test:

- B: a connection between two Macs, made from the launchd job, and any firewall prompt.
- B: where Telegram puts a message sent without a topic in a private chat that has topics. This is not documented.
- A: several bots in one group, and private messages between bots.
- Both: that `pmset -g systemstate` leaves out `Graphics` when a closed laptop wakes briefly.

Automated tests use a fake Tailscale runner, connections on `localhost`, and intercepted HTTP.
