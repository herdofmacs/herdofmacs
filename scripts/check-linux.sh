#!/usr/bin/env bash
# Unpack the Linux archive into an empty home folder and use it with a stub agent and a private tmux server.
set -euo pipefail
archive="$(realpath "$1")"
version="$2"
HOME="$(mktemp -d)"
TMUX_TMPDIR="$HOME"
export HOME TMUX_TMPDIR
export PATH="$HOME/.local/bin:/usr/bin:/bin" TERM=xterm HERDOFMACS_RC_STARTUP_WAIT=2
# TMUX would reach the caller's own tmux server, and the last two a real agent.
unset TMUX TMUX_PANE HERDOFMACS_DIR HERDOFMACS_CONFIG_DIR HERDOFMACS_DATA_DIR HERDOFMACS_CLAUDE_BIN HERDOFMACS_CODEX_BIN
trap 'tmux kill-server 2>/dev/null || true; rm -rf "$HOME"' EXIT
expect() { # expect TEXT COMMAND...: the command prints the text, whatever its exit status
    local text="$1" output
    shift
    output="$("$@" 2>&1 || true)"
    case "$output" in
        *"$text"*) echo "ok: $*" ;;
        *) printf 'Expected "%s" from: %s\n%s\n' "$text" "$*" "$output" >&2; exit 1 ;;
    esac
}
mkdir -p "$HOME/.local" "$HOME/project"
tar -xzf "$archive" -C "$HOME/.local" --strip-components 1
printf '#!/bin/sh\necho "stub agent $*"\nexec sleep 60\n' > "$HOME/.local/bin/claude"
chmod +x "$HOME/.local/bin/claude"
cd /

expect "herd $version" herd version
expect "Usage: herd <command>" herd help
expect "Created $HOME/.config/herdofmacs/config.yaml" herd check config --repair
expect "Configuration is valid" herd check config
expect "No agent sessions running." herd list sessions
expect "Started claude session demo" herd new session --agent claude --name demo "$HOME/project"
expect "demo-claude  claude  " herd list sessions
expect "stub agent --name demo --rc demo" tmux capture-pane -p -t demo-claude
expect "Ended demo." herd kill session demo
expect "No agent sessions running." herd list sessions
expect "herd starts only Claude" herd new session --agent codex "$HOME/project"
expect "No tmux sessions on this machine." herd connect session
expect "This command requires macOS" herd get status
expect "This command requires macOS" herd get
expect "This command requires macOS" herd run update --help
for text in "$(herd help)" "$(herd completions bash)"; do
    case "$text" in *Telegram* | *tempwatch* | *thermals*) printf 'Offers a command that needs a Mac:\n%s\n' "$text" >&2; exit 1 ;; esac
done
expect "[dry-run] Check that an SSH key of this machine logs in as admin@mini" herd add machine admin@mini --dry-run
expect "complete -F _herd" cat "$HOME/.local/share/bash-completion/completions/herd"
expect "Uninstalled. Kept: $HOME/.config/herdofmacs" herd uninstall
left="$(find "$HOME/.local" -name '*herd*' ! -path "$HOME/.local/share/herdofmacs*")"
[ -z "$left" ] || { printf 'Left behind:\n%s\n' "$left" >&2; exit 1; }
