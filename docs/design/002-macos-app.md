# 002: Signed macOS app, permissions and menu bar window

- **Status:** Approved.
- **Date:** 2026-12-29
- **Related:** [design 001](001-swift-cli.md)

## Goal

Install herdofmacs with Homebrew, keep its macOS permissions across updates, and
show the Mac's health in the menu bar. Starting Claude and Codex sessions from a
phone keeps working as it does today.

## Decisions

| Topic | Decision |
|---|---|
| Signing | Developer ID certificate, notarized by Apple |
| Permissions | App Management only. No Full Disk Access |
| Agent sessions | Run the `claude` and `codex` command-line programs, never the desktop apps. They start without the app's permissions |
| tmux | One default server, shared by the bot and the CLI |
| Source and releases | Public repository `herdofmacs/herdofmacs`, starting from one squashed commit |
| Homebrew cask | Public repository `herdofmacs/homebrew-tap` |
| Release secrets | GitHub environment `release`, readable only by `v*` tags |
| Cask updates | A GitHub App installed only on the tap, with write access to contents. No personal token |
| Infrastructure | OpenTofu in the private repository `herdofmacs/iac`, using the modules in `releasetools/terraform-modules` |
| Commands | The cask links both `herd` and `herdofmacs` to the same program |
| App updates | Homebrew does the upgrade. The app only checks and offers it |
| Where it shows | Menu bar only. No Dock icon |
| Icons | One cartoon apple in the menu bar, three as the app icon. No bite mark, so they do not resemble Apple's logo |

Alternatives considered:

- **Sparkle for updates:** adds a framework to embed and sign, a second signing key
  and an update feed. Homebrew is already required and already upgrades casks weekly.
- **Permissions for the update job only:** needs a second copy of `herd` outside the app.
- **Full Disk Access:** covers App Management too, but also opens Mail, Messages and
  Safari data to every install script the updater runs.

## Part 1: app and release

`make app VERSION=x.y.z` assembles the bundle on macOS:

```text
HerdOfMacs.app/Contents/
  MacOS/HerdOfMacs      menu bar app
  Helpers/herd          the CLI, also run by every launchd job
  Resources/            config.example.yaml, topgrade.toml, launchd/, icons
```

- `Paths` uses `Contents/Resources` when `herd` runs inside a bundle. Today it
  stops with "Cannot locate the herdofmacs checkout".
- `herd install` points the launchd jobs at the program inside the app. It removes
  its own links from `~/.local/bin` when Homebrew provides the command.
- `make install` from a checkout keeps working for development.
  `update.self_update` applies only to a checkout.
- A tag `v*` runs the release workflow in the public repository. It tests, builds,
  signs `herd` and then the app, notarizes, staples, uploads the zip to the GitHub
  release and updates the cask.

### Release access

The private repository `herdofmacs/iac` holds the OpenTofu configuration, run by hand
with an owner's GitHub login:

- `github-repo` creates `herdofmacs/homebrew-tap`.
- Two provider resources create the `release` environment on
  `herdofmacs/herdofmacs` and limit it to `v*` tags. The module creates
  environments without that limit.
- `github-app` gives the App access to `homebrew-tap` and no other repository.

GitHub cannot create an App through its API, so the module's script does it with one
click in the browser. It runs with this project's own manifest: contents write and
metadata read. The module's default manifest also grants administration, secrets and
issues access, which a cask update does not need.

The script stores the App's key as an organization secret, which any workflow in the
organization's public repositories could read. It needs an option to store the key in
an environment instead.

| Name in the `release` environment | Kind |
|---|---|
| `APPLE_CERTIFICATE_P12_BASE64`, `APPLE_CERTIFICATE_PASSWORD` | Secret |
| `APPLE_API_KEY_P8_BASE64`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER_ID` | Secret |
| `GH_APP_PRIVATE_KEY` | Secret |
| `GH_APP_CLIENT_ID`, `APPLE_TEAM_ID` | Variable |

Only the signing job and the cask job use the environment. The cask job asks for a
token limited to `homebrew-tap` and contents write.

Before the first public commit: replace the real Tailscale hostname used as an
example in the README and tests, replace links to private repositories, and add a
license.

## Part 2: permissions

- `herd check permissions` checks App Management by writing and deleting a small file
  inside an installed app, as Homebrew does. If access is missing it opens the
  right page in System Settings. `herd install` runs the check in a terminal;
  `--dry-run` and `--from-update` skip it.
- Each update records the result. `/read_status` shows it as a row, without making the
  Mac's health degraded.
- The bot and the CLI start tmux with `responsibility_spawnattrs_setdisclaim`, so
  macOS treats the `claude` or `codex` program as responsible for itself. If macOS
  lacks that call, starting a session fails with an explanation.
- The desktop apps' permissions do not apply to these programs. Neither do the
  terminal's: `claude` typed in Terminal borrows Terminal's permissions, and the same
  program started by the bot does not. macOS shows any new request on the Mac's
  screen.
- A session joins a tmux server that is already running. Its permissions then
  follow how that server was started.

## Part 3: menu bar app

- The app is a menu bar item (`LSUIElement`), so it has no Dock icon and does not
  appear in the app switcher. It opens at login.
- Clicking the item opens a small window: CPU, memory, temperature and network
  for the last 60 minutes, then disk space, last update, bot status and the 5 hottest parts of the Mac.
- The item is a single-colour apple that follows the light or dark menu bar. Its
  face shows four states: all good, update ready (blue dot), trouble (orange or red dot) and
  jobs stopped (asleep).
- The window has a Quit command. Quitting stops the display and its sampling; the
  background jobs keep running.
- The app samples every 3 seconds on mains power, and every 30 seconds on battery or
  in Low Power Mode. It switches when the power source or mode changes.
- It writes one row a minute, with the mean and peak of each metric, to a new
  `metric_minutes` table. `herd run compact` deletes rows older than 7 days.
- Every hour, and when the window opens, it reads the latest GitHub release. "Update and restart" runs
  `brew upgrade --cask herdofmacs`, reopens the app and restarts the jobs. It waits
  for a running update to finish first. It changes nothing while the Telegram secrets are
  unreadable, because the new version's `herd install` would fail after Homebrew replaced the app.

## Tests

Tests use temporary directories and fake runners. They never sign, prompt, open
System Settings or install jobs. Three checks need a person and a real Mac:

1. App Management stays granted after upgrading from one signed release to the next.
2. macOS shows one HerdOfMacs entry for the app and its jobs.
3. An agent session started from Telegram does not have the app's permissions.

## Order

One pull request for each part, in the order above. Part 1 needs the signing secrets.
