# Unreleased

## herdofmacs-log-extension-1

The log is now `~/.local/state/herdofmacs/herdofmacs.log`. In 0.15.1 its name ended in `.jsonl`. Each line is still one
JSON object, and `herd get logs` still shows the old lines.

### Where

- Scripts and log viewers that read `herdofmacs.jsonl`.

### Detect

Add the folders that hold your own scripts:

```shell
grep -rnI 'herdofmacs\.jsonl' ~/.zshrc ~/.bashrc ~/.config ~/.local/bin 2>/dev/null
```

### Change

Use `herd get logs`, or read `~/.local/state/herdofmacs/herdofmacs.log`.

### Verify

- `tail -n 5 ~/.local/state/herdofmacs/herdofmacs.log | jq .` prints the last runs.
- The command under `Detect` finds nothing.
