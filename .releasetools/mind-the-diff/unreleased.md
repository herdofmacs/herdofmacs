# Unreleased

## herdofmacs-detail-thermal-renamed-6

Two commands have new names, in Telegram and in the terminal. The old names no longer work.

| 0.7.0 | From this release on |
|---|---|
| `/detail`, `herd detail` | `/vitals`, `herd vitals` |
| `/thermal`, `herd thermal` | `/thermals`, `herd thermals` |

### Where

Scripts, cron jobs and status bar tools that run `herd detail` or `herd thermal`.

### Detect

Add the folders that hold your own scripts:

```shell
grep -rnIE 'herd (command )?(detail|thermal)([^a-z]|$)' ~/.zshrc ~/.bashrc ~/.bash_profile ~/.config ~/.local/bin 2>/dev/null
```

### Change

Replace `detail` with `vitals`, and `thermal` with `thermals`. `vitals` also prints the version of
`herd` as its last line.

### Verify

`herd vitals` and `herd thermals` print their reports.
