# Unreleased

## herdofmacs-clients-1

A Mac in the Telegram chat is now called a client, as in `telegram.role: client`. A machine is another computer
that you reach over SSH.

| Before | From this release on |
|---|---|
| `/list_machines`, `herd list machines` | `/list_clients`, `herd list clients` |
| `/remove_machine`, `herd remove machine` | `/remove_client`, `herd remove client` |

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
