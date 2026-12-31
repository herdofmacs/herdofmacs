# Swift migration assessment

[Design 001: Swift CLI and macOS automation](design/001-swift-cli.md) is the
complete reference for the implemented architecture and existing functionality.
This assessment summarizes the migration decision and rollout considerations.

The herdofmacs Swift package runs the bot and updater. It parses configuration,
persists state, sends HTTP requests and runs external commands. The shell
entry points contain only build bootstrapping and compatibility forwarding.
A small C adapter handles POSIX process groups and timeout cleanup.

## What moved and what should remain external

| Area | Implementation | Reason |
|---|---|---|
| Temperature sensors | Native IOKit with Codable JSON | Already required a Swift helper; now shared directly by both jobs |
| Temperature alerts | Swift state machine, atomic state files, SQLite | Test thresholds, recovery and retry behavior without hardware |
| Health checks | Swift collection, parsing, grading and reporting | Preserve historical columns and thresholds; missing data is explicit |
| Configuration | Typed Swift settings through pinned Yams | Keep YAML compatibility without maintaining a partial YAML parser |
| SQLite | C SQLite API with prepared statements | Remove CLI quoting, subprocesses and JSON round trips |
| Credential access | dotsecenv CLI, bounded memory-only Swift/C capture | Keep encryption, identities and access policy in dotsecenv; avoid plaintext files and shell exports |
| Telegram | URLSession, JSON encoding, authorized dispatch and offsets | Remove curl/jq pipelines; test transport errors and authorization |
| Bot command/session management | Swift validation and routing | Keep exact command matching, path confinement, defaults and session limits |
| Updates | Swift orchestration, log parsing, persistence and restarts | Keep topgrade's package-manager knowledge while testing our own policy |
| Installation | Swift filesystem operations and plist serialization | Preserve existing paths, migrations, schedules and dry runs |
| Package upgrades | topgrade and configured package managers | Reimplementing Homebrew/mise/rustup adds maintenance without product value |
| macOS service/privilege management | launchctl, sudo and pmset | These are the supported system administration boundaries |
| Power, CPU, memory and disk collection | powermetrics, top, sysctl, vm_stat, diskutil, optional smartctl | Retain known measurement semantics; use diskutil's structured plist output |
| Agent sessions | tmux and the Claude/Codex CLIs | Preserve each agent's supported remote-control and permission behavior |

This is a full migration of application behavior, not elimination of every
external executable. The runtime no longer needs yq, jq, curl, the SQLite
CLI, Perl or GNU timeout. It needs dotsecenv/GnuPG for Telegram credentials,
the macOS system tools and topgrade;
tmux and the coding agents are needed only for their session commands.

Direct Mach APIs could later replace top/vm_stat/sysctl, and SystemConfiguration
could replace ifconfig. That should be a separate, measured change: CPU
sampling windows, page sizes, OS-version differences and output meaning
need comparison on actual Macs. Likewise, the temperature reader still uses
Apple's private IOHID API; Swift does not remove its OS compatibility risk.

## Compatibility and deliberate changes

The config file, environment path overrides, database tables, state files,
schedules and command names remain. The later rename from macvitals is covered in
the [README](../README.md#existing-macvitals-installations).
No history is reset. Existing `scripts/*.sh` links continue forwarding after
`make build`; `make install` rewrites launchd jobs to invoke the native CLI.
The checkout is retained because the installer/updater use its templates,
example YAML and topgrade configuration. Copying just the binary elsewhere
requires HERDOFMACS_DIR to identify those resources.

- Telegram values live in dotsecenv, read with `--no-pinentry` into bounded
  memory buffers. YAML holds key references and explicit config/GPG paths.
  Plaintext files and exported-value fallbacks are removed. The installer
  validates access before any mutation and never initializes keys/vaults.
  `make credentials-check` reports readiness without printing values.
  GPG cache expiry or a reboot can block unattended reads. The operator
  controls key availability. After rotation, [send the bot
  `SIGHUP`](../README.md#gpg-availability-and-rotation) to reload both secrets.
- Telegram health reports use native tables. Local reports use plain text.
- Missing sensors/telemetry cause errors or DEGRADED status instead of zero
  temperatures or implied health. Invalid configuration fails visibly.
- The updater returns nonzero on failures/timeouts, records outcomes even when
  process startup fails, uses locks, and kills the timed-out process group.
  Failed restart version checks are reported instead of silently comparing
  two failed checks as equal. Self-update requires a clean default branch.
- Failed Telegram replies do not replay completed commands. As with the shell
  version, a process crash between a side effect and offset persistence can
  still repeat a command. This is not an exactly-once delivery system.
- Secrets are required for installation preflight, notified jobs and the
  live bot. Health `--no-notify` does not advance its heartbeat timestamp.
  Tempwatch `--no-notify` still advances its monitoring state, as the old
  SKIP_TELEGRAM behavior did.

## Validation and rollout

`make ci` runs ShellCheck on the small wrappers, Swift tests, a release
build and credential-free CLI smoke checks. Tests cover SQLite migration,
SQL binding, YAML defaults, dotsecenv lookup/redaction and GPG locking, temperature state/retries,
health grading/heartbeat, process argument boundaries and descendant
termination, updater outcomes/restarts, authorization/offset handling,
HTTP/chunking, project confinement, agent command construction and plist
rendering. Tests use temporary state, injected tools or intercepted HTTP.
Linux CI also tests real dotsecenv v0.11.1 with a disposable encrypted vault and
passphrase-protected GPG key; set HERDOFMACS_TEST_DOTSECENV locally to opt in.

The GitHub Actions workflow runs Linux and macOS jobs and an arm64 macOS
build. Adding the workflow does not establish a successful remote run.
The current cloud machine is Linux, so local results cannot certify IOKit,
launchd or sensor readings. Before using the new jobs on the always-on Mac:

1. Run `make ci` and `make temps` on the Mac; confirm plausible nonzero die
   temperatures and compare health readings with the system tools.
2. Back up `~/.config/herdofmacs` and `~/.local/share/herdofmacs` as usual before
   a monitoring upgrade. Store Telegram values in dotsecenv, configure unattended
   GPG access, and run `make credentials-check`; remove obsolete plaintext copies
   after verification. See [Telegram setup](../README.md#setup).
3. Review `make install-dry-run`, then run `make install` interactively.
   Confirm all five jobs with `launchctl print gui/$(id -u)/<label>`.
4. Run `make healthcheck ARGS=--no-notify` and
   `make update ARGS="--dry-run --no-notify"`. Check the database/logs;
   the update dry run must not restart jobs or pull commits.
5. Exercise /read_status, /read_history, /list_outdated and a stub-agent session on an
   isolated tmux server; then validate authorized Telegram delivery and
   normal scheduling. Do not infer successful alerts from a running PID.

Live Telegram, actual package upgrades, privilege changes and agent sessions
are deliberately absent from CI. No new daemon, web service or credentials
are required to build and test the package.
