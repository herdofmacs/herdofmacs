# Unreleased

## herdofmacs-job-names-1

`herd healthcheck`, `herd compact`, `herd tempwatch`, `herd bot` and `herd update` no longer work without `run`.
They end with `Unknown command`. The `herd-<job>` links, such as `herd-update`, still work.

### Where

- Your own scripts, aliases and scheduled jobs.
- The weekly update job of a Mac that comes from 0.11.0 or earlier. The menu bar app renews it after the update.
  Without that app the job fails, and the Mac stops updating itself.

### Detect

This prints `"run","update"` at the end when the update job is ready:

```shell
plutil -extract ProgramArguments json -o - ~/Library/LaunchAgents/com.herdofmacs.update.plist
```

Add the folders that hold your own scripts:

```shell
grep -rnE 'herd (healthcheck|compact|tempwatch|bot|update)' ~/.zshrc ~/.bashrc ~/.config ~/.local/bin 2>/dev/null
```

### Change

1. On a Mac where the update job lacks `run`, open the menu bar app for a few minutes, or run `herd install`.
2. Put `run` before the job's name: `herd run update` instead of `herd update`.

### Verify

- The first command under `Detect` prints `"run","update"` at the end.
- The second one finds nothing.
