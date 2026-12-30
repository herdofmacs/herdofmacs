# Unreleased

Change the settings on every Mac before you update it. Version 0.5.0 ignores `role`, so both
versions work while a file holds the old lines and the new one.

## herdofmacs-config-renamed-1

`telegram.role` in `config.yaml` replaces `telegram.commands` and `telegram.other_macs`, which
0.5.0 introduced. The old settings are now ignored without a message:

| Old setting | What it does from this release on | Replace it with |
|---|---|---|
| `other_macs: true` | Nothing. The Mac stops passing commands to your other Macs | `role: gateway` |
| `commands: main-mac` | Nothing. The Mac reads the bot's messages itself, and takes commands meant for other Macs | `role: client` |
| `commands: none` | Nothing. The next `herd install` installs the bot, which takes commands meant for other Macs | `role: notifier` |
| `commands: telegram`, `other_macs: false` | Nothing, as before | Nothing. Delete the line |

### Where

`~/.config/herdofmacs/config.yaml` on each Mac, or `config.yaml` in `HERDOFMACS_CONFIG_DIR`. No
other person or program reads it, unless a dotfiles repository generates it. Then change it there.

### Detect

```shell
grep -nE '^[^#]*(commands|other_macs):' ~/.config/herdofmacs/config.yaml
```

### Change

1. Under `telegram:`, add the `role` line from the table. A Mac that works alone needs none.
2. Update `herd` on that Mac.
3. Delete the `commands` and `other_macs` lines.
4. Run `herd install`.

Only one Mac may have `role: gateway`. If it also had `commands: telegram`, `gateway` replaces both.

### Verify

The search under `Detect` finds nothing. On the gateway, `herd list-machines` lists each client as
connected within a few minutes.
