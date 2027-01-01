#!/usr/bin/env bash
# Add, reboot and remove this container as a machine, with its real sshd, sudo and visudo. Only shutdown is a stub.
# It adds a user and replaces /sbin/shutdown, so run it as root in a container that you throw away.
set -euo pipefail
if [ "$(id -u)" != 0 ] || [ -z "${CI:-}" ] || [ -n "$(command -v shutdown)" ]; then
    echo "Run this only in a disposable CI container" >&2; exit 1
fi
password=synthetic-password
useradd --create-home --shell /bin/bash --groups sudo tester
echo "tester:$password" | chpasswd
cat > /sbin/shutdown <<'STUB'
#!/bin/sh
echo "$(id -u) $*" > /tmp/rebooted
STUB
chmod 755 /sbin/shutdown
mkdir -p /run/sshd
/usr/sbin/sshd
install -d -o tester -g tester /home/tester/.local
tar -xzf "$1" -C /home/tester/.local --strip-components 1

as_tester() { runuser -l tester -c "export CI=1 PATH=\$HOME/.local/bin:\$PATH; $1"; }
expect() { # expect TEXT COMMAND: the tester's command prints the text, whatever its exit status
    local output
    output="$(as_tester "$2" 2>&1 || true)"
    case "$output" in
        *"$1"*) echo "ok: $2" ;;
        *) printf 'Expected "%s" from: %s\n%s\n' "$1" "$2" "$output" >&2; exit 1 ;;
    esac
}
expect "does not know its host key" "herd add machine tester@localhost"
as_tester "mkdir -m 700 -p .ssh && ssh-keygen -q -t ed25519 -N '' -f .ssh/id_ed25519 && ssh-keyscan localhost > .ssh/known_hosts 2>/dev/null"
expect "accepts none of this machine's SSH keys" "herd add machine tester@localhost"
as_tester "cp .ssh/id_ed25519.pub .ssh/authorized_keys"
expect "sudo there needs a password" "herd add machine tester@localhost"
expect "herd reboot machine localhost" "echo $password | herd add machine tester@localhost --filevault-password"
expect "reboot    yes" "herd list machines"
expect "accepted" "herd reboot machine localhost"
[ "$(cat /tmp/rebooted)" = "0 -r now" ] || { echo "shutdown did not run as root" >&2; exit 1; }
rm /tmp/rebooted
as_tester "ssh -o IdentitiesOnly=yes -i .ssh/herdofmacs-reboot-localhost -o IdentityFile=none localhost id" > /tmp/shell 2>&1 || true
if [ -s /tmp/shell ] || [ -e /tmp/rebooted ]; then
    echo "The reboot key did more than answer nothing:" >&2; cat /tmp/shell >&2; exit 1
fi
expect "needs the password of tester@localhost" "herd remove machine localhost"
echo 'tester ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/check
expect "Removed localhost." "herd remove machine localhost"
[ ! -e "/etc/sudoers.d/herdofmacs-authrestart-$(id -u tester)" ] || { echo "The sudo rule is still there" >&2; exit 1; }
cmp /home/tester/.ssh/id_ed25519.pub /home/tester/.ssh/authorized_keys
expect "No machines yet" "herd list machines"
