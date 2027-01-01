# 003: One Telegram chat for several Macs

- **Status:** Approved. Option B is implemented. Option A stays as a later option.
- **Date:** 2026-12-30
- **Related:** [design 001](001-swift-cli.md), [issue 12](https://github.com/herdofmacs/herdofmacs/issues/12), [issue 5](https://github.com/herdofmacs/herdofmacs/issues/5)

## Goal

Control every Mac from one Telegram chat, and know which ones are connected.

- The gateway is an always-on Mac. Every Mac has its own topic. The main chat is for all of them.
- Adding a Mac takes a few minutes, including the tenth one.
- Macs that travel, sleep or lose their network are normal, not errors.

Not goals: choosing a new gateway automatically, controlling Macs that belong to other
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
| Gateway is down | Other Macs still take commands | No Mac takes commands. Alerts still arrive |
| Tailscale is down on a Mac | No effect | That Mac tries to restart it and takes no commands meanwhile. Its alerts still arrive |
| A Mac is lost | Revoke its bot | Remove it from Tailscale, and replace the shared token on every Mac |
| New code | Less | More: a listener, a client and a queue |

**Decision: B.** Its daily cost does not grow with the number of Macs. A stays possible
for people without Tailscale, because both use the shared part below.

## Shared part

### Sending and listening are separate

`telegram.enabled` keeps its meaning: whether this Mac uses Telegram at all. A new setting
says what the Mac does with the bot:

```yaml
telegram:
  enabled: true
  role: gateway   # gateway, client or notifier. Left out on a single Mac
```

| Value | This Mac |
|---|---|
| Not set | Reads its bot's queue for itself, as before |
| `gateway` | Reads the bot's queue and passes commands to the clients |
| `client` | Sends to Telegram, and gets its commands from the gateway |
| `notifier` | Sends alerts only. The bot job is not installed |

In code, `BotTransport` splits into a sender and a source of updates. `BotLoop`, the
dispatcher and the commands stay the same for every source.

### Topics choose the Mac

- A command in a topic goes to that topic's Mac. In the main chat, a command that only reads
  goes to every connected Mac. A command that changes something, and `/list_sessions`, asks which Mac.
- A button goes to the Mac that sent it, so button data needs no Mac name.
- Alerts, replies, "typing" and log files go to the sending Mac's topic.
- If a topic was deleted, its Mac's messages go to the main chat with the Mac's name in front,
  and the topic is created again.

### Who may send commands

The chat must be the configured one, and with several Macs it must be a private chat. Only the owner
can write there, so the sender needs no separate check. Messages that do not start with `/` stay ignored.

### Commands expire after 1 hour

A command older than 1 hour is not run, and the Mac says so once in its topic. This covers
every command: an old `/run_update` is dangerous, and an old `/status` is useless. The Mac checks
the age just before running, so a Mac that sleeps in between is covered too.

### `/list_clients`

`herd list clients` in a terminal, on the gateway.

```
🟢 mini     gateway
🟢 studio   connected
💤 laptop   idle, last seen 23:14
```

- **Idle** means 10 minutes without contact, the limit that the menu bar already uses.
- The gateway sends a silent message when a Mac joins, in the main chat, and when it becomes idle
  or returns, in that Mac's topic.
- A returning Mac must stay in contact for 2 minutes before the message is sent.
- A sleeping Mac wakes briefly by itself. It makes contact only when `pmset -g systemstate`
  lists `Graphics`, which should mean that it is fully awake. Brief wake-ups cause no messages.
- After the gateway starts, it waits 10 minutes before it marks any Mac idle.
- State is saved only after Telegram accepts the message, as `PowerEvents` does.
- Other Macs do not send "bot is back" and "bot is pausing". Boot and shutdown messages stay, and so
  does "bot is back" when its version changed.

A `machines` table in `herdofmacs.db` on the gateway holds the name, ID, topic, first and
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

**Contact:** every 5 minutes, each bot sends the gateway's bot a private message. Telegram has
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

The other Macs always connect to the gateway, never the reverse. A laptop behind any network
works, and nothing has to reach it.

### Finding the gateway

One Mac is the gateway because its `role` setting says so. Macs do not vote: two
Macs that both believe they are the gateway would take each other's messages.

1. A Mac reads `tailscale status --json` and keeps the online Macs that belong to the same user.
2. It asks each one on the herd port, 47600 by default: "are you the gateway?"
3. It uses the one that says yes, and asks again whenever the connection ends.
4. If two say yes, it uses neither and reports both names.

Moving the gateway: change the setting on both Macs. The others find the new one by themselves.

### Trust

A connection must pass two checks, and neither adds a password or key to manage:

| Check | Proves |
|---|---|
| Shared key, made from the bot token | The program has the token that all your Macs share |
| Tailscale identity | Which Mac is calling, and that it is yours |

The shared key is used through TLS with a pre-shared key, which macOS provides. Both sides prove
that they have the key, and every message is encrypted and protected from changes and replays.
`herd` contains no encryption code of its own.

- The key is derived with HKDF-SHA256 from the token, with the label `herdofmacs link v1`. The
  token itself is never sent, and the key is never saved.
- The cipher is `TLS_PSK_WITH_AES_128_GCM_SHA256`, on TLS 1.2.
- Replacing the token changes the key. A Mac with the old token is refused until it gets the new
  one, and reports that the tokens differ.
- The key is the same on every Mac, so it cannot tell them apart. That is why the Tailscale check stays.

- The gateway listens only on its Tailscale address, never on Wi-Fi or `localhost`.
- For each connection it runs `tailscale whois` on the caller's address and port. The caller must
  belong to the same Tailscale user. Tagged servers and other people's devices are refused.
- The other Mac connects only to online Macs of the same Tailscale user.
- A new Mac is not trusted yet. The main chat shows "studio wants to join" with **Allow** and
  **Refuse**. Until then it receives nothing.
- Only the commands in `BotCommand.all` can be sent, and the receiving Mac validates them again.
  The link cannot run anything else.

What remains: a program that can read the token on one of your Macs, such as an agent running as
you while the GPG key is unlocked, can connect as that Mac. A lost Mac keeps the token, so replace it.

### The link

One TCP connection stays open, never SSH. Inside the encryption, each line is a JSON message:

| From | Message | Meaning |
|---|---|---|
| Mac | `hello` | Protocol version, name, `herd` version, last command ID it finished |
| Gateway | `welcome` | Its topic, or `waiting` until it is allowed |
| Gateway | `command` | ID, time received, text |
| Mac | `done` | ID. The gateway removes the command |
| Mac | `alive` | Every 30 seconds |

- `NWListener` and `NWConnection` provide it. `Network` is already used for Codex, and there
  is no new dependency. Lines are limited to 64 KiB.
- The Mac runs the command, saves its ID, sends `done`, then replies in Telegram itself. A
  repeated ID is skipped. This keeps today's rule that a failed reply never repeats a command.
- Different protocol versions are refused with a message that says which Mac to update.

### When something is down

| Problem | Result |
|---|---|
| The Mac is asleep or offline | The gateway keeps the command for 1 hour and says: "laptop is offline. It runs this if it is back by 15:10." |
| Tailscale drops on one Mac | The same, and [it tries to repair Tailscale](#when-tailscale-is-down). Alerts still arrive |
| The connection drops, but Tailscale works | It reconnects after 5 seconds, then less often, up to once a minute |
| Tailscale's own servers are down | Macs that already know each other keep working |
| The gateway is down | No commands and no idle messages. Telegram keeps new commands, and those under 1 hour old run when it returns |
| No Tailscale installed | The Mac says so in Telegram after 5 minutes and then every hour. It still sends alerts |

### When Tailscale is down

Every Mac, the gateway included, checks `tailscale status --json` each minute while fully awake.
It repairs Tailscale only with `tailscale.auto_restart: true`, which the button in the menu bar
window sets. The default is false, because Tailscale can be off on purpose. The setting is read at each check.

| What it finds | What it does |
|---|---|
| Tailscale is not running | Opens the app |
| Tailscale is turned off, which Quit also does | Runs `tailscale up`, and opens the app if it is closed |
| Tailscale needs a sign-in | Cannot fix it. Asks you to sign in on that Mac |
| No internet | Waits. Nothing can be sent either |

It tries at each check, however often Tailscale goes off. It never signs out,
changes Tailscale's settings or asks for an administrator password.

If Tailscale is still down after 5 minutes, the Mac posts in its own topic, straight to Telegram:

```
⚠️ laptop left the tailnet at 14:02
Tailscale needs you to sign in again. I can't fix that from here.
Commands can't reach this Mac. Alerts still work.
Next message in 1 hour.
```

It posts again every hour with the current cause and what it tried, then once when it is back:

```
✅ laptop rejoined the tailnet at 16:20, after 2 h 18 min
```

- **A sleeping laptop stays quiet.** Time asleep and brief wake-ups do not count, and nothing is
  repaired, sent or connected during them.
- After an outage without internet, the Mac sends one message with the times, not one per missed hour.
- If only the gateway is unreachable, the others say so once. Ten Macs do not repeat it hourly.
- The outage is saved in the data folder, so a restart of `herd` does not repeat messages.

### Add a Mac

1. Sign in to Tailscale with the same account as the gateway.
2. Install herdofmacs, store the shared token and chat ID in dotsecenv, and set `role: client`.
3. Run `herd install`. It finds the gateway and asks to join.
4. Tap **Allow** in Telegram. The topic appears.

`/remove_client` shows a button for each Mac, and removes the one you tap.

A tailnet with its own access rules needs one that allows TCP ports 47600 and 47601 between the owner's Macs. The second
is for a Mac whose GPG key is locked, see [design 005](005-locked-key-and-command-names.md#the-ping).

## Effect on issue 5

Its CLI can keep using SSH from a laptop to an always-on Mac. Its Telegram part assumes that the
bot reaches other Macs over SSH. It would use this link instead, and the topic would replace `--machine`.

## Build order

1. **Test the unknowns** with throwaway code and a test bot. See below.
2. **Shared part:** split sending and listening, check the sender, expire commands, add topics.
3. **Option B:** the link, joining, then `/list_clients` and its messages.
4. **Option A:** only if people without Tailscale ask for it.

Each step is its own pull request, and a single-Mac installation behaves as before throughout.

## Tested and still unknown

Tested on 2026-12-30 on one Mac with Tailscale 1.106.5:

- A port opened on the Tailscale address is not reachable through `localhost`.
- `tailscale whois` identifies the caller of a live connection. This was the Mac calling itself.
- TLS with a key derived from a token: the right key connected, while a wrong key and plain TCP
  were refused before the listener received anything. Both ends were on one Mac.
- `tailscale status` and `tailscale whois` agree on the ID and user of a second Mac.

- In a private chat with topics, a message sent without a topic goes to the main chat. A deleted topic
  gives the error "message thread not found". The bot can turn topics on itself.
- A launchd job reopened Tailscale after its app was ended. `tailscale up` with only `--timeout`
  failed, because this Mac has other settings, so `herd` uses no options.
- A listener on the Tailscale address accepted a call from another device. A Mac that calls its own
  Tailscale address gets "Address already in use" from Network.framework, so test with two devices.

Still to test, in [issue 13](https://github.com/herdofmacs/herdofmacs/issues/13):

- B: a connection between two Macs, made from the launchd job, and any firewall prompt.
- A: several bots in one group, and private messages between bots.
- Both: that `pmset -g systemstate` leaves out `Graphics` when a closed laptop wakes briefly.

Automated tests use a fake Tailscale runner, connections on `localhost`, and intercepted HTTP.
