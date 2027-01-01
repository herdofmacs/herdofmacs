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
