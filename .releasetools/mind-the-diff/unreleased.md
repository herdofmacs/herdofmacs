# Unreleased

## herdofmacs-clients-1

A Mac in the Telegram chat is now called a client, as in `telegram.role: client`. A machine is another computer
that you reach over SSH.

| Before | From this release on |
|---|---|
| `/list_machines`, `herd list machines` | `/list_clients`, `herd list clients` |
| `/remove_machine`, `herd remove machine` | `/remove_client`, `herd remove client` |

`herd remove machine` still exists, but now takes this machine's SSH access to another one away. It fails for a Mac
that is only in the chat.

An open question whether a Mac may join still works: its **Allow** and **Refuse** buttons did not change.

### Where

- Commands that you type in Telegram, and the buttons of an old `/remove_machine` message.
- Your own scripts and aliases that run these commands.

### Detect

Add the folders that hold your own scripts:

```shell
grep -rnE '(list|remove)[ _-]machines?' ~/.zshrc ~/.bashrc ~/.config ~/.local/bin 2>/dev/null
```

### Change

Replace each name with the one from the table.

### Verify

The command under `Detect` finds only commands that are about SSH.

## herdofmacs-add-machine-1

`herd add machine` sets up rebooting without `--rebootable`, and asks nothing without `--interactive`.

| Before | From this release on |
|---|---|
| `herd add machine user@host --rebootable` in a terminal | `herd add machine --interactive` |
| `herd add machine user@host --rebootable <password-file` | `herd add machine user@host --filevault-password <password-file` |
| `herd add machine ... --password-secret name` | Without the option: `herd` names the secret. For a secret that exists: `--filevault-password-ref name` |
| `herd reboot machine host --password-secret name` | Save the name once: `herd add machine user@host --filevault-password-ref name` |

Machines that you added before keep working, with their key, their stored password and its name.

### Where

Your own scripts and aliases that run `herd add` or `herd reboot`.

### Detect

Add the folders that hold your own scripts:

```shell
grep -rnE 'herd.*--(rebootable|password-secret)' ~/.zshrc ~/.bashrc ~/.config ~/.local/bin 2>/dev/null
```

### Change

Replace each command with the one from the table.

### Verify

The command under `Detect` finds nothing.

## herdofmacs-command-names-1

The reports moved to `herd get`, and have short names in Telegram. Two more commands have a new place.

| Before | From this release on |
|---|---|
| `herd read status`, and every other `herd read` command | `herd get status`, with the same second word |
| `/read_status`, `/read_vitals`, `/read_history`, `/read_cpu`, `/read_load`, `/read_memory`, `/read_swap`, `/read_thermals`, `/read_update_log` | `/status`, `/vitals`, `/history`, `/cpu`, `/load`, `/memory`, `/swap`, `/thermals`, `/update_log` |
| `herd print completions zsh` | `herd completions zsh` |
| `herd repair config` | `herd check config --repair` |

An old name runs nothing and says what the new one is. `apple-temps` still works.

### Where

- Commands that you type in Telegram. Update all your Macs together: an older client does not know `/status`.
- The line in your shell's startup file that loads the completions, if you built `herd` from source. Homebrew's
  completions need no change.
- Your own scripts and aliases that run these commands.

### Detect

Add the folders that hold your own scripts:

```shell
grep -rnE 'herd(ofmacs)? (read|print|repair)|read_(status|vitals|history|cpu|load|memory|swap|thermals|update_log)' ~/.zshrc ~/.bashrc ~/.config ~/.local/bin 2>/dev/null
```

### Change

Replace each name with the one from the table.

### Verify

- The command under `Detect` finds nothing.
- `herd get status` prints the report, and `/status` in Telegram sends it.
