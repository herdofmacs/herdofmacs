# herdofmacs agent instructions

Instructions for coding agents working in this repo. `CLAUDE.md` only
imports this file (`@AGENTS.md`), so Claude Code and Codex read the same
text: edit this file, not `CLAUDE.md`.

Monitoring, alerting, updates and Telegram-controlled agent sessions for an
Apple Silicon Mac. Application behavior lives in the Swift package; the
shell files only bootstrap builds or forward old entry points.

## Development

- Swift 5.9+, macOS 13+; run `make ci` before committing.
- `make build` produces `bin/herd` and the `apple-temps` alias. `HERD_VERSION` sets what
  `herd version` prints: the release in the app, `git describe` in a checkout.
- `make app VERSION=x.y.z` builds an unsigned `dist/HerdOfMacs.app`. `Paths.app` is
  set when `herd` runs from it, and `Contents/Resources` replaces the checkout.
- `Sources/HerdOfMacs` holds only the menu bar item and its window. Measuring, state and
  updates live in the core behind `Monitor`, the only type the app uses. It is shared
  through `package` access.
- `make test` runs XCTest with temporary directories, fake process runners,
  and intercepted HTTP. Never use real Telegram credentials, install jobs,
  update tools or start real agent sessions in tests.
- Linux can compile and exercise the portable core. The macOS CI job also
  compiles arm64 sensor code. Hardware validation still needs Apple Silicon.
- `make linux VERSION=x.y.z` packs `herd` for Linux, where it runs sessions and the SSH commands only.
  `linux.yml` builds it on Debian 12, the oldest supported, and `scripts/check-linux.sh` runs it on plain Debian.
  `scripts/check-linux-machines.sh` then adds, reboots and removes that container as a machine, over its own `sshd`.
  `Command.linux` names the commands that work there; help and completions on Linux show no others.
  `lib/herdofmacs` in the archive replaces the checkout. A file added to the archive also goes in `Installer.uninstall`.
- `Sources/HerdOfMacsCore/Application.swift` owns CLI dispatch;
  `BotCommand.all` and `CommandDispatcher` own all bot and local commands.
  Keep the menu, dispatcher, README and tests consistent.
- Every command is a verb and a noun, and only `completions`, `version` and `help` are no verbs. `Command.all` in
  `Commands.swift` is the CLI's table: help, argument checks and shell completions come from it.
  Telegram uses the same names and options with `_` for the space, and leaves `get` out: `/status` is `herd get status`. A command that only one side
  has goes on the exceptions list, with its reason, in
  `testTelegramAndTheCLIHaveTheSameCommands` and in the README. Offer inline buttons for every value a
  Telegram user must choose. Incomplete commands print help and never run.
- The launchd jobs run `herd run <job>`, and so do the `herd-<job>` links. `install --from-update` never
  rewrites the update job. The menu bar app does that afterwards, once no update runs (`UpdateFollower`).
  So before you remove a command that a job runs, ship a release that stops using it.
- `Sources/CProcess` is a small C adapter for process groups, timeout cleanup, power
  events and SMC temperatures; keep application logic in Swift. Do not add shell pipelines.

## GitHub Actions runner guidance

- When GitHub has no free Mac, run `make ci-local` on a pushed branch with an open pull request.
  It runs the macOS job on this Mac and adds the label `ci-passed-locally`, and GitHub then runs
  only Linux for that commit. Never add the label by hand. A later push runs macOS again.
  Before you tag a release, wait until GitHub's own macOS job has passed on that commit of `main`. This Mac can have a
  newer Xcode, which accepts code that GitHub's rejects: that stopped 0.15.0.
- Use `macos-latest` for this repository's macOS CI so it follows GitHub's
  latest stable hosted image. Keep the explicit arm64 sensor build.
- Verified 2026-11-15 against GitHub's [hosted-runner documentation](https://docs.github.com/en/actions/reference/runners/github-hosted-runners)
  ([official source](https://github.com/github/docs/blob/main/data/reusables/actions/supported-github-runners.md))
  and [runner image catalog](https://github.com/actions/runner-images#available-images):
  `macos-latest` currently maps to macOS 26 arm64; `macos-26` is the explicit
  version label. `macos-15` is supported but is not the latest image.
- All GitHub Actions macOS 14 images retired on 2026-11-02. The later
  Azure DevOps Intel extension does not apply to GitHub Actions; see the
  [retirement announcement](https://github.com/actions/runner-images/issues/15226).
  This repository's old job failed before any steps with
  `The configuration 'macos-14-arm64-us-xl' is not supported`.
- Recheck those live sources when changing runner labels. `-latest` means the
  latest stable GitHub image, not necessarily the newest vendor OS or preview
  toolchain. Alias migrations can be gradual; inspect the run's recorded OS,
  architecture, Xcode and image version before claiming what actually ran.

## Configuration and state

- User settings: `~/.config/herdofmacs/config.yaml`, parsed with Yams into
  validated typed settings. Machine-specific choices stay out of source.
- Secrets: dotsecenv (tested with v0.11.1), read directly with `--no-pinentry`.
  Only `herd unlock credentials` and saving a restart password allow pinentry.
  Never tell a user to run `dotsecenv` to unlock a key: a relative vault path in its config depends on the
  current folder, so it can unlock another key. Show `Credentials.unlockCommand`.
  YAML holds references/paths only. No plaintext-file or exported-value fallback.
  Exception: `ntfy.topic` sits in config.yaml by choice; treat it as a secret.
  Never print values, log Telegram or ntfy URLs, persist decrypted output, or commit it.
  `SecretProcess` captures bounded stdout in memory and discards stderr; never
  use the file-backed `ProcessRunner` for credential reads. Keep GPG passphrases
  and key/cache policy outside herdofmacs. `make credentials-check` prints no values.
  Optional real-vault tests use HERDOFMACS_TEST_DOTSECENV and a disposable keyring;
  their synthetic fixture passphrase is never a production default.
  `herd reboot machine` without a saved reference reads its password from a hidden
  terminal prompt into memory; unattended calls fail before SSH.
- Paths support HERDOFMACS_DIR, HERDOFMACS_CONFIG_DIR and HERDOFMACS_DATA_DIR.
- Data: `~/.local/share/herdofmacs/`, including herdofmacs.db, update logs,
  bot_offset, session_names, session_hosts, link_offset, last_poll, telegram_topic, tailnet_outage, link_problem, last_boot, last_notification, busy_alert, last_ntfy_push and the legacy three-field tempwatch_state.
- SQLite uses bound parameters, busy timeouts and idempotent schema
  migration. The previous version must still read the database, because a failed
  self-update goes back to it: only add tables or nullable columns. Preserve health_checks, sensors, sensor_readings, temp_spikes, update_runs and metric_minutes schemas.
  Bot queries open the database read-only. Reports round temperatures down
  to whole degrees and show core counts and total RAM as integers. Render
  other measurements with two decimals.
- `Sensors.swift` guesses what each temperature sensor measures, per chip generation. Keep guesses out of the
  database, and never alert on a sensor without a known part.
- A health problem is one line: `Name · value · normal: range`. The name before the first
  ` · ` must stay the same between checks, because reports use it to tell how long the
  problem has lasted. Menu bar, alerts and reports all show the stored `issues`.
- While the GPG key is locked, `Telegram.notifier` returns an `OutboxMessenger`, and the running bot sends what it saved.
  So a job must never read the secrets only to decide whether to do its work. Only `SecretFailure.isLocked` may wait or save; other failures still fail.
- Keep file writes atomic and jobs mutually exclusive with JobLock.
- Every job and the menu bar app log to `JobLog.file` in the XDG state folder, JSON lines with the UTC time first, then the level (`LogLevel`). A run writes one line with its result
  (`logResult`), and more only for failures. Use `log(_:error:)` with fields, never `print` or `NSLog`, in code that they run.
  `HERDOFMACS_LOG_JOB` turns this on; `ProcessRunner` removes it, because callers read a child `herd`'s text.
  The health check moves the log to `logs` in the data folder (`LogRotation`). Never log to /tmp: other accounts can read it, and macOS deletes files there after three days.
  `LogRotation.old` is the log's place until 0.14.0. Keep it while an update job from then can still run.
  A process that runs for long must call `LogRotation.follow`, or it goes on writing to the moved file.

## External commands and installation

- ProcessRunner passes argument arrays; never interpolate user input into
  shell command text. Only explicitly configured update.restart command
  and check strings use `/bin/bash -c`, preserving the user's existing API.
  `herd add machine` sends a fixed `/bin/sh` script with a validated
  public-key argument. It uses only tools that macOS and Debian ship; on macOS
  its `lockf` lock must remain compatible with `JobLock`.
- Child jobs run noninteractively with a timeout and isolated process group;
  timeout/cancellation must terminate descendants. Interactive installer sudo
  keeps the foreground terminal group. launchd operations use sudo -n.
- Every error a user can see, logs included, says why it failed and which command to run next. Pass on another
  `herd`'s own error with `Updater.reason`. Never write "see the log" without the reason and the path.
- Say "update", never "upgrade", in messages, docs and names. "Upgrade" stays only in other tools' commands
  and output, such as `brew upgrade`, and in the `upgraded` column, which the previous version still reads.
- `herd run update` uses topgrade. Do not reimplement package managers.
  Keep system, pip3 and tailscale (sudo without a TTY) disabled in
  topgrade.toml, and assume_yes on so manual runs pass --yes like the
  updater. Dry runs must not restart jobs or self-update. Persist failures
  and return nonzero status.
- Homebrew dependencies are listed in `Brewfile` and installed by `make deps`
  (`brew trust` first for non-official tap formulae or casks).
- `Installer` owns dependency checks, migrations, links, sudoers and plists.
  Dry runs must not mutate user configuration, system settings or services.
  Never stop a running updater during self-installation.
- `UpdateWatch.swift` runs in the old version and checks the new one. Keep what it reads
  stable across releases: the output of `herd version`, `install --from-update`, the job
  labels and the `bot_ready` format. A change there makes every update go back.
  Print anything new in `herd version` only to a terminal. `UpdateFollower.swift` does the same check
  from the menu bar app after a manual `brew upgrade`.
- A `v*` tag in `herdofmacs/herdofmacs` runs `release.yml`: test and build, then
  sign and publish with the Linux archive, then update the cask in `herdofmacs/homebrew-tap`. Only the last two jobs use
  the `release` environment; never run package code there. That environment and the
  tap are managed in `herdofmacs/iac`.
- A breaking change follows the releasetools conventions: `!` in the pull request title, a
  `BREAKING CHANGE:` footer that says what to do instead, and an entry in
  `.releasetools/mind-the-diff/unreleased.md`. Before tagging, rename that file to
  `<version>.md`, set its title, and increment the minor version.
- `VERSION` holds the last released version, for the releasetools tools. Set it to
  the new version in the pull request that prepares a release, before tagging. `release.yml`
  fails when it differs from the tag.
- Every release updates the website, `herdofmacs/website`. Nothing in `release.yml` does it, so do it with the pull
  request that prepares the release, before tagging:
  1. List what ships: `git fetch --tags`, then `git log "v$(git show origin/main:VERSION)..origin/main" --oneline`.
  2. Read each of those pull requests, and compare it with `src/content/docs/guide.mdx` and `index.mdx` on the
     website's `origin/main`. Search them for every command, option, setting and path that changed or went away.
  3. Add `## <version>` at the top of `src/content/docs/changelog.md`: what a user can now do, and for a breaking change
     a caution that links to `.releasetools/mind-the-diff/<version>.md`. Leave out commits that no user notices.
  4. Open it as one pull request there, link it from the release's, and merge it without waiting for the release.
     Cloudflare Pages publishes each push to `main`. Then check https://herdofmacs.dev/changelog/ for the version.
  A release is not done until the site shows it.
- Sign `herd` with the app's identifier, `com.herdofmacs.app`. Never list the launchd
  jobs under the cask's `uninstall`: Homebrew runs it on updates, which would stop
  the update job midway.
- launchd labels are com.herdofmacs.<job>. Plist ProgramArguments
  invoke `herd` directly. Preserve schedules, log paths and bot KeepAlive.
- Bootstrap and forwarding shell scripts must stay compatible with Bash 3.2
  and pass ShellCheck. Keep them free of application logic.

## Telegram and sessions

- Only dispatch messages from TELEGRAM_CHAT_ID that start with `/`; never answer
  anything else. Normalize the exact command word, including case, hyphens and
  @bot suffixes; validate argument counts.
- Persist completion offsets before delivering replies so failed delivery
  cannot replay completed admin commands. There is still a crash window
  between an external side effect and its offset commit; no exactly-once claim.
- Only one Mac polls a bot: the one with `telegram.role: gateway`, or a single Mac without a role.
  A `client` receives its commands over `Link` (TCP 47600, TLS with a key derived from the token) and sends to
  Telegram itself. Keep both checks: the shared key, and `Tailnet.owned` for the caller.
  The link carries bot commands only, and a Mac gets none until the owner allows it.
  `LockedPing` (TCP 47601) has only the second check, because a Mac with a locked GPG key has no shared key. It accepts
  allowed Macs only, and may never carry a command, token or topic.
- In the main chat of several Macs, `Machines.everywhere` commands go to every connected Mac and
  `Machines.targeted` ones ask for a Mac. A new command that changes something belongs in `targeted`.
- Commands expire after 1 hour (`BotLoop.commandLifetime`), on every Mac.
- Run `tailscale up` without options: any option fails when the user has other settings.
- Put a Mac's name in bold with `BotReply(naming:)`. Send other text plain, split
  within Telegram's UTF-16 limit. SKIP_TELEGRAM=1 prints job messages; the live bot
  refuses that setting.
- Phone-started sessions are a core feature: the bot starts, lists and ends
  them, and the agents' own apps control them. The bot and the CLI share the
  user's default tmux server; do not give the bot its own.
- Never offer Mac restarts in Telegram. A Mac stopped at the FileVault screen
  runs no bot, and unlocking it needs a computer.
- Validate session names, resolve case-insensitive owner/repo paths and reject
  traversal/symlink escapes. Preserve shared Claude/Codex session limits.
- Claude runs `claude [--worktree name] --name name --rc name`. Codex sessions
  require a running app-server with Remote Control connected.
  Use `--remote unix://<socket-path>` for the verified socket, except with
  `--worktree`: Codex refuses both together, and uses the same server without
  `--remote`. Leave the
  daemon lifecycle to Codex. With `remote_control.enabled: false`, refuse
  new sessions. Never send Codex pairing codes to Telegram.
- Claude and Codex show the session's plain name; its tmux session is `<name>-<agent>`.
  `@rc_agent` marks herd's tmux sessions; never list or end one without it.
  `connect session`'s picker is the exception: it lists every tmux session on the other
  machine, herd's first.
- `RemoteSessions` reaches another machine with `ssh` only: `BatchMode=yes`, `--` before
  the host, and every word through `RemoteSessions.word`, because SSH joins them into shell
  text. Attaching needs only tmux there. Only exit status 255 is retried, and only after
  the host answered once. Never create a session on attach, and never pass `tmux -D`.
  Starting uses the host's own `herd new-session`, spelled so because older versions know it; without it, a plain tmux session with
  no trust check, limit or worktree. Keep the remote commands valid in zsh, bash and fish.
- Codex lists a conversation only after a message or a goal. Set a paused goal and
  clear it. Never send a message or start a turn for the user.
- Start tmux with `disclaim: true`, so agents never get the app's macOS permissions.
  It must fail when macOS lacks the call; never fall back to a normal start. Test App
  Management only through `AppManagement.check()`, because a direct test answers for
  the terminal that started `herd`. `AppManagement.blocksUpdate()` is the exception: an
  update inherits the access of the SSH session or terminal that started it.
- Never add permission/approval bypass flags or accept trust/login prompts
  automatically. Worktree policy comes from remote_control settings.
- Telegram starts sessions only in folders the agent already trusts (read from
  `~/.claude.json` / `~/.codex/config.toml`, exact folder match); offer and
  list only those. `herd new session` accepts any directory and leaves an
  untrusted one waiting at the agent's prompt, for the user to attach and answer;
  its picker offers only trusted folders. A Telegram session command without a folder replies with inline
  buttons whose data is the command line (64-byte Telegram limit); taps go
  through the same chat check and validation as typed commands.
- Tests can override HERDOFMACS_CLAUDE_BIN, HERDOFMACS_CODEX_BIN and
  HERDOFMACS_RC_STARTUP_WAIT. If testing real tmux mechanics, use a private
  TMUX_TMPDIR and stub agents; never touch existing sessions.
- Use exact tmux targets: =name for sessions, =name: for pane/option commands.
- `/status` reports agent sign-ins (`SignIns`): `claude auth status --json/--text`,
  `codex login status` and dates from Codex's auth.json. Output only dates and
  the login method; never tokens, emails, account IDs or masked API keys.
