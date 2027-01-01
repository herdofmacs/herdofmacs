# 001: Swift CLI and macOS automation

- **Status:** Implemented in this change; macOS hardware rollout remains to be verified.
- **Date:** 2026-11-15
- **Scope:** Monitoring, temperature alerts, updates, Telegram commands, agent sessions, installation, persistence, build automation, and CI.
- **Related:** [Migration assessment](../swift-migration.md), [user guide](../../README.md), [configuration example](../../config.example.yaml).

## Context and decision

herdofmacs monitors an always-on Apple Silicon Mac and provides administration
through a Telegram bot. Its original implementation comprised about 2,450 lines
of Bash plus a small Swift IOKit temperature reader. Most shell code handled
configuration, parsing, state, SQL, HTTP, and coordination between processes.
These responsibilities benefit from typed models and tests that do not require
live hardware, credentials, or package updates.

Swift Package Manager builds one executable, `herd`. The CLI runs the health
checks, temperature watcher, bot, updater, agent sessions and installer. Shell
scripts bootstrap the build or forward commands to the CLI. A small C adapter
provides POSIX process groups, cancellation, and descendant termination.

Existing macOS and third-party executables remain integration boundaries:
`powermetrics`, `top`, `sysctl`, `vm_stat`, `diskutil`, optional `smartctl`,
`uptime`, `pmset`, `ifconfig`, `launchctl`, `sudo`, `topgrade`, Git, tmux, Claude,
and Codex. Swift supplies their arguments and interprets results. Replacing
package managers, launchd, or agent remote-control protocols is outside this
change. Direct Mach/SystemConfiguration collectors are possible later, after
comparison of their measurement semantics on actual Macs.

## Architecture and execution model

```mermaid
flowchart TD
    Terminal[CLI / Makefile / compatibility aliases] --> App[Application]
    Launchd[launchd jobs] --> App
    App --> Health[HealthCheck / HealthCollector]
    App --> Watch[TemperatureWatcher]
    App --> Update[Updater]
    App --> Install[Installer]
    App --> Bot[BotLoop / CommandDispatcher]
    Bot --> Health
    Bot --> Sessions[Sessions]
    Bot -->|kickstart separate job| Launchd
    Health --> Sensors[TemperatureSample / IOKit]
    Watch --> Sensors
    Health --> DB[Database / SQLite]
    Watch --> DB
    Update --> DB
    Bot -->|read-only queries| DB
    Health --> Telegram[Messaging / Telegram]
    Watch --> Telegram
    Update --> Telegram
    Bot --> Telegram
    Update --> Runner[Running / ProcessRunner / CProcess]
    Health --> Runner
    Sessions --> Runner
    Install --> Runner
```

The diagram's components are implemented as follows:

| Component | Responsibility and source |
|---|---|
| `Application` | Argument/alias dispatch, platform checks, configuration and dependency construction; [Application.swift](../../Sources/HerdOfMacsCore/Application.swift) |
| `Settings`, `Credentials`, `Paths` | YAML, dotsecenv credentials and filesystem locations; [Configuration.swift](../../Sources/HerdOfMacsCore/Configuration.swift), [Credentials.swift](../../Sources/HerdOfMacsCore/Credentials.swift), [Support.swift](../../Sources/HerdOfMacsCore/Support.swift) |
| `HealthCollector`, `HealthCheck` | Collection, grading, history and notification cadence; [Health.swift](../../Sources/HerdOfMacsCore/Health.swift) |
| `TemperatureSample`, `TemperatureState`, `TemperatureWatcher` | IOKit readings and sustained-spike/recovery behavior; [Temperature.swift](../../Sources/HerdOfMacsCore/Temperature.swift) |
| `Database` | Bound SQL parameters, schema setup/migration and read-only queries; [Database.swift](../../Sources/HerdOfMacsCore/Database.swift) |
| `Ntfy` | CPU readings for a phone widget; [Ntfy.swift](../../Sources/HerdOfMacsCore/Ntfy.swift) |
| `Telegram`, `Messaging`, `BotTransport` | JSON HTTP, documents, notification substitution and polling; [Telegram.swift](../../Sources/HerdOfMacsCore/Telegram.swift), [Bot.swift](../../Sources/HerdOfMacsCore/Bot.swift) |
| `BotCommand`, `ParsedCommand`, `CommandDispatcher`, `BotLoop` | Menu, validation, all command handlers, authorization and durable offsets; [Bot.swift](../../Sources/HerdOfMacsCore/Bot.swift) |
| `Sessions` | Project confinement and Claude/Codex lifecycle in tmux; [Sessions.swift](../../Sources/HerdOfMacsCore/Sessions.swift) |
| `Updater`, `UpdateSummary` | Topgrade execution, restart policy, self-update and outcomes; [Updater.swift](../../Sources/HerdOfMacsCore/Updater.swift) |
| `Installer` | Dependency setup, migrations, aliases, sudoers and launchd; [Installer.swift](../../Sources/HerdOfMacsCore/Installer.swift) |
| `ProcessRunner`, `JobLock`, `CProcess` | Argument-vector execution, output capture, cancellation and mutual exclusion; [Support.swift](../../Sources/HerdOfMacsCore/Support.swift), [process.c](../../Sources/CProcess/process.c) |

The health check, temperature watcher, compactor and updater run once per launch.
The bot is a long-running polling process. launchd owns scheduling and bot
restarts; no additional scheduler, service, web server or resident Swift daemon
is introduced. The bot starts updates through a separate launchd job so a bot
restart cannot terminate an update in progress.

## CLI and compatibility entry points

| CLI invocation | Behavior |
|---|---|
| `herd get temps` | Print sorted-key JSON containing die average, maximum, and individual sensors on Apple Silicon |
| `herd run healthcheck [--no-notify]` | Collect and persist one health check, print its report, and optionally notify |
| `herd get status`, `vitals`, `history [N]`, `cpu`, `load`, `memory`, `swap`, `thermals`, `update-log` | Print the corresponding Telegram report as plain text |
| `herd run compact` | Summarize whole days older than seven days in SQLite |
| `herd run tempwatch [--no-notify]` | Collect one temperature sample, persist spike/alert state, and optionally notify |
| `herd run update [--dry-run] [--no-notify]` | Run configured topgrade steps, persist/log the outcome, and apply eligible restart/self-update actions |
| `herd run bot` | Run the authorized Telegram command loop |
| `herd check credentials` | Read/validate dotsecenv Telegram credentials without printing them or contacting Telegram |
| `herd unlock credentials` | Do the same lookups with pinentry allowed, then check them without it |
| `herd run bot --print-commands` | Print the BotFather menu without credentials or network access |
| `herd new session --agent claude\|codex [--name name] [directory]` | Start a session in any directory, or pick one of the folders that agent trusts |
| `herd list outdated`, `list sessions`, `list directories`, `kill session` | Run the matching bot command locally |
| `herd run command <name> [arguments]` | Execute any bot command locally using the same dispatcher |
| `herd connect [machine] [user@]host` | Open Screen Sharing to a host, with the account saved by `herd add machine` unless one is given |
| `herd install [--dry-run] [--from-update]` | Install or refresh local integration, or print the plan |
| `herd version`, `--version` | Print the release, or `git describe` for a build from a checkout |
| `herd help`, `--help`, `-h` | Print CLI help. Subcommands also accept `--help` |

Unknown commands/options fail with nonzero exit status. Runtime errors go to
stderr. The updater returns nonzero for failed, timed-out, or interrupted runs;
a completed health check can return zero while reporting DEGRADED or CRITICAL.
Health status is monitoring data, distinct from failure to execute the command.

The installer links `~/.local/bin/herd` and these executable aliases to the
same binary. The aliases are `herd-healthcheck`, `herd-compact`, `herd-tempwatch`, `herd-update`,
`herd-bot`, and `apple-temps`. The executable name selects the corresponding
subcommand. `make build` links `bin/apple-temps` to `herd`. Existing
`scripts/{healthcheck,tempwatch,update,bot}.sh` links forward to the native CLI.
`install.sh` runs `make build` and then `herd install`.

Help, the command menu, builds, tests, installer plans, and queries against an
existing database are supported on Linux, and so are Claude sessions and the SSH
commands for other Macs. Collection, real installation, the
live bot and macOS administration require macOS. tmux listing and project
listing remain dependent on local tools/directories even when callable on Linux.

## Configuration, dependencies, and credentials

The package requires Swift 5.9+ and targets macOS 13+. IOKit die temperatures
require Apple Silicon. The only Swift package dependency is Yams 5.1.3, pinned
in `Package.swift` and `Package.resolved`. SQLite uses the platform C library;
Linux builds need development headers such as `libsqlite3-dev`.

dotsecenv and GnuPG must be configured before live jobs or installation; the
integration is tested with dotsecenv v0.11.1. Vault cryptography and GPG identity
management remain with dotsecenv, through its supported CLI.
Homebrew installs topgrade when missing. tmux and agent binaries are needed only
for session commands. The Swift runtime no longer invokes yq, jq, curl, the
SQLite CLI, Perl or GNU timeout. The checkout remains necessary for the example
configuration, topgrade configuration, launchd templates, and self-update.

### Settings

Settings live in `~/.config/herdofmacs/config.yaml`. Missing keys use defaults;
explicit `false`, zero, and empty lists are preserved. New one-shot jobs reload
the file, and the live bot reloads settings before dispatching each command.
Changes to installed schedules or machine features require running the installer.

| Setting | Default / meaning |
|---|---|
| `telegram.enabled` | `true`; `false` skips the credential check and the bot job, and sends notifications to the job logs |
| `telegram.token_secret` | `herdofmacs::TELEGRAM_TOKEN`; dotsecenv secret reference, never a value |
| `telegram.chat_id_secret` | `herdofmacs::TELEGRAM_CHAT_ID`; numeric allowed-chat ID in the vault |
| `telegram.dotsecenv_config` | `~/.config/dotsecenv/config`; passed explicitly to dotsecenv |
| `telegram.dotsecenv_vault` | Unset; optional absolute/`~/` path restricting lookup to one vault, otherwise first match in config order |
| `telegram.gpg_home` | `~/.gnupg`; passed explicitly as GNUPGHOME to dotsecenv |
| `machine_name` | Localized host name, falling back to the process host name |
| `ntfy.topic` | Unset, which turns the push off; 1–64 characters from `A-Z a-z 0-9 _ -`. Works like a password, but is stored in the YAML file |
| `features.prevent_sleep` | Off; when enabled, installation sets `pmset -a sleep 0` and health checks detect drift |
| `tempwatch.warn_avg` | 85°C average die threshold; finite, greater than 0 and less than 150 |
| `tempwatch.consecutive` | 2 consecutive hot samples; must be positive |
| `tempwatch.realert_seconds` | 1800 seconds between repeat alerts; nonnegative, including zero |
| `swap.degraded_gib` | 16 GiB; must be positive |
| `swap.critical_gib` | Twice `degraded_gib`; must be above it |
| `energy.price_per_kwh` | 0.3623; finite and nonnegative |
| `energy.currency` | `€`; 1–8 characters, printed before the amount |
| `update.schedule.weekday` | 0 (Sunday), range 0–6 |
| `update.schedule.hour` | 4, range 0–23 |
| `update.schedule.minute` | 0, range 0–59 |
| `update.timeout_minutes` | 60; effective process timeout is at least 60 seconds |
| `update.tools` | Missing/empty runs all topgrade-detected steps except disabled ones; the example lists `brew_formula`, `brew_cask`, `mise`, `rustup`, `node`, `pnpm` |
| `update.restart` | Empty list; each entry may have `check`, `label`, or `command` |
| `update.self_update` | Off; opt in to a clean-default-branch fast-forward and reinstallation |
| `remote_control.enabled` | `true` enables Remote Control for new sessions |
| `remote_control.projects_dir` | `~/git`; `~` and `~/...` expand against the user's home |
| `remote_control.worktree` | `always`; alternatives are `named` and `never` |
| `remote_control.max_sessions` | 5 across Claude and Codex; must be positive |

Invalid typed values, threshold ranges, schedules, or worktree policies fail
visibly. A non-finite effective update timeout is rejected. Existing machine
configuration is not overwritten by installation.

### Paths and environment overrides

| Variable / file | Purpose |
|---|---|
| `HERDOFMACS_DIR` | Explicit checkout location; otherwise discovered by walking from the executable or working directory |
| `HERDOFMACS_CONFIG_DIR` | Override `~/.config/herdofmacs` |
| `HERDOFMACS_DATA_DIR` | Override `~/.local/share/herdofmacs` |
| `HERDOFMACS_TOPGRADE_CONFIG` | Override the checkout's `topgrade.toml` for updater execution |
| `HERDOFMACS_CLAUDE_BIN` | Override `~/.local/bin/claude` |
| `HERDOFMACS_CODEX_BIN` | Override `/opt/homebrew/bin/codex` |
| `HERDOFMACS_RC_STARTUP_WAIT` | Session startup observation window; default 8 seconds, clamped to 0–60 |
| `SKIP_TELEGRAM=1` | Suppress job HTTP notifications, including the ntfy push; the live bot refuses this setting |
| `TMUX_TMPDIR` | Inherited by tmux; use a private directory for isolated session integration tests |

`--no-notify` does not require Telegram credentials. Health checks still persist
and print results but do not push to ntfy or advance their heartbeat timestamp. Temperature
watching still advances its monitoring/alert state; messages are printed instead
of delivered. The updater still creates records/logs and prints its notification.
With `--dry-run`, topgrade simulates updates and `herd` records the result locally.

### Credential handling

`Credentials.load` reads two named values through dotsecenv. Its argv is:

```text
dotsecenv --no-pinentry --config <path> [--vault <path>] secret get -- <reference>
```

The default references are `herdofmacs::TELEGRAM_TOKEN` and
`herdofmacs::TELEGRAM_CHAT_ID`. YAML stores references and paths only. `~/` expands
against `Paths.home`; relative config/vault/GPG paths are rejected. HOME and
GNUPGHOME are supplied explicitly, with the same config path under launchd and
interactive invocations. Shell-only DOTSECENV_CONFIG/XDG/GNUPGHOME choices must
be copied into YAML. Paths inside the dotsecenv config should also be absolute.
The default working directory for secret reads is the user's home.

The provider uses raw stdout to preserve numeric chat IDs exactly (dotsecenv's
JSON output applies smart JSON conversion). It removes a single output newline,
validates the token format and a canonical, nonzero Int64 chat ID, and never
includes invalid values in errors. `--` keeps references out of option parsing.
The dotsecenv CLI owns decryption, signature/hash checks, recipient access,
identity/login and cryptographic policy. herdofmacs does not parse or modify the
vault, implement encryption, or load a `.secenv` shell plugin.

`SecretProcess` is intentionally separate from the normal file-backed process
runner. A small C `mv_capture` adapter drains stdout into a **16 KiB bounded
memory buffer**, discards stderr to `/dev/null`, disconnects stdin, and runs the
child in an isolated process group. It imposes a **15-second timeout per value**;
overflow, timeout and cancellation terminate the group and reap the child. The
read loop also handles a parent exiting while a descendant holds the pipe open.
Failures become allowlisted descriptions based on exit status, never captured
output. No decrypted output is written to temporary files, logs, argv, plists,
or exported variables. Legacy TELEGRAM_TOKEN/TELEGRAM_CHAT_ID exports are stripped
from child environments. Telegram uses an ephemeral URLSession to avoid disk
caches, preserves TLS verification, and redacts token-bearing URLs from errors.
Swift strings and the URLSession request still hold plaintext in process memory;
there is no claim of secure erasure or protection from process/root compromise.

The plaintext credential parser and environment fallback are removed. Existing
`~/.config/herdofmacs/secrets` and `~/.config/healthcheck-secrets` are neither read,
created, migrated, nor deleted. Users transfer values with dotsecenv's stdin-based
`secret store`, validate them, and remove old copies themselves. See
[Telegram setup](../../README.md#setup) for the full operational sequence.

`herd check credentials` / `make credentials-check` validates both lookups
without printing values or contacting Telegram. Installation runs the same check
before any mutation; dry runs skip it. No vault is needed for help/menu, tests,
local commands, or `--no-notify`. Missing dotsecenv/config/secret, denied access,
invalid vault data or locked GPG keys fail closed; there is no weaker fallback. While the key is locked,
messages wait in the `outbox` table, as [design 005](005-locked-key-and-command-names.md) describes.

`--no-pinentry` prevents unattended jobs from opening a dialog or hanging for a
passphrase. `herd unlock credentials` runs the jobs' own lookups without that option,
from the home folder and with the same config, vault and keyring, so GPG asks for the
key that the jobs need. A printed `dotsecenv` command cannot promise that: dotsecenv
resolves a relative vault path from the current folder.
GPG cache expiry or reboot can prevent subsequent scheduled
notifications/jobs until access is restored. herdofmacs does not handle key
passphrases, create unprotected identities, extend cache lifetimes or change
keychain policy. An always-on installation needs an explicit unattended key-access
policy; a one-time successful preflight is not a guarantee of future access.

One-shot jobs read the current values when needed. The bot loads both values at
startup and on [`SIGHUP`](../../README.md#gpg-availability-and-rotation).
The signal handler sets a flag. Before each poll and each update, `BotLoop`
checks that flag. On request it reads the current YAML and both dotsecenv secrets,
checks that the [bot ID matches the update queue](https://github.com/tdlib/telegram-bot-api/blob/master/telegram-bot-api/ClientManager.cpp#L67-L127)
and calls [`getMe`](https://core.telegram.org/bots/api#getme) with the new token.
The bot keeps the previous pair if any step fails.

Each command uses one client for authorization, acknowledgments and replies.
The bot keeps its lock and offset across reloads. Revoke compromised tokens
with BotFather. The local credential check verifies access and format only.
Verify chat ownership separately.

Contract references: dotsecenv's [CLI reference](https://dotsecenv.com/reference/),
[GPG agent guide](https://dotsecenv.com/guides/gpg-agent/), and
[threat model](https://dotsecenv.com/concepts/threat-model/). An encrypted vault
protects stored values; root, an unlocked GPG agent accessible to other processes,
and a compromised application remain outside that protection.

## Health monitoring

The health job collects a snapshot every minute and writes it to
`health_checks` before loading credentials for an alert or heartbeat.
`status` and `vitals` read the latest row. If it is missing or more than
two minutes old, they collect a live snapshot without writing a row.

| Area | Source and recorded/displayed information | Grading |
|---|---|---|
| Chip temperature | Shared IOKit reader; average and maximum of the `tdie` sensors in °C | Average ≥85°C warns; maximum ≥95°C in two checks in a row is critical; unavailable sensors warn |
| Other temperatures | Every SMC and IOHID sensor, see [design 004](004-temperature-sensors.md) | CPU cores ≥105°C warn, ≥110°C are critical; GPU 90 and 95°C; SSD 70 and 80°C; battery 45 and 55°C; each needs two checks in a row |
| Thermal pressure | `sudo -n /usr/bin/powermetrics --samplers thermal,cpu_power,gpu_power -n 1 -i 1000` | Nominal is normal; moderate warns; heavy/critical/trapping/sleeping are critical; unknown pressure warns |
| Power and clusters | powermetrics CPU/GPU/combined mW, mean per-core idle percentages and active-time-weighted MHz by cluster. Cluster totals supply missing per-core data. | No separate power threshold |
| Fan information | Raw powermetrics report, including fan/RPM lines when provided | No independent numeric fan table or threshold |
| CPU activity/processes | Second sample from `top -l 2 -s 1 -n 5` for user, system and idle percentages | ≥90% busy warns when the 15-minute load is also ≥core count. Missing idle data warns. |
| Memory and swap | `sysctl hw.memsize` for total GiB, `vm_stat` for page counts and `sysctl vm.swapusage` for swap MiB | Swap ≥`swap.degraded_gib` warns. It is critical when it is also ≥`swap.critical_gib`, or when used swap plus free disk space is below `swap.critical_gib`. Missing swap data warns |
| Disk | `diskutil info -plist disk0`; optional `sudo -n smartctl -a disk0` | Failing SMART or an explicit smartctl FAILED result is critical; missing disk SMART status warns |
| Uptime/load | `uptime`, `sysctl hw.ncpu`, `sysctl vm.loadavg`; core count and 1/5/15-minute load | Graded with CPU activity: load alone jumps after a wake while the CPU is idle. Missing load warns |
| Throttling | `pmset -g therm`; CPU speed limit and warning output | A speed limit below 100% or recognized recorded thermal warnings warns |
| Power source | `pmset -g batt`; AC, Battery, or Unknown, with the battery's percentage and minutes left | Under 60 minutes left warns; under 30 is critical. No estimate is healthy. An unknown source warns |
| Telegram secrets | One lookup of both secrets through dotsecenv when Telegram is on; skipped with `--no-notify` | A failed lookup is an unavailable reading |
| Prevent-sleep feature | `pmset -g` when enabled | Sleep setting other than 0, including unknown, warns and suggests reinstallation |

Collector subprocesses have 20-second limits. A reading that is unavailable, with its command's
failure as the reason, is a 🟡 notice. It warns when it was also unavailable in the check
before, at most 5 minutes earlier. Unavailable numeric fields remain SQL NULL. The highest issue severity
wins: any critical issue yields `CRITICAL`; otherwise any warning yields
`DEGRADED`; otherwise the check is `HEALTHY`. `issues` stores one line per problem,
`🟠 Name · value · normal: range`, and NULL when there is none. Reports, alerts and the menu
bar show these lines. Reports and alerts add how long the same name has been in `issues`. The database retains metrics rather
than entire raw command reports; raw diagnostic sections are printed locally.

Severity changes trigger immediate notifications. Unchanged DEGRADED and
CRITICAL states trigger reminders every 300 seconds. Healthy checks send
a heartbeat every 21,600 seconds. `last_notification` stores
the epoch and status of the last successful notification (older files hold only
the epoch); a send failure leaves it unchanged for retry. Numbers
shown by the shared formatter use two decimal places.

### ntfy push

With `ntfy.topic` set, the health job POSTs one line of JSON to
`https://ntfy.sh/<topic>` after it stores the row and before any Telegram send:
`{"t":<epoch seconds>,"temp":<cpu_die_temp_max>,"cpu":<100 - cpu_idle_pct>}`.
`t` is the time in the row's `timestamp`. Readings have one decimal, and missing
readings are `null`. The request sets no title or tags.

`last_ntfy_push` stores the reading time of the last successful push. A push is
due 570 seconds later: the 600-second interval less half a run, so launchd
jitter cannot delay it by a whole run. A clock that moved backwards also makes
it due. The request has a 10-second limit. A transport error or a status other
than 2xx leaves the file unchanged, so the next run retries. The error log has
only the code, never the URL. A failed push affects neither the health check nor
its Telegram alert. The server and interval are constants.

## Temperature sampling and alert state

The reader matches IOHID services for Apple's temperature usage page, obtains
product names and temperature events, and ignores non-finite values and values
outside the open interval 0–150°C. Sensor names containing `tdie` supply the die
average and maximum. Values are rounded to two decimals; absence of die samples
is an error instead of a zero-temperature success. The reader's output is Codable
JSON with `cpu_die_avg`, `cpu_die_max`, `sensors`, `smc` and `parts`.
`herd get temps` and the health check read the SMC temperatures, which takes 0.7 seconds; the app and the temperature job do not.

Every scheduled temperature check performs these transitions:

1. Acquire the temperature-job lock and read `tempwatch_state`.
2. At or above `warn_avg`, increment the streak and insert a `temp_spikes` row.
3. Once the streak reaches `consecutive`, send the first alert, or a repeat if
   `realert_seconds` has elapsed since the last alert.
4. Below the threshold, reset streak/alerted state and send recovery only if an
   alert was active. Normal samples do not create spike rows.
5. Atomically persist `streak alerted last_alert_epoch`, keeping the old
   space-delimited format. Each spike row records whether an alert was already
   active before this sample's transition.

A failed delivery does not commit the new state, allowing the next run to retry.
The spike row can already have been written, so delivery and database insertion
are not one transaction. Malformed nonempty state fails rather than being
silently interpreted as a new monitoring session.

## Telegram interface and all commands

The registry generates the menu and help. The live bot registers it with
`setMyCommands`, polls `getUpdates` with a 10-second server timeout and a
15-second HTTP deadline, and processes updates in ID order. Only messages that
start with `/` and whose chat ID exactly equals `TELEGRAM_CHAT_ID` reach
dispatch. Other messages and unsupported updates are acknowledged by advancing
the offset without executing commands or answering. Dispatch normalizes case and hyphens to underscores, removes a leading
slash and `@botname` suffix, and matches the entire command word.

`PowerEvents` announces each boot once: `last_boot` holds the boot session UUID
and is written only after Telegram accepts the message, so a failed send is
retried before the next poll. Any other start is announced as the bot being back,
using `bot_state` to tell a pause from a crash. Each start message names the version. It also names
the version before it when that differs, which `bot_ready` still holds until the first poll.
On SIGTERM the bot announces a shutdown only if
loginwindow has passed its point of no return or the newest login record is a
shutdown. It checks for up to two seconds, independently of a pending poll.
Otherwise it announces a pause, or a stop if Telegram is turned off in the
configuration. Updates not yet processed stay unacknowledged for the next start.

Telegram and the CLI have the same commands: a verb and a noun, with a space in
the CLI (`herd list sessions`) and an underscore in Telegram (`/list_sessions`),
whose command names allow nothing else. A test compares both tables and lists the
commands that only one has. `herd new session` requires `--agent`, where Telegram
asks with buttons. `herd run update` does the work directly; use
`herd run command run_update` to start the update job as Telegram
does. Restarting other Macs is available only in the terminal.

| Command | Implemented behavior |
|---|---|
| `status` | Show health with its reasons, battery, swap, chip energy and cost, readings beside their usual range, and sign-ins |
| `vitals` | Show readings by category with 1-hour means and 24-hour percentiles. List network addresses, sign-ins and the version of `herd`. |
| `history [N]` | Show recent checks and the table from `status`. Cap positive counts at 20 and default to 5 |
| `cpu` | Chart busy time and load over 24 hours |
| `load` | Show the 1-minute load beside its usual range and the core count. Chart it over 24 hours. |
| `memory` | Chart memory and swap usage over 24 hours |
| `swap` | Chart hourly mean swap usage in GiB over 24 hours |
| `thermals` | List each named temperature sensor with its change from 15 minutes and 1 hour before, and chart die temperatures and chip power over 24 hours |
| `update` | Kickstart the independent update job unless it is running |
| `update_log` | Latest run status/failures and summary, or a recent live log tail; stale RUNNING rows display as INTERRUPTED |
| `outdated` | Refresh Homebrew metadata, then query Homebrew, mise, rustup and macOS for available updates; install nothing |
| `new_session_claude [<owner>/<repo>] [name]` | Pick a trusted folder or start Claude Code in detached tmux |
| `new_session_codex [<owner>/<repo>] [name]` | Pick a trusted folder or start Codex in detached tmux |
| `list_sessions` | List Claude/Codex sessions with creation time, directory, pane state, agent and worktree metadata |
| `kill_session <name>` | Stop the exact matching agent session; retain conversation history and worktrees |
| `list_directories` | List valid owner/repo folders, marking non-Git directories; deeper paths can be used when starting sessions |
| `help` | List commands and arguments; `/start` is an additional help alias |

The network listing in `vitals` excludes loopback, link-local IPv6, deprecated and
temporary addresses. Historical metric commands read the database without
collecting a new sample. Database queries open SQLite read-only.

The bot sends a typing action for accepted text commands. Slow session starts
and outdated queries send an initial acknowledgement. Processing is
sequential; this does not provide concurrent interactive command execution while
a slow handler is running. Homebrew/mise queries have 120-second limits, rustup
60 seconds, and macOS update listing 180 seconds.

Health reports use `sendMessage` with escaped HTML and monospaced tables.
`sendRichMessage` is avoided: Telegram accepts it even when the user's app can
only show "Unsupported message", so the bot cannot detect that and fall back.
HTTP 400 or 404 triggers a plain-text fallback. Oversized reports and
other messages use plain text split at 4,000 UTF-16 units with line
boundaries favored where possible. Unusually large graphemes are split on
Unicode scalar boundaries. Failed update logs use multipart document upload.
HTTP status and Telegram's `ok` result are checked; transport errors are
sanitized. Routine requests default to 40 seconds, typing to 5 seconds, and
attachments to 120 seconds. Polling errors back off two seconds; failed menu
registration is logged and does not stop polling.

The bot persists each completed update's next offset before sending its final
reply. A failed reply therefore cannot replay an already-completed admin action.
The offset is re-read after acquiring the bot lock. There is still a crash window
between an external side effect and the offset write; this is not exactly-once
execution. Handler errors become replies and are consumed. Offset-write failure
stops that processing attempt. SIGINT/SIGTERM end the loop after an active
operation returns or its timeout/cancellation is observed.

## Claude and Codex session lifecycle

Telegram projects live under the resolved `remote_control.projects_dir`. Inputs require
at least `owner/repo`, permit deeper components, and reject `.`/`..`, absolute
paths, invalid characters and symlink escapes. Matching is case-insensitive;
an exact-case match wins, and ambiguous alternatives fail. Non-Git directories
are supported.

Explicit names match `[A-Za-z0-9_-]{1,40}`. Generated names combine a sanitized
folder name and the date (`MMDD`), and add the hour, minute and second one at a
time while the shorter name is taken. A name is taken if a Claude or Codex session has it or
`session_names` lists it for today. The apps show the name, and the tmux session
is `<name>-claude` or `<name>-codex`.
`@rc_agent` marks the sessions that herd started; it lists and ends no others.
Claude and Codex share the configured session limit.

Worktree policy is `always`, `named` (only when an explicit name was supplied),
or `never`. Worktrees are requested only for Git folders. Commands preserve each
agent's default permission and approval modes.

Claude starts with `--name <name> --rc <name>`. For Codex sessions,
herdofmacs reads the running app-server's socket path from
`codex app-server daemon version`. The server must report `connected`
through `remoteControl/status/read` within five seconds. Sessions use
`--remote unix://<socket-path>`, except with `--worktree`: Codex refuses both
together, and uses the same server without `--remote`. The bot never requests pairing codes.
The bot leaves the daemon and its settings untouched.

The Codex app hides a conversation until it has a message or a goal. After the
launch, herd finds the new conversation with `thread/loaded/list` and
`thread/read`, names it, sets a paused goal and clears it. This starts no turn.
If no single new conversation matches the folder, or a request fails, the session
keeps running and the reply says to send a first message.

With `remote_control.enabled: false`, the bot refuses new sessions.

No approval bypass, trust acceptance, or login automation is added. tmux starts
with an argv vector and the required PATH, using exact `=session`/`=session:`
targets. Metadata records directory, agent and worktree usage. `remain-on-exit`
is enabled during startup inspection so early failures can be reported.

Startup observes the pane once per second for up to the configured window,
returning early for an agent failure, trust/login prompt, a Claude session URL,
or a live Codex pane after at least three seconds. A failed new session is killed
and its diagnostic tail reported. So is one that Telegram started and a prompt
blocks. `herd new session` keeps a blocked session and prints the `tmux attach`
command, so the user can answer the agent. Successful sessions disable
`remain-on-exit` and return connection instructions. Ending a session
does not delete its agent-managed worktree or resumable conversation.

## Updates, restarts, and self-update

The updater acquires `update.lock`, writes `update.pid`, marks abandoned RUNNING
rows INTERRUPTED, creates a new run row and a unique log, then invokes topgrade
from the user's home. During migration, running-state checks also recognize an
older shell updater through its PID and process command.

Topgrade receives the configured TOML, `--no-tmux`, `--no-ask-retry`,
`--notify-end never`, diagnostic logging, `--yes`, and `--only <tools...>` when
a nonempty tool list exists. Stdin is closed, and `TOPGRADE_SKIP_BRKC_NOTIFY=true`
skips topgrade's prompt on the first run of a major release. The TOML disables `system`, `pip3`
and `tailscale`, and enables cleanup and Homebrew autoremove. Homebrew builds
topgrade without its self-update feature and updates it as a formula. macOS
operating-system updates remain outside this updater.

ANSI escapes and carriage-return progress output are normalized for reports.
The final topgrade summary determines OK/FAILED step counts; version-change lines
are deduplicated. Outcomes include:

| Status | Meaning |
|---|---|
| `RUNNING` | Recorded before execution |
| `OK` | Child succeeded and a summary contains no failed steps |
| `FAILED` | Failed steps, nonzero child result with a summary, restart/check failure, or self-update failure |
| `TIMEOUT` | Timeout flag or timeout-related child status |
| `ERROR` | No usable summary or failure before normal result persistence, including spawn failure |
| `INTERRUPTED` | Previously abandoned RUNNING row or recognized termination/cancellation result |

The stored `exit_code` describes the topgrade child; later restart/self-update
failures can yield overall FAILED even when that code is zero. The CLI returns
nonzero for any non-OK outcome. The PID file is removed on exit; the file lock is
released automatically. Unexpected failures after creating a run finalize it as
ERROR when possible.

After topgrade succeeds, the updater checks the installed versions of
Claude and ChatGPT (Codex) instances that were open at startup. It checks
the bundle identifier on disk before quitting the original process and
again before reopening the app. A version or build change triggers a
normal quit with a 15-second deadline. If the installer already closed the
app, the updater skips the quit request. AppKit reopens it in the background.
A failed check, quit or launch marks the run FAILED.

For each restart entry, `check` output is captured before and after topgrade.
A changed successful check triggers the restart; an unchanged check skips it.
Without `check`, the entry restarts unconditionally for eligible OK/FAILED runs.
A nonempty `command` takes precedence over `label`; a label uses
`launchctl kickstart -k gui/<uid>/<label>`. Explicitly configured `check` and
`command` strings are the only application inputs intentionally evaluated with
`/bin/bash -c`. They are trusted local configuration, not Telegram command text.
Check and restart failures are recorded as failures. TIMEOUT/ERROR/INTERRUPTED
runs do not restart jobs.

With `self_update: true`, a nondry run requires a clean checkout on the origin
default branch, performs `git pull --ff-only`, and, if HEAD changes, invokes
`make build` and the resulting `herd install --from-update`. The installer
leaves the active update job alone. Build/install errors make the run FAILED.
The build is allowed 600 seconds and reinstallation 180 seconds; Git operations
are bounded. Detached-HEAD/default-branch errors are reported rather than reset.

When Homebrew replaced the app, the old process, still in memory, checks the new
version ([UpdateWatch.swift](../../Sources/HerdOfMacsCore/UpdateWatch.swift)). It copies the
bundle to `previous-app` before Homebrew runs. After the reinstall, `herd version`, the
loaded jobs, the bot and the menu bar app must all work for 12 seconds without a break,
within 120 seconds. The bot counts once `bot_ready` names its process ID and version. On
failure the updater restores the copy, reinstalls from it, runs the same checks and marks the
run FAILED.

- Bot and installer failures count only if the old version can read its token and call
  `getMe`. The new version then gets a second check, in case Telegram has just come back.
- Homebrew keeps the failed version in its record, so it does not install that version again.
  Reinstalling the old cask would lose this, and needs a cask file the tap no longer has.
- If the updater is interrupted, the new version stays and nobody checks it. A second
  watcher job would cover that short window, but would itself need installing and updating.

After a manual `brew upgrade`, no updater runs. The menu bar app is then the old process, and
([UpdateFollower.swift](../../Sources/HerdOfMacsCore/UpdateFollower.swift)) does the updater's part. While its
version is installed, it keeps a copy in `running-app`. When another version has been installed for
two of its minute checks and no updater holds `update.lock`, it makes that copy `previous-app`, runs
the checks above without the menu bar app, and reopens itself. The bot cannot do this: launchd ends
its whole process group on a restart, so nothing would be left to go back. The app tries each
version once, and changes nothing without a copy. Nothing checks that the reopened app runs.

A topgrade `--dry-run` does not restart jobs or self-update; it still executes
configured version checks and records a run/log. `--no-notify` is separate.
Results include duration, step outcome, updates, restart results, and self-update
information. Non-OK completed runs attach the full log. The newest 20 update logs
are retained after successful reporting. `/update_log` only reads paths resolved
under this installation's update-log directory; it does not read arbitrary
paths supplied in a database row.

## Persistence and process behavior

All persistent state defaults to `~/.local/share/herdofmacs`:

| File | Contents / lifecycle |
|---|---|
| `herdofmacs.db` | Existing SQLite history tables, retained across installation |
| `tempwatch_state` | `streak alerted last_alert_epoch`, atomically replaced |
| `last_notification` | Last successful health notification epoch and status |
| `last_ntfy_push` | Reading time (epoch) of the last successful ntfy push |
| `bot_offset` | Next Telegram update ID, atomically replaced |
| `session_names` | Session names generated today, one per line |
| `bot_ready` | Process ID and version of the bot, written after its first poll that works or that Telegram refuses because something else reads the bot (HTTP 409) |
| `previous-app` | Copy of HerdOfMacs.app from before the last update |
| `running-app` | Copy of HerdOfMacs.app that the menu bar app keeps of its own version |
| `failed_update` | Last version that failed its checks, and the report |
| `last_boot` | Boot session UUID of the last announced start |
| `bot_state` | `running`, `recovered` or `paused`, and the epoch it began |
| `update.pid` | Active updater PID; removed on orderly exit |
| `{healthcheck,compact,tempwatch,update,bot}.lock` | Each running job holds an advisory lock on its file |
| `update-logs/topgrade-*.log` | Unique updater logs with recent-run retention |

SQLite uses bound parameters, a five-second busy timeout and full-mutex opens.
Writers create missing tables and add the two die-temperature columns to older
health schemas when needed. Migrations are idempotent and preserve existing rows.
SQL NULL represents absent numeric measurements. The retained schema is:

| Table | Fields |
|---|---|
| `health_checks` | `id`, `timestamp`, `thermal_pressure`, `cpu_die_temp_avg`, `cpu_die_temp_max`, `cpu_power_mw`, `gpu_power_mw`, `combined_power_mw`, `e_cluster_freq_mhz`, `p_cluster_freq_mhz`, `e_cluster_idle_pct`, `p_cluster_idle_pct`, `cpu_user_pct`, `cpu_sys_pct`, `cpu_idle_pct`, `memory_total_gb`, `memory_free_pages`, `memory_active_pages`, `memory_compressed_pages`, `swap_used_mb`, `disk_smart_status`, `load_avg_1`, `load_avg_5`, `load_avg_15`, `cpu_cores`, `thermal_throttled`, `power_source`, `overall_status`, `issues`, `battery_pct`, `battery_minutes` |
| `sensors` | `id`, `source`, `key` |
| `sensor_readings` | `time`, `sensor`, `value` |
| `health_daily` | `day`, `metric`, `state`, `samples`, `mean`, `p50`, `p90`, `p99` |
| `temp_spikes` | `id`, `timestamp`, `cpu_die_temp_avg`, `cpu_die_temp_max`, `streak`, `alerted` |
| `update_runs` | `id`, `started_at`, `finished_at`, `duration_s`, `status`, `exit_code`, `ok_steps`, `failed_steps`, `upgraded`, `restarted`, `log_path` |

The compactor writes counts for text values except `issues`, and nearest-rank percentiles
and means for numeric sensors. It skips missing readings. One transaction
per local day saves the aggregates and deletes the raw checks. The day
containing the seven-day cutoff stays intact.

`ProcessRunner` resolves executables against a PATH that includes user-local
binaries, cargo, mise shims, Homebrew and standard system directories. It passes
arguments/environment directly, sets `GIT_TERMINAL_PROMPT=0`, and captures stdout
and stderr into files instead of pipes that could deadlock on large output.
Temporary outputs are removed after reading; update output is retained as a log.

Noninteractive children have `/dev/null` stdin and their own process group.
Timeout/cancellation sends SIGTERM, then SIGKILL after a short grace interval,
including descendants in that group, and reaps the child. Signal exits are
represented as 128 plus the signal; timeouts return 124. Interactive installer
sudo retains the foreground terminal group so prompts work. The process runner's
default timeout is 60 seconds; callers supply bounded overrides where needed.

## Installation, migration, and scheduling

The native installer:

1. Validates both dotsecenv credentials without pinentry before any mutation,
   unless `telegram.enabled` is `false`.
   Then checks for topgrade and installs it through Homebrew if missing.
2. Stops legacy `com.healthcheck.macmini`, `com.healthcheck.bot` and
   `com.tempwatch.macmini` agents, removes their old plists and script symlinks.
   A Mac that still uses the macvitals names also has those jobs and links
   removed, its folders and database renamed, and links left at the old folder
   paths. `--from-update` refuses this step because it needs a terminal.
3. Ensures configuration/data/bin/LaunchAgents directories.
4. Moves legacy `~/.local/share/mac_healthcheck/healthcheck.db*` to
   `herdofmacs.db*`, and moves `bot_offset`, `last_notification`, and
   `tempwatch_state` only where destinations are absent.
5. Copies example YAML only when no config exists. Credential values remain
   managed by dotsecenv; existing plaintext files are untouched.
6. Checks sudo access and, when needed, validates a temporary sudoers rule with
   `visudo` before installing it as root/wheel mode 0440. The rule grants
   powermetrics and, when opted in, the exact `pmset -a sleep 0` command.
7. Applies the prevent-sleep setting when enabled; disabling the feature leaves
   the machine's existing sleep setting alone.
8. Links the CLI and compatibility aliases, refusing to overwrite regular
   executable files. Links topgrade.toml, backing up a preexisting regular file.
9. Renders plists with Foundation serialization, supplying configuration/data/
   checkout environment paths. Changed or unloaded jobs are bootstrapped with
   bounded retries; an unchanged bot is restarted to pick up the new executable.
10. Preserves the updater when it is running or installation uses `--from-update`;
    a changed update plist may need a later manual installation.

Dry runs print these actions and perform only discovery/checks. They do not write
configuration, change sudoers/settings, replace links or start/stop jobs. The
shell bootstrap and Makefile may still produce local build artifacts before a
dry run. Installer reruns preserve user YAML and database history without
writing credentials or changing the vault/keyring. Tests exercise that behavior
with temporary paths and mocked system commands.

All labels use the prefix `com.herdofmacs`:

| Job | Scheduling and lifecycle |
|---|---|
| `healthcheck` | `StartInterval=60` with `RunAtLoad=false` |
| `compact` | `StartCalendarInterval` daily at 03:15 local time |
| `tempwatch` | `StartInterval=60`; `RunAtLoad=false` |
| `update` | `StartCalendarInterval` from YAML; default Sunday 04:00 local time; `RunAtLoad=false`; also manually kickstarted |
| `bot` | `KeepAlive=true`, `RunAtLoad=true`, `ThrottleInterval=10` |

Plists live in `~/Library/LaunchAgents`. Their ProgramArguments invoke
`~/.local/bin/herd <job>` directly. Stdout/stderr remain
`/tmp/herdofmacs-<job>.log` and `/tmp/herdofmacs-<job>.err`. The launch domain is
`gui/<uid>`, matching the existing per-user installation model.

## Build automation and CI

| Make target | Purpose |
|---|---|
| `build` | Incremental release build, publish `bin/herd` atomically and refresh the alias |
| `test` | Run the Swift XCTest suite |
| `lint` | Bash syntax and ShellCheck for bootstrap/forwarding scripts |
| `smoke` | Release build, help/menu/install-plan checks, and rejection of an invalid command |
| `ci` | Run lint, tests and smoke checks |
| `run ARGS="..."` | Build and invoke arbitrary CLI arguments |
| `healthcheck`, `tempwatch`, `bot`, `update`, `temps` | Build and invoke the corresponding job, forwarding `ARGS` |
| `credentials-check` | Build and verify dotsecenv access without printing values |
| `commands` | Build and print the Telegram menu |
| `install`, `install-dry-run` | Build and install or print an installation plan |
| `uninstall` | Build and remove the jobs, links and linked program of a source installation; keep settings, secrets and history |
| `clean` | Clear Swift build products and generated bin entry points |

`SWIFT`, `SWIFT_FLAGS`, `JOBS` (default 4), and `ARGS` are overridable. Build
products under `.build/` and `bin/` are ignored; `Package.resolved` is tracked.

[GitHub Actions CI](../../.github/workflows/ci.yml) runs on main pushes, pull
requests and manual dispatch. The matrix is `macos-latest` and Ubuntu 24.04 with a
20-minute job limit, read-only repository permissions, and cancellation of
superseded runs. It installs the lint/header dependencies, reports the toolchain,
resolves only the locked package versions, executes `make ci`, and checks that
tracked files remain unchanged. The macOS job also compiles the arm64 sensor
implementation. CI uses temporary config/data paths and `SKIP_TELEGRAM=1`.
The macOS label follows GitHub's latest stable hosted image (macOS 26 arm64
according to the [official catalog](https://github.com/actions/runner-images#available-images)
and [runner documentation](https://docs.github.com/en/actions/reference/runners/github-hosted-runners),
checked 2026-11-15). CI records the actual OS, architecture, Xcode and image
version to make alias migrations visible. Current runner selection guidance
and retirement sources are retained in [AGENTS.md](../../AGENTS.md).
The Linux job downloads dotsecenv v0.11.1 with a pinned SHA-256 obtained from its
GPG-verified release checksums and sets HERDOFMACS_TEST_DOTSECENV. An integration
test creates a disposable passphrase-protected GPG key and encrypted vault,
checks reads/rotation/missing-secret behavior, then kills that isolated agent to
verify `--no-pinentry` fails on a locked key. It never uses repository secrets or
a user's keyring. Local runs without that opt-in binary skip this one test.

The implemented tests cover settings/defaults, dotsecenv arguments and paths,
redaction, output bounds, invalid values, missing/locked credentials, absence of
legacy fallbacks and installer preflight ordering,
SQLite parameters/read-only access/migration, locks, temperature transitions and
failed delivery, health fields/grading/heartbeat, literal argv handling, large
outputs and descendant termination, updater outcomes/restarts/dry runs, exact
command parsing, unauthorized messages, durable offsets, Unicode chunking,
intercepted HTTP, project confinement, agent defaults/trust prompts, plist
rendering, dry-run effects and installer reruns. Tests use isolated temporary
state, injected process runners or intercepted requests; they do not contact
Telegram, start real agent sessions, update tools or change the host's services.

## Compatibility differences, limitations, and rollout

The existing functionality remains represented by the command/job inventory
above, with these explicit behavior changes:

- Telegram credentials must move to dotsecenv. Plaintext files, shell
  expressions and exported values are no longer accepted as credential sources.
- Telegram health reports use native tables. The local CLI prints plain text.
- Missing graded telemetry produces warnings/errors rather than zero readings
  or implied health. Invalid configuration and invalid history counts fail.
- Bot polling uses shorter bounded requests and acknowledges command completion
  before final delivery. Reply failure no longer replays completed commands,
  but crash-safe exactly-once side effects are not guaranteed.
- Updater process failures propagate to CLI exit status. Restart/version-check
  failures are visible; an installation never silently replaces a regular
  executable file.
- The CLI accepts its documented updater flags; it does not expose the old
  script's arbitrary topgrade argument forwarding. Set persistent topgrade
  behavior in its TOML/configured tool list.

Swift does not remove the temperature reader's private IOHID API dependency or
macOS tool-output/version dependencies. Linux tests and macOS compilation do
not establish correct sensor readings, service installation, sudo behavior,
real package updates or live agent/Telegram operation. No hardware or live
service result is claimed from the local portable suite.

Before rollout on the always-on Mac:

1. Run `make ci`, inspect `make temps`, and compare a silent health check with
   macOS tools on the target hardware.
2. Back up config/data, store Telegram values in dotsecenv, configure paths and
   unattended GPG access, then run `make credentials-check`. Remove obsolete
   plaintext copies after verifying migration.
3. Review `make install-dry-run`; run `make install` interactively and inspect all
   five jobs using `launchctl print gui/$(id -u)/<label>`.
4. Run `make healthcheck ARGS=--no-notify` and
   `make update ARGS="--dry-run --no-notify"`; inspect history and logs, and
   confirm no restart/self-update occurs during the update dry run.
5. Test session lifecycle with stub agents on a private tmux server before
   exercising real agents. Validate authorized Telegram replies, notification
   delivery, periodic scheduling and recovery on the target Mac.

Rollback requires stopping the new jobs and reinstalling a known-good previous
revision; retain the config/data backup and inspect any local file formats before
restoring. The app goes back by itself after a failed self-update; a checkout does
not. No autonomous login/trust acceptance, background
macOS OS updates, or new web-access surface is introduced.
