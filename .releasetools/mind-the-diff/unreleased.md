# Unreleased

## herdofmacs-verb-commands-7

Every command starts with a verb, in the terminal and in Telegram. The old names no longer exist.

| Before | From this release on |
|---|---|
| `herd status`, `vitals`, `history`, `cpu`, `load`, `memory`, `swap`, `thermals`, `temps`, `update-log` | `herd read <name>` |
| `/status`, `/vitals`, `/history`, `/cpu`, `/load`, `/memory`, `/swap`, `/thermals`, `/update_log` | `/read_<name>` |
| `herd outdated`, `/outdated` | `herd list outdated`, `/list_outdated` |
| `/update` | `/run_update` |
| `/new_session_claude`, `/new_session_codex` | `/new_session`, then tap the agent, or `/new_session --agent claude` |
| `herd new-session --agent claude <directory> <name>`, `/new_session_claude <folder> <name>` | `--name <name>` instead of the second word |
| `herd attach-session --machine <host> [name]` | `herd connect session --machine <host> [name]` |
| `herd config check`, `herd credentials check`, `herd permissions` | `herd check config`, `herd check credentials`, `herd check permissions` |
| `herd config repair` | `herd repair config` |
| `herd reboot setup <user@host>` | `herd add machine <user@host> --rebootable` |
| `herd reboot --machine <host>` | `herd reboot machine <host>` |
| `herd reboot` | `herd reboot machine` |
| `herd command <name>` | `herd run command <name>`, with the new name |

These still work: `herd healthcheck`, `compact`, `tempwatch`, `bot` and `update`, because the background
jobs use them, and `herd list-sessions`, `list-directories`, `list-machines`, `kill-session`, `remove-machine`
and `new-session`, because a hyphen can replace the space.

### Where

- Scripts, cron jobs, launchd jobs and status bar tools that run `herd`.
- `update.restart` entries in `~/.config/herdofmacs/config.yaml` that run `herd`.
- Several Macs with one bot: a Mac with the new version sends the new names, and a Mac with the old version
  does not know them.
- `herd new session --machine <host> --name <name>`: both Macs need this version.

### Detect

Add the folders that hold your own scripts:

```shell
grep -rnIE 'herd (status|vitals|history|cpu|load|memory|swap|thermals|temps|update-log|outdated|attach-session|config|credentials|permissions|command|reboot( |$)|new-session)' ~/.zshrc ~/.bashrc ~/.bash_profile ~/.config ~/.local/bin ~/Library/LaunchAgents 2>/dev/null
```

### Change

1. Replace each name with the one from the table.
2. Update every Mac. If the gateway has the new version first, open the topic of each other Mac and send
   `/update`, the old name.

### Verify

- `herd read status` prints the report.
- `herd list` explains the list commands.
- `/read_status` in the main chat answers for every connected Mac.

## herdofmacs-tailscale-setting

`herd` no longer turns Tailscale back on by default. In 0.9.0, a gateway or client did this once an hour.

### Where

Each Mac with `telegram.role: gateway` or `client`.

### Detect

```shell
grep -A2 '^tailscale:' ~/.config/herdofmacs/config.yaml
```

No `auto_restart: true` means that `herd` leaves Tailscale off.

### Change

To keep the repair, click **Tailscale Off** in the menu bar window of each Mac, so that it says
**Tailscale On**. Or add this to `config.yaml`:

```yaml
tailscale:
  auto_restart: true
```

### Verify

Quit Tailscale. Its app opens again within about a minute.
