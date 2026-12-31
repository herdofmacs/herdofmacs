# Unreleased

## herdofmacs-jsonl-log-1

All background jobs and the menu bar app log to `/tmp/herdofmacs.jsonl`, one JSON object a line. Nothing writes to
`/tmp/herdofmacs-<job>.log`, `/tmp/herdofmacs-<job>.err` or `/tmp/herdofmacs-update-app.log` anymore.

### Where

- Scripts and log viewers that read the old files.
- The update job: it moves to the new file when the menu bar app next starts. Without that app, it keeps its old
  files until `herd install` runs.

### Detect

Add the folders that hold your own scripts:

```shell
grep -rnIE '/tmp/herdofmacs-[a-z-]+\.(log|err)' ~/.zshrc ~/.bashrc ~/.config ~/.local/bin ~/Library/LaunchAgents 2>/dev/null
```

### Change

1. On a Mac where the menu bar app does not run, run `herd install` once.
2. Read `/tmp/herdofmacs.jsonl` instead, and select a job with `jq -c 'select(.job == "bot")'`.

### Verify

- `tail -n 5 /tmp/herdofmacs.jsonl | jq .` prints the last runs.
- The command under `Detect` finds nothing.
