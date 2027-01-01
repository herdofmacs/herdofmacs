# herdofmacs

`herd` monitors always-on Apple Silicon Macs. Run it from a terminal or use
Telegram to check a Mac's health, update software and start Claude or Codex sessions.

## One Mac or several

`herd` works in two ways. Start with one Mac: you can add others later and keep the same bot.

| | One Mac | Several Macs, one bot |
|---|---|---|
| Telegram bot | This Mac has its own | All Macs share one |
| [Tailscale](https://tailscale.com) | Not needed | Needed on the gateway and on each client |
| `telegram.role` in `config.yaml` | Leave it out | `gateway`, `client` or `notifier` |
| Where you send commands | The chat with the bot | A Mac's topic, or the main chat for all of them |

**One Mac:**

1. Install the app with the [Quickstart](#quickstart).
2. Create a Telegram bot, and store its token and your chat ID on the Mac. See [Setup](#setup).
3. Run `herd install`. It starts the bot, the background jobs and the menu bar app.

Several Macs can also work like this without Tailscale, if each one has its own bot.

**Several Macs:** one Mac that is always on is the gateway. It reads the bot's messages and passes
commands to the clients over your Tailscale network (tailnet). Each Mac sends its replies and alerts
to Telegram itself.

```
Telegram ──► gateway ──(Tailscale)──► clients
    ▲           │                        │
    └───────────┴── replies and alerts ──┴── notifiers (alerts only)
```

1. Set up the first Mac as above, and make it the gateway.
2. Sign in to Tailscale with the same account on the gateway and on each client.
3. On each other Mac, install the app, store the same token and chat ID, and set its role.
4. Tap **Allow** in Telegram when a client asks to join.

[Several Macs in one chat](#several-macs-in-one-chat) has the settings and explains the roles.

You can also run `herd` [without Telegram](#quickstart), for the terminal and the menu bar only.

## Quickstart

You need an Apple Silicon Mac with macOS 13 or later, and [Homebrew](https://brew.sh).

1. Install the app and the `herd` command. Homebrew also installs
   [dotsecenv](https://dotsecenv.com), which keeps the Telegram secrets encrypted. It
   needs dotsecenv's tap for that, and your trust for each third-party cask:

   ```bash
   brew tap dotsecenv/tap
   brew trust --cask herdofmacs/tap/herdofmacs dotsecenv/tap/dotsecenv
   brew install --cask herdofmacs/tap/herdofmacs
   ```

2. Look at the Mac. This needs no setup:

   ```bash
   herd read status
   ```

3. Create the settings file:

   ```bash
   herd repair config
   ```

   In `~/.config/herdofmacs/config.yaml`, set `telegram.enabled: false` to start without
   Telegram, or follow [Telegram setup](#setup) to use the bot.

4. Start the background jobs and the menu bar app:

   ```bash
   herd install
   ```

Homebrew links the program as `herd` and `herdofmacs`; use the second name if another
tool owns `herd`. Agent sessions also need `brew install tmux` and the `claude` or `codex`
command-line program.

To remove the app, stop its jobs first. Your settings, secrets and history stay:

```bash
herd uninstall
brew uninstall --cask herdofmacs
```

## Start an agent from your phone

Send `/new_session` to your Telegram bot, then tap an agent and a
folder. `herd` runs the `claude` or `codex` command-line program on the Mac with
Remote Control on. You then work with that session from the Claude or Codex mobile
app. The desktop apps are not used.

- Telegram only starts, lists and ends sessions. It never sees or sends what
  you type to the agent.
- The terminal shows the same sessions: `herd list sessions`, or
  `herd connect session` to join one at the Mac. Both use your default
  tmux server.
- Sessions run as you, on your Mac, with your files and logins. Use a private
  chat with the bot, and turn on two-step verification in Telegram.

See [Claude and Codex sessions](#claude-and-codex-sessions) for folders, names
and worktrees.

## What it runs

- **Health checks** run every minute. SQLite stores each reading. Telegram
  reports a change in severity immediately and repeats an unhealthy status
  every 5 minutes. Healthy Macs send a heartbeat every 6 hours.
- **Daily compaction** keeps at least 7 days of readings at full resolution
  and stores daily statistics for older dates.
- **Temp watcher** (every 60s): alerts on sustained die-temperature spikes
  and on recovery. Reads IOKit directly, because
  `powermetrics` has no raw temperatures on Apple Silicon.
- **Updater** runs [topgrade](https://github.com/topgrade-rs/topgrade)
  weekly or on `/run_update` for the tools you list. It restarts jobs whose
  tools changed version and reports the result with a full log on failure.
- **Telegram bot**: health queries, updates and agent sessions. See
  [Telegram](#telegram).
- **Features**: opt-in machine settings, e.g. `prevent_sleep` and `restart_after_power_loss`
  (`pmset -a sleep 0`).

## Build from source

```bash
git clone https://github.com/herdofmacs/herdofmacs.git ~/git/herdofmacs/herdofmacs
cd ~/git/herdofmacs/herdofmacs
make deps    # Homebrew dependencies from Brewfile
make build
```

Complete [Telegram setup](#setup), then run `make install` (or `./install.sh`).
The installer checks dotsecenv access before making changes.

To install without Telegram, run `bin/herd repair config` to create
`~/.config/herdofmacs/config.yaml`, set `telegram.enabled: false` there, then run
`make install`. The bot is not installed, no secrets are needed, and alerts and
update results go to `/tmp/herdofmacs.jsonl`. The ntfy push still works.

For the CLI alone, run `make install-bin`. It builds and copies the executable to
`~/.local/bin/herd` without installing jobs or checking Telegram credentials.
Run `herd` with `~/.local/bin` on your `PATH`. Set `HERDOFMACS_DIR` to the checkout
when using this copy outside the repository.

Requires macOS 13+, Apple Silicon for die temperatures, Homebrew, and a
Swift 5.9+ toolchain (Xcode 15+ or compatible command line tools). The
bootstrap builds `bin/herd` with Swift Package Manager, then invokes
its native installer. `make deps` installs topgrade, GnuPG, dotsecenv,
tmux and shellcheck from the [Brewfile](Brewfile), then Xcode for
`make test` with xcodes (Apple ID and sudo on the first run); the installer also
installs `topgrade` if it is missing, and asks for sudo to allow
passwordless `powermetrics` (and the exact `pmset -a sleep 0` /
`pmset -a autorestart 1` commands when `prevent_sleep` /
`restart_after_power_loss` are on). `tmux`, Claude, and Codex are optional dependencies
for their respective session commands. YAML, SQLite, JSON and HTTP are
handled in-process; `yq`, the SQLite CLI, `jq`, `curl`, Perl and `timeout`
are no longer runtime requirements.

Re-run `make install` after pulling or changing `features` or
`update.schedule`. `make install-dry-run` builds the CLI and shows the
installation plan without changing system settings, user configuration,
links or services. `bin/herd install --dry-run` needs no rebuild.

`make uninstall` stops and removes the jobs, the links in `~/.local/bin` and the built
program they lead to. It keeps settings, secrets, history, `~/.config/topgrade.toml` and
the sudo rule, and leaves an installed HerdOfMacs.app and its jobs alone. It refuses to
run during an update. Preview it with `make uninstall ARGS=--dry-run`.

The installer also migrates the earlier dotfiles-based setup: stops the
`com.healthcheck.*` / `com.tempwatch.*` agents and moves their database
and state. Move existing Telegram values into dotsecenv before installing;
legacy plaintext credential files are left untouched and are no longer read.

### The Mac app

`HerdOfMacs.app` contains the same `herd` program, the files it needs and a menu bar
item. The [Quickstart](#quickstart) installs it with Homebrew.

The launchd jobs run the program inside the app, and `herd install` removes its own
`~/.local/bin` links once Homebrew provides the command. When the weekly update replaces
the app, it reinstalls the jobs so they run the new version, then checks that version.
`update.self_update` applies only to a checkout.

#### App Management permission

HerdOfMacs runs Homebrew in the background to replace apps with their new versions.
macOS lets one developer's app replace another's only with the App Management permission,
and only you can grant it: turn on HerdOfMacs in System Settings > Privacy & Security >
App Management. When you run `brew upgrade` yourself, macOS checks your terminal's
permission instead.

`herd install` and `herd check permissions` test the permission by creating and deleting an
empty file in up to 5 installed apps, as Homebrew does. If it is off, they open the right
page in System Settings. `/read_status` shows the last result. HerdOfMacs does not need Full
Disk Access.

Each update tests the permission before it starts. If it is off, the update is skipped,
command-line tools included, and Telegram tells you how to turn it on. An SSH session has
its own permission, so `herd run update` over SSH can work while the app's is off.

#### After a bad update

When Homebrew has installed a new version, Telegram says "Updating HerdOfMacs from 1.0.0 to 1.1.0".
The bot then restarts and says which version it runs.

Each update, weekly or from "Update and restart", keeps a copy of the installed version and
checks the new one. The version being replaced runs these checks, so they start with updates
from 0.5.0. Within two minutes, all of this must work for 12 seconds without a break:

- `herd version` prints the new version, and its jobs are loaded.
- The bot keeps running and has read its messages from Telegram. Skipped when this Mac runs no
  bot. On a Mac that is a [client](#several-macs-in-one-chat), this does not test that connection.
  If another Mac or program reads the same bot, the new version stays and the bot tells you.
- The menu bar app is running, if it was before the update.

If a check fails, the updater puts the previous version back, checks it the same way and says
which version failed and why, in Telegram and in the menu bar window. When the previous version
cannot use Telegram either, because of the network or a locked vault, the new version stays and the
message gives the command that finishes the update, such as `herd unlock credentials && herd install`.

Homebrew still lists the version that failed as installed. That keeps later updates from
installing it again, and the next release installs normally. To try the same version again, run
`brew reinstall --cask herdofmacs`, then `herd install`.

After a manual `brew upgrade`, the bot keeps running the old version. The menu bar app notices
this within about two minutes. It moves the bot and the jobs to the new version with the same checks,
goes back if they fail, and then reopens itself. This starts with the first update after the release
that added it. If the app is not running, run `herd install` yourself.

An update cannot replace the weekly update job, because that job may be the one that runs it. The
menu bar app renews the job afterwards, within about a minute after every update has finished.

In a terminal, `herd version` also says which version the bot runs. The window always shows it.

Nothing checks the new version if the Mac restarts or the updater stops during the check. To go
back by hand:

```bash
rm -rf /Applications/HerdOfMacs.app
ditto ~/.local/share/herdofmacs/previous-app /Applications/HerdOfMacs.app
/Applications/HerdOfMacs.app/Contents/Helpers/herd install
```

#### Menu bar

The app shows an apple in the menu bar and no Dock icon. `herd install` opens it, and
it then opens at login. Click the apple for CPU, memory, temperature, and network
traffic received (↓) and sent (↑) over the last hour, free disk space, the last update
and the Telegram bot. Quit stops only this display: the background jobs keep running.

A table shows the hottest sensor of the CPU cores, GPU, memory, inside of the case and chip: now, and
its mean over 5 and 15 minutes. Green is below 50 °C, yellow from 50, amber from 80 and red from 90. The
colors only say how hot a part is. Some Macs run at 100 °C under load, and the top of the window says
when something needs your attention. Click an error to copy it.

The last line shows the version of this window (UI) and of the bot (Jobs), or the installed version on a
Mac without a bot. It turns amber when they differ, for example during an update.

| Apple | Meaning |
|---|---|
| Smiling | All good |
| Smiling, blue dot | A newer HerdOfMacs is published; "Update and restart" installs it |
| Shocked, orange or red dot | The last health check was degraded (orange) or critical (red). The window lists the reasons |
| Asleep | No health check for 10 minutes |

It takes a reading every 3 seconds, or every 30 seconds on battery and in Low Power
Mode, and stores the mean and peak of each minute for 7 days. It asks GitHub for the
latest release every hour and each time you open the window. "Update and restart" runs `herd run update --app`, which waits for a
running update, then installs the new version with Homebrew. It first reads the Telegram secrets, because the new
version cannot be set up without them. If it cannot read them, it changes nothing and says why. The
button is off while the window shows that problem. If the update fails, the window gives the reason,
the command to run next and the path of the log.

`make app VERSION=x.y.z` builds an unsigned `dist/HerdOfMacs.app`.

### Existing macvitals installations

The project was called macvitals. To move an installation to the new names:

1. Store the Telegram values under the new default references. Skip this if
   `config.yaml` sets `telegram.token_secret` and `telegram.chat_id_secret`.
   Add the `dotsecenv` options and recipients your vault already uses.

   ```bash
   dotsecenv secret store herdofmacs::TELEGRAM_TOKEN
   dotsecenv secret store herdofmacs::TELEGRAM_CHAT_ID
   ```

2. Run `make install` in a terminal. It checks the new secrets before changing
   anything, then stops the `com.mihaibojin.macvitals.*` jobs and moves:

   | Old | New |
   |---|---|
   | `~/.config/macvitals/` | `~/.config/herdofmacs/` |
   | `~/.local/share/macvitals/macvitals.db` | `~/.local/share/herdofmacs/herdofmacs.db` |
   | `com.mihaibojin.macvitals.<job>` | `com.herdofmacs.<job>` |
   | `macvitals-<job>` commands | `herd-<job>` |
   | `/etc/sudoers.d/macvitals` | `/etc/sudoers.d/herdofmacs` |
   | `/tmp/macvitals-<job>.log` and `.err` | `/tmp/herdofmacs.jsonl` |

3. Rename any `MACVITALS_*` variables you set to `HERDOFMACS_*`. The old names
   are ignored. Replace `macvitals` with `herd` in your own scripts.

Links at the two old folder paths keep existing references working. Remove them
once `config.yaml` and your dotsecenv configuration use the new paths. Until you
run the installer, `herd` keeps using the old folders and secret names, and a
weekly self-update reports that installation failed.

Restart access on other Macs keeps working. Running `herd add machine --rebootable`
again replaces the old key line and sudoers file on the target.

## Linux

`herd` also runs on 64-bit Intel or AMD Linux, from Debian 12 on. There it starts Claude sessions and
manages your Macs over SSH. It does not monitor the Linux machine.

```bash
sudo apt install curl tmux openssh-client
mkdir -p ~/.local
curl -fL https://github.com/herdofmacs/herdofmacs/releases/latest/download/herd-linux-x86_64.tar.gz |
  tar -xz -C ~/.local --strip-components 1
herd repair config
```

If the shell does not find `herd`, add `~/.local/bin` to `PATH`. To update, run the `curl` command
again. `herd uninstall` removes the program and keeps your settings.

| On Linux | Commands |
|---|---|
| Works | `new session`, `list sessions`, `connect session` and `kill session`, here or with `--machine` on a Mac; `list machines`; `add machine`; `reboot machine`; `check config`; `repair config` |
| Needs a Mac | Codex sessions, health checks and temperatures, alerts, updates, the Telegram bot, `install`, Screen Sharing |

Help and shell completions on Linux leave out the commands that need a Mac.

Claude must be on `PATH`. fish finds the [completions](#shell-completions) by itself, and so does bash with
the `bash-completion` package. For zsh, add `fpath+=(~/.local/share/zsh/site-functions)` before `compinit`.

`make linux VERSION=x.y.z` builds the archive on Linux. The program needs the glibc of the machine that
built it, or a newer one, so releases are built on Debian 12.

## CLI and development

```bash
make build                         # release binary: bin/herd
make test                          # unit/integration tests, no real services (XCTest: needs Xcode)
make ci                            # lint, tests, release build and offline smoke checks
make temps                         # all temperatures as JSON on Apple Silicon
make healthcheck ARGS=--no-notify  # collect and save without Telegram alerts or ntfy pushes
make tempwatch ARGS=--no-notify
make update ARGS="--dry-run --no-notify"
make bot                           # live Telegram polling
make commands                      # credential-free Telegram command menu
make credentials-check             # validate dotsecenv access; never print values
make run ARGS="read history 10"    # any herd command
make install
make install-bin                   # executable only: ~/.local/bin/herd
make uninstall ARGS=--dry-run      # show what make uninstall removes
make reboot                        # planned restart of this Mac that skips the FileVault unlock once (asks for your password)
```

Every command starts with a verb. `herd` alone lists the verbs, a verb alone such as `herd list`
explains its commands, and `herd list sessions --help` explains one. A command that misses
something prints its help and runs nothing.

| Command | What it does |
|---|---|
| `herd read status`, `vitals`, `history [N]`, `cpu`, `load`, `memory`, `swap`, `thermals`, `update-log` | Prints the [report](#commands) that Telegram sends |
| `herd read temps` | Prints every temperature sensor as JSON |
| `herd get logs [--level ERR\|WARN\|INFO\|DEBUG] [--since duration] [--pretty] [N]` | Prints the last N lines of the [log](#logs), newest first (default 50), or all of the last hours or days, such as `--since 6h` |
| `herd check config`, `credentials`, `permissions` | Tests the settings, the vault access or the [App Management permission](#app-management-permission) |
| `herd repair config` | Creates or repairs `config.yaml` |
| `herd unlock credentials` | Unlocks the GPG key that reads the [Telegram secrets](#gpg-availability-and-rotation) |
| `herd run update [--dry-run] [--no-notify]` | Runs the update in this terminal |
| `herd run healthcheck`, `tempwatch`, `compact`, `bot` | Runs one background job once, or the bot |
| `herd run command <name> [arguments]` | Runs a command as Telegram does, such as `herd run command run_update` |
| `herd new session --agent claude\|codex [--name name] [directory]` | Starts an [agent session](#claude-and-codex-sessions) |
| `herd list sessions`, `clients`, `directories`, `outdated` | Lists what Telegram lists |
| `herd list machines` | Lists the [machines](#machines) this one can log in to or reboot |
| `herd connect session [name]` | Opens a running session in this terminal |
| `herd connect [machine] [user@]host` | Opens Screen Sharing to another Mac |
| `herd kill session [name]` | Ends an agent session |
| `herd add [machine] user@host --rebootable` | Sets up [restart access](#remote-authenticated-restart) to another Mac |
| `herd reboot [machine] host` | Restarts that Mac past FileVault |
| `herd remove client [host]` | On the [gateway](#several-macs-in-one-chat): removes a Mac from the chat |
| `herd install`, `uninstall` | Installs or removes the links and background jobs |
| `herd print completions bash\|zsh\|fish` | Prints the [completions](#shell-completions) for your shell |
| `herd version`, `help` | Prints the version, or the help |

`session`, `sessions` and `s` are the same word. So are `machine`, `machines` and `m`;
`client`, `clients` and `c`;
`directories`, `directory`, `dir` and `d`; and `outdated` and `o`. A hyphen or an underscore
can replace the space after the verb: `herd list-sessions`.

Telegram has the same commands and options, with `_` for the space: `/list_sessions` is
`herd list sessions`. Two do different work. `herd run update` runs the update in the foreground,
and `/run_update` starts the update job. `herd new session`
[accepts any directory](#claude-and-codex-sessions), and `/new_session` only trusted ones.

These commands work only in a terminal:

| Command | Why it is not in Telegram |
|---|---|
| `read temps` | Its JSON is for scripts. `/read_thermals` shows the same sensors |
| `get logs` | It is for a terminal. Alerts and `/read_status` tell what is wrong |
| `check config`, `credentials`, `permissions`, `repair config`, `install`, `uninstall` | They set `herd` up, and the bot answers only after that |
| `unlock credentials` | GPG asks for the passphrase on the Mac |
| `run healthcheck`, `tempwatch`, `compact`, `bot` | macOS runs these jobs in the background |
| `run command` | It is the way to run Telegram's commands in a terminal |
| `connect machine`, `connect session` | They open a window or a terminal on the machine you use |
| `list machines` | It is for the two below |
| `add machine`, `reboot machine` | A Mac that stops at FileVault runs no bot, so a restart needs a computer nearby |
| `print completions` | They are for a shell. Telegram has its own menu |
| `version` | `/read_vitals` shows it |
| `--all`, `--machine`, `--dry-run`, `--no-notify`, `--app` | In Telegram, the topic or a button chooses the Mac. The others are for tests and the menu bar app |

Installed `herd-healthcheck`, `herd-compact`, `herd-tempwatch`, `herd-update`,
`herd-bot`, and `apple-temps` are aliases of the same executable.
The old `scripts/*.sh` paths forward to it for existing installations.
`herd connect session --machine macmini.local` opens a tmux session on another Mac in
this terminal and reconnects after sleep or network loss. See
[Sessions on another Mac](#sessions-on-another-mac).

`herd connect macmini.local` opens Screen Sharing to another Mac. It fills in the
account saved by `herd add machine --rebootable`; pass `user@host` to choose another.
macOS asks for the password. Screen Sharing must be on at the target.

#### Shell completions

Tab completes verbs, nouns, options and fixed values in bash, zsh and fish. It does not know the
names of your sessions or Macs. Homebrew installs the completions with the app, and they work when your
shell [loads Homebrew's completions](https://docs.brew.sh/Shell-Completion). For a build from source,
add the line for your shell:

| Shell | File | Line |
|---|---|---|
| bash | `~/.bashrc` | `eval "$(herd print completions bash)"` |
| zsh | `~/.zshrc`, after `compinit` | `eval "$(herd print completions zsh)"` |
| fish | `~/.config/fish/config.fish` | `herd print completions fish \| source` |

`HERDOFMACS_CONFIG_DIR` and `HERDOFMACS_DATA_DIR` override local state paths;
`HERDOFMACS_DIR` locates the checkout containing templates and topgrade
configuration. `--no-notify` and `SKIP_TELEGRAM=1` allow offline job
validation without credentials. The live bot refuses `SKIP_TELEGRAM=1`;
use `herd run bot --print-commands` for its offline path.

`herd` asks nothing when `CI` or `NONINTERACTIVE` is set, when `DEBIAN_FRONTEND` is `noninteractive`, or when
there is no terminal. This covers pickers, passwords, GPG's passphrase and `sudo`. A command that needs an answer
then fails, and its error on stderr says what stopped the question and what to pass instead. `0`, `false` and an
empty `CI` or `NONINTERACTIVE` count as not set.

On [Linux](#linux), builds, tests, installer dry runs and queries against an
existing database work too. Linux builds require SQLite development headers
(`libsqlite3-dev` on Debian/Ubuntu). CI runs `make ci` on Linux and macOS,
and separately compiles the Apple Silicon sensor implementation. It does
not install launchd jobs, invoke sudo for monitoring, send messages, or
run real package updates. Sensor behavior needs a real Apple Silicon Mac.

See [design 001](docs/design/001-swift-cli.md) for the complete implemented
architecture, commands, monitoring rules, persistence and operations. The
[migration assessment](docs/swift-migration.md) summarizes tradeoffs and rollout.

## Machines

A machine is a computer that this one logs in to over SSH. Macs in the Telegram chat are
[clients](#several-macs-in-one-chat). `herd list machines` shows each one:

```text
admin@macmini.local
  login     yes
  reboot    yes, past FileVault · last accepted 2026-12-30 21:14:05
  password  ~/.config/herdofmacs/vault · authrestart::MACMINI.LOCAL

Used with --machine, not added: build-box
```

- **login** is `yes` once the machine answered a `--machine` command without asking for a password.
- **reboot** says whether this machine has a [key that restarts it](#remote-authenticated-restart).
- **password** is the vault on this machine and the name of the secret, or `asked at each reboot`.

The command opens no connection and decrypts nothing. It asks the vault only for its names, to say when a
password is missing.

## Remote authenticated restart

`bin/herd reboot machine NAME` requests one planned restart of a running Mac
from another macOS or Linux machine. The trigger gets the Mac account password
from a hidden terminal prompt or a configured dotsecenv reference. It serializes
an XML plist in memory and sends it to
`sudo -n /usr/bin/fdesetup authrestart -inputplist` through SSH stdin. The password
never enters command arguments or environment variables. During a restart,
`herd` discards SSH output and writes no plaintext account-password files.

The Telegram bot cannot restart a Mac. A Mac that stops at the FileVault screen
runs no bot, and unlocking it needs a computer.

### Set up access from the trigger

Install herdofmacs on the trigger machine. The target needs only the tools that
ship with macOS, with Remote Login enabled and normal SSH access to an account
with sudo permission. Setup checks that FileVault is active and authenticated
restart is supported. Run setup from a terminal so SSH trust and sudo prompts
are visible.

For manual restarts, setup needs no password reference:

```bash
bin/herd add machine admin@macmini.local --rebootable
```

For unattended restarts, use the trigger's dotsecenv identity, following
[secret setup](#setup) if needed. Append `~/.config/herdofmacs/vault` to the
existing `vault` list in `~/.config/dotsecenv/config`, preserving the other entries.
Dotsecenv 0.13 requires that registration when reading an explicit vault path.
Initialize the restart vault once, then
enter the account password at the setup prompt.

```bash
dotsecenv --vault ~/.config/herdofmacs/vault init vault
bin/herd add machine admin@macmini.local --rebootable
```

`--password-secret` without a value chooses `authrestart::<HOST>`: the full DNS
hostname in uppercase, with hyphens changed to underscores and a final dot
removed. Other dots stay in place. For example, `my-mac-mini.example.ts.net`
uses `authrestart::MY_MAC_MINI.EXAMPLE.TS.NET`. Setup prints the reference.
Pass `--password-secret reference` to choose another name. IP addresses and names
that cannot form a valid dotsecenv key require an explicit reference.

Setup prompts for an account password with echo disabled, or reads a password
piped through stdin. Press Enter at the setup prompt to skip password storage.
Setup first connects once with your SSH login key, asking you to confirm the
host key if it is new, then stores the password in the restart vault.
Before storing, setup checks vault access through dotsecenv's read command.
An unavailable vault stops setup with the vault and config paths to check.
It saves the host's reference after SSH setup succeeds. An explicit
`--password-secret reference` selects the key; without
an explicit reference, setup uses `authrestart::<HOST>`. An empty stdin leaves
the vault unchanged. Setup removes one final newline from piped input and
accepts at most 1,023 UTF-8 bytes without CR or LF, matching sudo's input limits.
It preserves other whitespace. A failed vault write stops setup before the
connection that installs the key and the sudoers rule. A failed SSH setup saves
no host record; the key pair and the encrypted secret stay on the trigger.

With a supplied password, setup uses SSH key authentication. An unknown host
key gets the usual SSH fingerprint prompt; check the fingerprint against the
target before accepting it. A changed host key still fails. Setup then sends the account password over SSH to authenticate sudo,
then closes that input before running privileged commands. Sudo credential
caching must be enabled. Skipping password storage keeps interactive SSH and
sudo authentication. Passwords entered at those programs' prompts are not saved.

Use the target account's Mac login password. That account must be enabled to
unlock FileVault, as described in [Apple's FileVault guide](https://support.apple.com/guide/mac-help/protect-data-on-your-mac-with-filevault-mh11785/mac).

Setup creates or reuses a dedicated Ed25519 pair under
`~/.config/herdofmacs/authrestart-keys/macmini.local/`. The pair has no passphrase;
its private file has mode `0600`. A separate pair lets your normal login key
keep shell access while the restart key has only one permitted command. Repeating
setup without a new password or reference preserves a saved reference for the
same account.

Setup sends a fixed shell script and the validated public key over SSH. The
script runs through `/bin/sh` on the target and installs the restart-only key
and sudoers rule using stock macOS tools. The private key stays on the trigger.
Setup uses SSH's default identity filenames for the existing login. Skipping
password storage also permits SSH password authentication. Setup excludes
unrelated agent keys so a previously loaded restart key cannot be selected for
deployment.
SSH config aliases are not used; pass `user@hostname` or `user@IP`, on port 22.
Verify any new host-key fingerprint against the target before accepting it.

The setup script appends this restriction to `~/.ssh/authorized_keys`:

```text
restrict,command="sudo -n /usr/bin/fdesetup authrestart -inputplist" ssh-ed25519 PUBLIC_KEY herdofmacs-authrestart
```

This key cannot open a shell, allocate a PTY or forward connections. Even a client
request for another command runs the forced restart command. Other authorized
keys keep their existing permissions. Repeated setup reuses the pair and does
not append duplicate entries. Setup refuses a public key that already appears
with different permissions; it does not rewrite a normal login key.

The setup script validates and installs an exact sudoers rule under
`/etc/sudoers.d/herdofmacs-authrestart-UID`, owned by `root:wheel` with mode `0440`:

```sudoers
admin ALL=(root) NOPASSWD: NOLOG_INPUT: NOLOG_OUTPUT: /usr/bin/fdesetup authrestart -inputplist
```

The account name and UID come from the target session. `NOLOG_INPUT` and
`NOLOG_OUTPUT` disable sudo I/O recording for the password-bearing command.
The setup script validates the complete sudoers configuration before authorizing
the new key. A file lock excludes concurrent setup on the target; temporary
files are removed when the script exits. No file edits or separate key-copy
commands are required.

Setup stores everything under the host name it was given. The trigger keeps
the key pair in `~/.config/herdofmacs/authrestart-keys/HOST/`, one record in
`~/.config/herdofmacs/authrestart-hosts.json` and, when a password was stored, one
secret in the restart vault. The target keeps the `herdofmacs-authrestart` line in
`~/.ssh/authorized_keys`, the sudoers file and an empty
`~/.ssh/herdofmacs-authrestart.lock`. Setup under a second name for the same Mac
creates a second key pair and record, appends a second `authorized_keys` line
and, with the default reference, stores a second secret. No `herd` command
removes these. To revoke access, delete them by hand;
`dotsecenv --vault ~/.config/herdofmacs/vault secret forget REFERENCE` marks the
secret as deleted.

### Restart and list hosts

```bash
bin/herd add machine admin@macmini.local --rebootable --password-secret --dry-run
bin/herd reboot macmini.local --dry-run
bin/herd reboot macmini.local
bin/herd reboot machine                  # asks which machine
```

To save a custom reference during setup or use one for a single restart:

```bash
bin/herd add machine admin@macmini.local --rebootable --password-secret machines::MINI_ACCOUNT
bin/herd reboot macmini.local --password-secret machines::MINI_ACCOUNT
```

The restart flag overrides the saved reference for that call. It does not
change the saved choice. Without a supplied or saved reference, restart prompts
for the FileVault account password
on the local terminal with echo disabled. The password stays in memory. An
unattended call fails before SSH; configure `--password-secret` for that use.
SSH key authentication does not supply the FileVault password. A failed vault
lookup returns an error without prompting.

Without `--machine`, the command lists every configured machine, with the time of its
last accepted request, and asks for a number or name. Press Enter to cancel. Outside
a terminal it fails and names the configured machines. Account names, vault references and acceptance times are stored in
`~/.config/herdofmacs/authrestart-hosts.json`; no passwords are stored there.
`HERDOFMACS_CONFIG_DIR` also relocates these records and the dedicated key pairs.

The restart vault defaults to `~/.config/herdofmacs/vault`, or
`$HERDOFMACS_CONFIG_DIR/vault` when that override is set. To use a vault elsewhere,
set `authrestart.dotsecenv_vault` in `config.yaml`. Other dotsecenv paths use the
optional `authrestart` block in [config.example.yaml](config.example.yaml).
Setup permits GPG pinentry when saving the password. Restart lookups use
`--no-pinentry`; unlock the trigger's GPG key separately when needed.
`--dry-run` reads no credentials, creates no files and opens no connection.
Terminal output uses colors unless `NO_COLOR` is set or `TERM=dumb`. Redirected
output stays plain. Commands and secret references appear without trailing punctuation.

Restarts use only the selected host's dedicated identity. Unknown or changed
host keys fail closed. SSH config files and shared connections are disabled.
Each request makes one SSH invocation, with a 10-second connection timeout and a
60-second SSH timeout. Concurrent setup/restart commands sharing a configuration
directory are rejected. A disconnect or timeout returns an error because the
restart may already have started. Check the target before retrying. Such requests
are not recorded as successful in the host list.

Validate the first restart with local access available. Check that the target
reaches the login window, reconnect using a normal SSH key, and inspect
`gitlab-runner` and each herdofmacs job. The LaunchAgents run in the user's GUI domain.
Check that the user has logged in after disk unlock. A compromised target can observe credentials
delivered to it. Review any session-recording policy beyond sudo's I/O logging.

### FileVault recovery alternatives

| Approach | Use | Requirements |
| --- | --- | --- |
| `herd reboot machine NAME` | One planned restart | Running target, dedicated key, exact sudoers rule, account password from a terminal or vault |
| Apple's FileVault-over-SSH | Manually unlock a Mac already at FileVault after a restart | Apple silicon, macOS 26+, Remote Login enabled before restart, working preboot network, account password |
| `fv-ssh-unlock` controller | Automatically recover configured Macs after restart or power events | Separate available controller, pinned host keys, credential store and persistent attempt state |

Apple's [Remote Login guide](https://support.apple.com/en-ie/guide/mac-help/mchlp1398/mac)
and [SSH/FileVault manual](https://github.com/apple-oss-distributions/OpenSSH/blob/main/apple_ssh_and_filevault.7)
describe the preboot path. Authentication unlocks the data volume, then SSH
disconnects while macOS starts services. The target's regular `authorized_keys`
and SSH configuration are on the locked data volume and unavailable during that
phase. A controller needs network access that works before the target's
user-installed VPN services start.

The [fv-ssh-unlock SSH implementation](https://github.com/shoon/fv-ssh-unlock/blob/23d70b5bf24bf90e1c21df4799d561bb713f766f/pkg/fvcore/ssh_analyzer.go)
uses Go's SSH library to verify host keys and answer one hidden `Password:`
challenge. Its [daemon](https://github.com/shoon/fv-ssh-unlock/blob/23d70b5bf24bf90e1c21df4799d561bb713f766f/cmd/fv-ssh-unlock/daemon.go)
combines password-free probes with per-device automatic-unlock policy. It
requires the complete FileVault banner and saves an attempt marker before
retrieving credentials. After submission it checks for normal SSH using a
public key; failure latches prevent repeated password attempts. The TUI and
local Unix-socket API are separate from the unlock transport.

A Swift power-loss controller would be a program on another available computer
that detects a Mac waiting at FileVault after power returns, submits its password
over SSH and checks that macOS has booted. It would still need those identity
checks and persistent attempt limits. A scheduled loop that blindly submits passwords
would lose those protections. The one-shot restart client needs no daemon,
dashboard or new dependency. For manual preboot recovery, Apple's SSH support
already supplies the transport. See `man fdesetup` for authenticated-restart
behavior and its temporary retention of a disk unlock key.

## Configure

| File | Purpose |
|---|---|
| `~/.config/herdofmacs/config.yaml` | Settings; starts as a copy of [`config.example.yaml`](config.example.yaml) |
| `~/.config/dotsecenv/config` | dotsecenv identity and encrypted vault locations |
| dotsecenv vault | Encrypted `herdofmacs::TELEGRAM_TOKEN` and `herdofmacs::TELEGRAM_CHAT_ID` |

Both commands for the settings first print the path of the file they use.
`herd check config` validates the YAML and exits nonzero when an explicit
`update.tools` list excludes marketplace updates. `herd repair config`
adds the missing marketplace steps and saves the original file beside the
configuration as `config.yaml.bak-<id>`. It preserves existing settings,
including unknown keys, and regenerates YAML formatting without comments.
An absent configuration is created from the example. Neither command needs
sudo or vault access.

Secret lookups invoke dotsecenv directly with `--no-pinentry`, capture decrypted
stdout in a bounded memory buffer, and discard child diagnostics. The CLI does not
read a `.secenv` shell plugin, plaintext secrets file, or exported Telegram values.
Credentials are not written to logs, temporary files, plists, or child environments.
Help, tests, installer plans, database queries, and `--no-notify` need no vault.

`telegram.token_secret` and `telegram.chat_id_secret` select different vault keys.
`telegram.dotsecenv_config`, optional `telegram.dotsecenv_vault`, and
`telegram.gpg_home` select the config, vault and keyring. Paths must be absolute
or start with `~/`; see [config.example.yaml](config.example.yaml). Defaults are
`~/.config/dotsecenv/config` and `~/.gnupg`, explicitly passed on every lookup so
launchd and terminal commands agree. If your shell uses `DOTSECENV_CONFIG`, XDG
paths or `GNUPGHOME` overrides, set the same paths in `config.yaml`. With no
explicit vault, dotsecenv's configured first-matching-vault order applies; use
absolute vault paths inside that config for unattended jobs.

### ntfy push for a phone widget

Set `ntfy.topic` in `config.yaml` to send CPU readings to
[ntfy.sh](https://ntfy.sh) about every 10 minutes. Without an `ntfy` section
the feature is off. The next health check picks up the change.

```yaml
ntfy:
  topic: <name>   # 1 to 64 characters from A-Z a-z 0-9 _ -
```

Anyone who knows the topic can read it and send to it. Pick a long random
name, treat it like a password and do not commit it.

Each message body is one line of JSON: the reading time in epoch seconds, the
hottest `tdie` chip sensor in °C and the busy CPU percentage. A value that is not
available is `null`.

```json
{"t":1766345929,"temp":28.2,"cpu":8.4}
```

A failed push goes to `/tmp/herdofmacs.jsonl`, and the next check
tries again. `--no-notify` and `SKIP_TELEGRAM=1` also stop the push.

### Updates

`update.tools` lists the topgrade steps to run (`topgrade --only`); names
are under `--only` in `topgrade --help`. [`topgrade.toml`](topgrade.toml)
always disables `system` (OS updates are left to macOS), `pip3` and
`tailscale` (its update needs sudo; Tailscale updates itself).

The example enables `claude_code_plugins` to refresh Claude Code
marketplaces and update installed plugins. It also enables `custom_commands`
to run `codex plugin marketplace upgrade`, which requires Codex on `PATH`.
The same step updates [worktrees](https://github.com/MihaiBojin/worktrees) and
its zsh plugin if the plugin is cloned at `~/.local/share/worktrees/main`.
It also clears the macOS download mark (`com.apple.quarantine`) from the `codex` and
`dotsecenv` casks. Without that, macOS asks before each new version's programs first run, and
an unattended Codex session waits for an answer. Other casks keep the mark.
Update runs warn in their logs and notifications when a nonempty `update.tools`
list excludes either step. Run `herd repair config` to enable the missing
steps. `herd install` performs the same repair. An absent or empty tools
list permits all detected steps and needs no repair. Dry runs leave the
configuration unchanged. Marketplace steps appear in the update summary and
respect `--dry-run`.

`update.restart` restarts jobs after an update when the output of their
`check` command changed, e.g. a daemon after its binary was updated. A
`label` is restarted with `launchctl kickstart -k`; a `command` runs
instead, for jobs kickstart can't restart (like a launcher that only
supervises a tmux session):

```yaml
update:
  restart:
    - label: com.example.daemon
      check: example --version
    - command: tmux kill-session -t example
      check: example --version
```

With `update.self_update: true`, each run also fast-forwards this checkout
(clean, on the default branch only) and reinstalls when new commits arrive.

After a successful update, the updater checks Claude, ChatGPT (Codex) and HerdOfMacs
if they were running when topgrade started. When the installed version or
build changes, the updater requests a normal quit and waits up to 15 seconds
for the original process to exit. It reopens the same app in the background,
including when the installer already closed it. It reports a failed
restart if the app refuses to quit or stays open. It never forces a quit.
Dry runs skip desktop restarts.

[ChatGPT includes Chat, Work and Codex](https://help.openai.com/en/articles/20001276-moving-to-the-new-chatgpt-desktop-app).
They restart together. The app controls which windows and tasks resume.

## Telegram

### Setup

1. Install [dotsecenv](https://dotsecenv.com/tutorials/installation/) and GnuPG
   (integration tested with dotsecenv **v0.11.1**):

   ```bash
   make deps   # or: brew install gnupg dotsecenv/tap/dotsecenv
   ```

2. Use your existing dotsecenv identity/vault. For a new setup, follow
   [First Secret](https://dotsecenv.com/tutorials/first-secret/): create or import
   a GPG identity, initialize config and vault, then log in by fingerprint.
   A personal vault can be initialized explicitly:

   ```bash
   dotsecenv init config -v "$HOME/.local/share/dotsecenv/vault"
   dotsecenv init vault -v "$HOME/.local/share/dotsecenv/vault"
   dotsecenv login YOUR_GPG_FINGERPRINT
   ```

   You manage the keys and GPG cache policy. `herd` never stores passphrases.

3. Create a bot with [@BotFather](https://t.me/BotFather) (`/newbot`). Obtain the
   intended chat's numeric ID from your existing setup or Telegram's
   [getUpdates API](https://core.telegram.org/bots/api#getupdates) after sending
   the bot a message and before starting its polling loop. Keep the bot token
   out of shell command arguments and history. Store both values using stdin:

   ```bash
   dotsecenv secret store herdofmacs::TELEGRAM_TOKEN
   dotsecenv secret store herdofmacs::TELEGRAM_CHAT_ID
   ```

   Run each command separately, paste the value, then end input with Ctrl-D.
   Values entered as stdin are not shell commands; be mindful of terminal echo
   and scrollback. Do not put literal values into an `echo ...` command.
   Use the same paths and secret names as in `config.yaml`.

4. Check unattended access and install:

   ```bash
   herd check credentials
   herd install
   ```

   In a checkout, use `make credentials-check` and `make install`. The check reads and validates both values without printing them or contacting
   Telegram. Successful decryption does not prove the token is accepted by
   Telegram or that the chat ID belongs to you; verify delivery on the target Mac.

### Several Macs in one chat

One bot can serve all your Macs. Each Mac has a role:

| `telegram.role` | This Mac | Tailscale |
|---|---|---|
| Not set | Works alone: reads the bot's messages for itself. Do not use it on a second Mac with the same bot | Not needed |
| `gateway` | Reads the bot's messages and passes commands to the clients. Choose one Mac that is always on. Only one Mac may be the gateway | Needed |
| `client` | Gets its commands from the gateway, and replies to Telegram itself | Needed |
| `notifier` | Sends alerts only, and takes no commands from Telegram | Not needed |

Each gateway and client gets its own topic: send `/read_status` there and that Mac answers. The main chat is for all
of them. Clients connect to the gateway over [Tailscale](https://tailscale.com), so a laptop works
from any network.

1. Install version 0.6.0 or later on every Mac. On the gateway and each client, sign in to Tailscale
   with the same account.
2. On the gateway, set this in `config.yaml` and run `herd install`:

   ```yaml
   telegram:
     role: gateway
   ```

3. On each client, store the same bot token and chat ID as in [Setup](#setup), set this
   and run `herd install`:

   ```yaml
   telegram:
     role: client
   ```

   On a Mac that should only send alerts, use `role: notifier` instead. The setup ends here for it.

4. The main chat asks whether the client may join. Tap **Allow**.
5. Open the topic with the Mac's name in the same chat. A message there says that the Mac is
   connected. Send `/read_status` there to check that it answers.

The chat must be a private one with your bot, not a group. When a Mac joins, `herd` turns on
topics for the bot and lists them in a sidebar.

**If you don't see the topic,** close the chat and open it again. Version 0.7.0 and earlier did
not turn on the sidebar. To turn it on for any bot, run this on a Mac that has the bot's token:

```bash
dotsecenv secret get herdofmacs::TELEGRAM_TOKEN |
  sed 's|.*|url = "https://api.telegram.org/bot&/setMySettings"|' |
  curl -sS -K - -d has_topics_enabled=true -d has_topic_sidebar=true -d allows_users_to_create_topics=false
```

It prints `{"ok":true,"result":true}` and never shows the token. For a token that is not in
dotsecenv, replace the first line with `pbpaste |` and copy the token first.

Where you send a command decides which Mac runs it:

| Command | In a Mac's topic | In the main chat |
|---|---|---|
| `/read_status`, `/read_vitals`, `/read_thermals`, `/read_swap`, `/list_outdated` and the other commands that only read | That Mac answers | Every connected Mac answers there, and offline Macs are listed |
| `/run_update`, `/list_sessions`, `/kill_session`, `/new_session` | That Mac runs it | Shows a button for each Mac. The answer appears in the topic of the one you tap |
| `/list_clients`, `/remove_client` | Works only in the gateway's topic | The gateway answers |

Update every Mac to the same version. A version from before the verbs does not know `/run_update`; send
`/update` in that Mac's own topic.

Each Mac sends its alerts and update reports to its own topic. The main chat says when a Mac
joins, and that Mac's topic says when it becomes idle or returns. The gateway gets its topic when
the first client joins.

Version 0.5.0 used `telegram.commands` and `telegram.other_macs`, which later versions ignore.
[Replace them](.releasetools/mind-the-diff/) before you update.

- **Idle Macs:** `/list_clients` shows the `herd` version of each Mac and when it was last connected. After 10 minutes
  without contact a Mac is idle. A silent message in its topic says when it
  becomes idle or returns.
  Clients still announce a boot or shutdown, but a restart of their bot only when its version changed.
- **Offline Macs:** the gateway keeps a command for 1 hour, then drops it and says so.
- **Tailscale down:** by default, `herd` leaves Tailscale off. To let it turn Tailscale back on and
  reopen its app within a minute, every time, click **Tailscale Off** in the menu bar window, so
  that it says **Tailscale On**. The button changes `tailscale.auto_restart` in `config.yaml` on
  that Mac, and needs no restart. It does not turn Tailscale off. While Tailscale is down, the Mac
  explains the problem in Telegram after 5 minutes and then every hour, and says when it is back.
  Alerts do not need Tailscale. A closed laptop stays quiet.
- **Gateway down:** no Mac gets commands until it returns. Alerts still arrive.
- **Security:** the connection uses TLS with a key made from the bot token, and Tailscale must
  confirm that the caller is your own device. It carries only the bot's commands. The gateway
  listens on TCP port 47600 of its Tailscale address. A tailnet with its own access rules must
  allow that port between your Macs.
- **Remove a Mac:** use `/remove_client`. If `herd` still runs there as a client, it asks to join
  again within about a minute: tap **Allow** to add it back, or **Refuse** to keep it out. To
  stop it from asking, set `role: notifier` on it and run `herd install`.
- **Add a refused Mac:** use `/remove_client` for it, then tap **Allow** when it asks again.
- **Different versions:** a client with version 0.7.0 or earlier answers commands from the main
  chat in its own topic, and one with version 0.11.0 or earlier shows as `version unknown` in
  `/list_clients`. Update all your Macs together.
- **Lost Mac:** remove it from Tailscale and with `/remove_client`, then
  [replace the token](#gpg-availability-and-rotation) on every Mac.

### GPG availability and rotation

Every lookup disables pinentry and has a 15-second timeout. A locked key, missing
secret, access denial, or integrity failure blocks the read. The installer checks
credentials before changing jobs. A dry run skips the vault. There is no
plaintext fallback.

For a passphrase-protected key, unlock it in your terminal before starting jobs:

```bash
herd unlock credentials
```

It prints the secrets, vault, config, key and keyring that the jobs use, and lets GPG ask for the
passphrase. Then it checks that the jobs can read both secrets without a prompt. It does the same from
every folder. `dotsecenv secret get` does not: when `~/.config/dotsecenv/config` lists a vault with a
relative path, the current folder decides which vault it reads and which key it unlocks.

GPG cache expiry or a reboot can make
later scheduled jobs fail until the key is available again. Choose an unattended
key-access policy appropriate for this Mac. `herd` leaves passphrases and GPG
cache settings alone. See dotsecenv's
[GPG agent guide](https://dotsecenv.com/guides/gpg-agent/). The running bot keeps
its loaded credentials in memory. The health job saves readings before it
loads credentials for a notification. Compaction requires no credentials.

With Telegram on, the health job reads both secrets every minute. If it cannot, for example because
the key is locked, the second failed check turns on the orange dot in the menu bar. The window gives the
reason and a button that copies `herd unlock credentials`. `herd read status` shows both too. After you
unlock the key, the next check clears the warning, within about a minute. The check uses the key, so
`default-cache-ttl` never runs out and the key stays unlocked until `max-cache-ttl`.

To rotate a token, revoke it with BotFather and store the new token for the
same bot with `dotsecenv secret store` as in [Setup](#setup). Finish any changes
to the allowed chat ID or the Telegram references in `config.yaml` first.
Then check both secrets and ask the running LaunchAgent to reload them.

```bash
herd check credentials &&
  launchctl kill SIGHUP "gui/$(id -u)/com.herdofmacs.bot"
```

Use the same commands for a chat ID or reference change alone. The bot finishes
the current poll or command, reads both secrets again and checks the token with
[Telegram](https://core.telegram.org/bots/api#getme). It switches both values
together before handling the next update and keeps its place in the queue.

Check `/tmp/herdofmacs.jsonl` for `Reloaded Telegram credentials.` and send
`/help` in the intended chat. If the reload fails, the previous chat stays
authorized. A revoked token stays unusable. Fix the issue and repeat the commands.

After validating a migration, remove obsolete `~/.config/herdofmacs/secrets`,
`~/.config/healthcheck-secrets`, and Telegram exports yourself. The installer
neither copies nor deletes these files. Encryption protects the stored vault;
it does not protect against root, a compromised running process, or another
process able to use your unlocked GPG agent.

### Start and shutdown messages

The bot sends one message after each boot. It says when the Mac started and
whether the previous session ended in a clean shutdown, which it reads from the
records behind `last reboot shutdown`. A boot without a shutdown record means
power loss, a crash or a forced power-off.

When macOS stops the bot for a shutdown or restart, it tries to send a message
first. The network can already be down by then.

The bot also reports its own restarts. Each start message names the version, and the one before it
when that changed, such as `version 1.1.0 (was 1.0.0)`:

| Message | When |
|---|---|
| ▶️ started | First run after installation |
| ⏸️ pausing | launchd stops the bot for a restart, an install or a logout |
| ▶️ back | The bot answers again, with how long it was away. A warning is added if it crashed or was killed |
| ⏹️ stopping | `telegram.enabled` is `false` and `herd install` removes the bot |

Messages you send during a pause wait in Telegram until the bot is back. The bot
does not run a command that waited more than 1 hour, and says so. A
command that is running when the bot stops is interrupted. Stopping the job by
hand with `launchctl bootout` also says "pausing", because launchd gives no
reason. A bot that keeps crashing sends at most one warning every 10 minutes.

The bot is a LaunchAgent, so the start message waits for a graphical login.
Unlocking FileVault over SSH is not enough.

### Defining the commands

You don't need to define commands by hand. Every time the bot starts it
registers its command list with Telegram (`setMyCommands`), which fills in
the `/` menu in the chat. `/help` is generated from the same list, so the
two always match.

To set the menu through BotFather instead, for example before the bot has
ever run: send `/setcommands` to @BotFather, pick your bot and paste the
output of:

```bash
herd run bot --print-commands
```

BotFather expects one `command - description` line per command, with no
leading slash. The current list:

```text
read_status - Health now, what is wrong or unusual, and sign-ins
read_vitals - Sensor readings, power use and network addresses
read_history - [N] — Last N checks and how now compares (default 5, max 20)
read_cpu - CPU and load trends over 24 hours
read_load - Load now and its trend over 24 hours
read_memory - Memory and swap trends over 24 hours
read_swap - Swap usage in GiB over 24 hours
read_thermals - Every named temperature sensor, and 24-hour trends
run_update - Update software now and report the result when done
read_update_log - Progress or result of the last update
list_outdated - List available updates without installing them
new_session - [--agent <agent>] [--name <name>] [<owner>/<repo>] — Start Claude or Codex in a trusted folder
list_sessions - List running Claude and Codex sessions
kill_session - [name] — End a Claude or Codex session; with no name, pick one
list_directories - Trusted folders in ~/git you can start a session in
list_clients - The Macs in this chat, their versions and when each was last connected
remove_client - Pick a Mac to remove from this chat
help - List all commands
```

The menu only shows command names; arguments go after the command, e.g.
`/read_history 10` or `/new_session --agent claude --name fix-alerts herdofmacs/herdofmacs`.
Telegram only allows letters, digits and underscores in command names, so
the menu uses underscores; typing `/new-session`, `/new session` or `/new s` works too, in any
case. A verb alone, such as `/list`, answers with a button for each command that fits. New commands are added to
`BotCommand.all` and `CommandDispatcher` in
[`Bot.swift`](Sources/HerdOfMacsCore/Bot.swift), plus this command list.

### Commands

| Command | What it does |
|---|---|
| `/read_status` | Health with the reason for each problem, readings that are higher than usual, chip energy and cost, and [sign-ins](#sign-ins) |
| `/read_vitals` | Current readings by category, 1-hour averages, 24-hour percentiles, network addresses, sign-ins and the version of `herd` |
| `/read_history [N]` | Recent checks and the same table as `/read_status` (default 5, maximum 20) |
| `/read_load` | Load now beside what is usual, with a 24-hour chart |
| `/read_cpu`, `/read_memory`, `/read_swap` | Charts of hourly averages for the last 24 hours |
| `/read_thermals` | Each named temperature sensor with its change from 15 minutes and 1 hour before, then the same charts |
| `/run_update` | Starts the `update` launchd job and sends the result when it finishes |
| `/read_update_log` | Live tail of a running update, or the last run's per-step summary |
| `/list_outdated` | What brew, mise, rustup and macOS would update; installs nothing |
| `/new_session [--agent <agent>] [--name <name>] [<owner>/<repo>]` | Starts Claude or Codex. Shows buttons for the agent and for the trusted folders when you leave them out |
| `/list_sessions` | Lists running Claude and Codex sessions |
| `/list_directories` | Lists the folders under `~/git` each agent trusts, i.e. where a session can start |
| `/kill_session [name]` | With no name, shows session buttons; selecting one ends it; its conversation stays available to `claude --resume` / `codex resume` |
| `/list_clients` | On the [gateway](#several-macs-in-one-chat): the Macs in this chat, their `herd` versions, and when each was last connected |
| `/remove_client` | On the gateway: shows a button for each Mac and removes the one you tap |
| `/help` | Lists all commands |

The bot only answers messages from `TELEGRAM_CHAT_ID` that start with `/`, and
ignores everything else. A command more than 1 hour old is not run. Health reports use
[HTML formatting](https://core.telegram.org/bots/api#html-style) with
monospaced tables, which every Telegram app can show. A wide table is turned
sideways when that makes it narrower. The bot sends plain text for other
replies, oversized reports and reports Telegram rejects with HTTP 400 or 404.

While a command runs, the chat shows "typing…". Commands that take more
than a few seconds (`/new_session`, `/list_outdated`) first reply with
a ⏳ message and send the result when it's ready; bad input is answered
straight away. `/run_update` replies at once. Each update, weekly or requested, sends a message
when it starts and a report when it finishes: the errors, the new versions and what was
restarted. If something failed, the full log is attached.

### Reading the health reports

`/read_status` and `/read_vitals` use the latest check if it is at most two minutes
old. Otherwise they take a fresh reading without adding it to the history.

Each problem gets one line with its value, how long it has lasted and the normal range:

```text
🟠 Mac Mini · DEGRADED
2026-12-30 21:42:47

🟠 Swap · 18.20 GiB for 25m · normal: below 16, critical from 32
```

| Check | 🟠 Degraded | 🔴 Critical |
|---|---|---|
| Chip temperature | Average from 85 °C | Hottest sensor from 95 °C in 2 checks in a row |
| CPU cores temperature | From 105 °C in 2 checks in a row | From 110 °C in 2 checks in a row |
| GPU temperature | From 90 °C in 2 checks in a row | From 95 °C in 2 checks in a row |
| SSD temperature | From 70 °C in 2 checks in a row | From 80 °C in 2 checks in a row |
| Battery temperature | From 45 °C in 2 checks in a row | From 55 °C in 2 checks in a row |
| Thermal pressure | Moderate | Heavy or worse |
| CPU | At least 90% busy while the 15-minute load is at or above the core count | Never |
| Swap | From `swap.degraded_gib` (16) | From `swap.critical_gib` (32), or from `degraded_gib` when the disk is too full to hold `critical_gib` |
| Battery | Under 1 hour left | Under 30 minutes left |
| Disk SMART | Never | Failing |
| Any reading | Unavailable in 2 checks in a row | Never |

CPU throttling and a drifted `features` setting are degraded too. The Telegram secrets count as a
reading: when `herd` cannot read them, no alert can arrive, so look at the menu bar. The first time a reading is
unavailable, the report names it with 🟡 and the reason, and the Mac stays healthy. Running on battery is healthy while an hour or more is left, and until macOS has an
estimate. Swap in use below the limit shows as 🟡 and leaves the Mac healthy.

The table in `/read_status` compares each reading with the last 24 hours:

- **Usual** is the 90th percentile of the last 24 hours without the last one. It needs 60
  checks.
- **Trend** says "High" and for how long when the reading is above that. A dip of
  up to five minutes does not restart the time. A longer dip or a gap in the checks, such
  as sleep, does. A reading that stays high becomes usual after about three hours.
- **↑ 35% in 1h** compares the mean of the last 15 minutes with the 15 minutes that
  ended an hour ago. It appears from 25%, or from 5 °C for temperature.

`Load /10` is the 1-minute load average on a Mac with 10 cores: at 10, every core has
work. `/read_load` and `herd read load` show the time of the latest stored check.

`/read_vitals` shows the current reading, the mean of the last hour, and the
nearest-rank p50, p90 and p99 of the last 24 hours.
**Chip temperature** comes from the chip's `tdie` sensors, which sit outside the CPU cores. Under load
the hottest one reaches about 90 °C on a Mac mini M4 and 59 °C on a MacBook Pro M1 Max. The cores are
hotter: they reach 105 °C on that Mac mini and 90 °C on that MacBook Pro, and macOS calls both normal.

The **Hottest °C** table in `/read_status` works like the load averages. It shows the 5 hottest parts of
the Mac, each by its hottest sensor: now, and the mean of the last 5 and 15 minutes. A high 15m
means that the part has been hot for a while. A high 1m alone means that it just became hot. `/read_vitals` shows every part.

Each Mac model has its own sensors, and Apple documents none of them. `herd` stores them all once a minute and
guesses the part from the sensor's name and the chip generation, so treat the names as approximate.
Sensors without a known part never alert. `herd read temps` prints every sensor, with the known ones
again under `parts`. Some are not real temperatures, such as a constant 8.49.

Reports round temperatures down to whole degrees Celsius after calculating
statistics. Core counts and total RAM use whole numbers.

CPU shows busy time. The E and P columns show efficiency and performance
cores. When per-core readings are available, `herd` averages busy time
across cores in each group and weights each frequency by its active time.
Memory shows active pages converted to GiB using the Mac's page size.

Chip W is the power the chip draws now. The energy line adds up the power readings of the last
24 hours in Wh. Each reading covers the time since the one before it, up to five minutes, so
sleep adds nothing. The cost uses `energy.price_per_kwh` (0.3623) and
`energy.currency` (€), and the yearly figure is 365 times the last 24 hours. Both
leave out the display, the disks and the rest of the Mac.

Each chart runs from oldest to newest. One bar represents the mean of one
hour. A dot marks an hour with no data. Telegram shows the metric in italics
and the lowest and highest hourly means in bold. Use `/read_swap` for swap usage
alone or `/read_memory` to see it alongside RAM usage.

At 03:15 local time, `herd run compact` summarizes complete days older than
seven days. Each transaction writes that day's statistics to `health_daily`
and deletes its raw `health_checks` rows. Each numeric sensor has a count,
mean and percentiles. Text values have counts.
Temperature spikes and update logs have separate histories.

### Claude and Codex sessions

`/new_session` starts a detached tmux session
(`<name>-claude` or `<name>-codex`) with Remote Control on by default.
Set `remote_control.enabled` to `false` in `config.yaml` to block new
sessions. You can still list and end existing sessions.

- **From the terminal:** `herd new session --agent claude [--name name] ~/any/folder`
  accepts any directory on this Mac. Without a directory it lists the folders that
  agent already trusts, wherever they are, and asks for one. In a folder the agent
  does not trust yet, the session waits at the agent's own prompt: run the
  `tmux attach` command that `herd` prints and answer it there. That first session
  runs without a worktree, because `claude --worktree` refuses untrusted folders.
- **Folder in Telegram:** tap the command in Telegram's menu, then the agent. The bot
  replies with a button for each folder that agent trusts; tap one to
  start. Or type `<owner>/<repo>`, matched ignoring case
  (`HerdOfMacs/herdofmacs` works), or a deeper path such as
  `MihaiBojin/website/docs`. It can be any folder, not only a git repo.
  `/list_directories` shows the trusted folders per agent, marking those
  that aren't git repos.
- **Trust:** Telegram only starts a session in a folder the agent already trusts.
  Claude and Codex both trust exact folders: trusting `~/git` or
  `~/git/<owner>` doesn't cover the repos inside it, and
  `claude --worktree` refuses an untrusted folder outright. To add one, run
  `claude` or `codex` in it once on the Mac and accept the prompt. The bot
  reads the agents' own records (`~/.claude.json`, `~/.codex/config.toml`)
  and never answers a trust prompt; an untrusted folder is refused before
  anything starts.
- **Name:** optional; letters, digits, `-` and `_` (tmux rewrites `.` and
  `:`). Without one you get `<folder>-<MMDD>`, such as `jazzy-fish-1230`. If
  that name was used today, the hour is added, then the minute, then the second:
  `jazzy-fish-1230-17`, `jazzy-fish-1230-1728`, `jazzy-fish-1230-172851`.
  The Claude and Codex apps show this name; tmux adds the agent, as in
  `jazzy-fish-1230-codex`. Names are unique across Claude and Codex, so
  `/kill_session <name>` always knows which to end. `herd` only lists and ends
  sessions that it started.
- **Worktrees:** with `remote_control.worktree: always` (the default) each
  session in a git repo gets its own worktree; `named` only when you pass a
  name; `never` runs in the folder itself. Folders that aren't git repos
  always run in place, and the reply says so.
- **Claude** runs `claude [--worktree <name>] --name <name> --rc <name>`. The bot
  includes the session link when Claude prints one.
- **Codex** requires a running app-server with Remote Control connected.
  The bot finds the socket with `codex app-server daemon version`,
  checks the connection through that socket and starts
  `codex --remote unix://<socket-path> -C <folder>`, or
  `codex -C <folder> --worktree` for a session with a worktree. Codex refuses
  `--worktree` with `--remote`, and connects to the same app-server without it.
  If either check fails, the bot refuses the launch. Codex manages its
  own daemon. The bot never starts or restarts it.
  The Codex app hides a conversation until its first message. `herd` names the new
  conversation, then sets a paused goal and clears it, which makes the app list it
  without a message or a model call. If that fails, the reply says so.
- **Pairing** a phone with the Codex app happens on the Mac: run
  `codex remote-control pair` and enter the short-lived code in the app. The
  bot does not send pairing codes, because anyone who can read the chat could
  use them.
- If a session started from Telegram still stops at a trust or login prompt (say,
  a trust record is stale), the bot ends it and reports the prompt.
- Sessions use each agent's default permission and approval modes.
  The bot never passes `--permission-mode`, `--dangerously-*` or
  `--ask-for-approval never`. `remote_control.max_sessions` caps how many
  run at once (both agents together).
- **macOS permissions:** a session `herd` starts has none of HerdOfMacs's permissions,
  and none of Terminal's. macOS treats `claude` or `codex` as its own app and shows
  any request on the Mac's screen, not on your phone. If a tmux server was already
  running, the session gets that server's permissions instead.
- `claude --worktree --tmux` isn't used because it tries to attach a
  terminal, which the bot (a launchd job) doesn't have.

### Sessions on another Mac

From a laptop, work in a session that runs on another Mac. The terminal connection
comes back by itself after the laptop sleeps or changes network.

```bash
herd list sessions --machine studio                  # what runs on studio
herd list sessions --all                             # what runs here and on your other machines
herd connect session                                 # choose a machine, then a session
herd connect session --machine studio                 # choose a session on studio
herd connect session --machine admin@studio work-claude
herd new session --machine studio --agent claude --name fix-login ~/git/my-project
```

`--machine` takes what `ssh` takes: `host`, `user@host` or an alias from
`~/.ssh/config`. For a host that you [added](#machines), `herd` fills in the account. There is no Telegram command for this.

**List** prints what `herd list sessions` prints on the other Mac. Without `herd` there, it
lists that machine's tmux sessions. Plain `herd list sessions` shows only this Mac's.

`herd` remembers each machine that answered a `--machine` command, as you typed it, in
`~/.local/share/herdofmacs/session_hosts`. `herd list sessions --all` lists the sessions on
this Mac, on all of those and on the [machines you added](#machines), and says which one did not answer.
`herd connect session` offers the same machines. To forget one, delete its line.

**Connect** needs only SSH and tmux on the other machine, so it also works with a Mac
or a Linux host that does not have `herd`.

- The name is the tmux session name. For a session that `herd` started, that is the
  name plus the agent: `work-claude`.
- Without `--machine` and a name, `herd` first asks which machine, once it knows another.
  With only a name, it opens that session on this Mac.
- Without a name, `herd` lists the sessions there and asks for one. Sessions that
  `herd` started come first, then all other tmux sessions, each group by name.
- A session that does not exist is an error. `connect session` never creates one.
- Other terminals attached to the same session stay attached.

**Reconnect** starts when the connection drops:

1. `herd` restores the terminal and prints
   `Connection to studio lost. Retrying every 2 s. Ctrl-C to stop.`
2. It tries again every 2 seconds, with no limit, until the machine answers or you
   press Ctrl-C.
3. When the machine answers, the session opens where you left it. The programs in it
   never stopped, because tmux kept them running there.

Detaching (`Ctrl-b d`) or ending the session ends the command. If the session is gone
when the machine answers again, for example after a restart, `herd` says so and stops.

**Start** uses the other Mac's own `herd` when it has one: its trusted folders,
session limit, worktree setting and folder picker apply, as in `herd new session`
there. Then `herd` attaches to the new session.

Without `herd` on the other machine, `herd` prints
`herd is not installed on studio; starting a plain session.` and starts the agent in
tmux itself. That path has limits:

- The directory is required. The name defaults to the folder name.
- There is no trust check, session limit or worktree. In a folder the agent does not
  trust, it asks in the session, where you are attached to answer.
- Claude runs with `--name` and `--rc`, so the Claude app shows it.
- Codex runs as `codex -C <folder>`, without the Remote Control check, so the Codex
  app may not show it.

Limits of these commands:

- **Keys only.** `herd` runs `ssh` with `BatchMode=yes`, so it never shows a password
  or host-key prompt, on the first connection or on a retry. Run `ssh <host>` once
  to accept the host key, and use a key that needs no passphrase prompt (an agent or
  the keychain).
- **First connection.** A host that does not answer at the start is an error, so a
  mistyped name does not retry forever. Retries begin only after the host answered once.
- **Delay.** SSH needs about 10 seconds to notice a dead connection after the laptop
  wakes.
- **Path.** The remote commands run in the account's login shell (`$SHELL -lc`), so
  Homebrew's `tmux` is found when your shell profile sets the path.
- **Names.** A session name or folder with a quote or a backslash is refused.
- **`~`.** Your own shell expands `~/git/x` to this Mac's home folder before `herd`
  sees it. Quote it (`'~/git/x'`) to mean the other machine's home.

Session, folder and restart pickers show eight choices per page, with Previous/Next
buttons when needed. `/kill_session claude/name` or `/kill_session codex/name`
can target an agent explicitly; `/kill_session name` still works.

### Sign-ins

The Sign-ins table on `/read_status` and `/read_vitals` marks valid sign-ins and keys
with ✅. A ⚠️ flags a renewal window or an unavailable check. A 🔴 marks an
expired sign-in or key, or a signed-out agent.
Claude gets a ⚠️ when the earliest possible end is six calendar days away
or sooner. Run `claude auth login` on the Mac to renew it.

Codex reports its login method. For ChatGPT, `/read_vitals` also shows the last
renewal and the access token's expiry when available. Codex can renew
that token automatically. Neither report includes account IDs, emails
or keys.

The Telegram row shows when the GPG key used by dotsecenv expires.
The health check warns when fewer than 30 days remain.

## Layout

| Path | What |
|---|---|
| `Package.swift`, `Package.resolved` | Swift package and pinned YAML dependency |
| `Sources/HerdOfMacsCore/` | Native jobs, bot, sessions, config, SQLite, HTTP and installation |
| `Sources/herd/` | CLI executable entry point |
| `Sources/CProcess/` | Small C adapter for process groups, timeouts, power events and SMC temperatures |
| `Tests/HerdOfMacsCoreTests/` | Isolated tests with temporary state and fake external tools/HTTP |
| `Makefile`, `install.sh` | Build/run targets and installation bootstrap |
| `Sources/HerdOfMacs/`, `app/` | Menu bar app, its icons and `Info.plist`, and the Homebrew cask template |
| `scripts/` | Compatibility wrappers, app build and signing; no monitoring or bot logic |
| `launchd/` | Templates rendered to `~/Library/LaunchAgents/com.herdofmacs.*.plist`, invoking the CLI directly |
| `topgrade.toml` | topgrade config, also linked to `~/.config/topgrade.toml` |

Data lives in `~/.local/share/herdofmacs/` (`herdofmacs.db`, update logs, older logs,
bot offset, last announced boot, last ntfy push, a copy of the previous app).

### Logs

All background jobs and the menu bar app write to `/tmp/herdofmacs.jsonl`, one JSON object a line.
Each line starts with `time` (ISO 8601, UTC) and `level` (`ERR`, `WARN`, `INFO` or `DEBUG`), then has `job`, `message`
and, for a failure, `error`. The app is the job `menu-bar`, and its update `update-app`. A job run writes one line with its result, and more only when something fails:

```json
{"time":"2026-12-31T13:09:00.123Z","level":"INFO","alerted":false,"avg_c":57.24,"job":"tempwatch","max_c":65.07,"message":"Temperature check","streak":0}
```

The bot logs an error that repeats once an hour, and `skipped_repeats` counts the ones it left out. Health
readings are in the database, not in the log. topgrade's own output stays in `update-logs`, and the update's
line names the file in `output`.

`herd get logs` prints the newest lines first. `--level` leaves out the less serious ones, and `--pretty` prints
text for people, in color if the terminal has it. `--since 6h` or `--since 2d` prints all lines
of that time, and `N` still limits them. To see the problems of the last six hours:

```shell
herd get logs --level WARN --since 6h --pretty
```

Once a day, at 00:00 UTC, the health check moves the log to `~/.local/share/herdofmacs/logs/herdofmacs-<date and time>.log` and a new one starts.
It deletes each older file 8 days after its last line. During an update, the move waits. `herd get logs` reads the
older files too. To change this, set `log.rotate_every` and `log.keep` in `config.yaml` to hours or days, such as `12h`.

Without `--pretty`, each line is JSON, for `jq`. A crash writes plain text, which shows at every level.

In a terminal, the same commands print text.

## License

[Apache License 2.0](LICENSE)
