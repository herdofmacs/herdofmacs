#!/usr/bin/env bash
# Pack herd for Linux as dist/herd-linux-<arch>.tar.gz, to unpack over ~/.local or /usr/local.
# The program needs the glibc of this machine or a newer one, so build it on the oldest supported Debian.
set -euo pipefail
version="${1:-}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Usage: scripts/build-linux.sh x.y.z" >&2; exit 1; }
cd "$(dirname "${BASH_SOURCE[0]}")/.."
export HERD_VERSION="$version"
# A folder with only the static SQLite goes first in the search path, so the program needs no SQLite package.
static="$PWD/.build/static"
mkdir -p "$static"
ln -sf "$(pkg-config --variable=libdir sqlite3)/libsqlite3.a" "$static/libsqlite3.a"
build=(swift build -c release --product herd --static-swift-stdlib --jobs "${JOBS:-4}" -Xlinker "-L$static" -Xlinker -s)
"${build[@]}"
name="herd-linux-$(uname -m)"
root="dist/$name"
rm -rf "$root"
mkdir -p "$root/bin" "$root/lib/herdofmacs" "$root/share/bash-completion/completions" "$root/share/fish/vendor_completions.d" "$root/share/zsh/site-functions"
cp "$("${build[@]}" --show-bin-path)/herd" "$root/bin/herd"
cp config.example.yaml "$root/lib/herdofmacs/"
"$root/bin/herd" print completions bash > "$root/share/bash-completion/completions/herd"
"$root/bin/herd" print completions fish > "$root/share/fish/vendor_completions.d/herd.fish"
"$root/bin/herd" print completions zsh > "$root/share/zsh/site-functions/_herd"
tar -czf "dist/$name.tar.gz" --owner=0 --group=0 -C dist "$name"
ls -l "dist/$name.tar.gz"
