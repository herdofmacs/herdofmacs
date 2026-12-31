#!/usr/bin/env bash
# Assemble dist/HerdOfMacs.app for Apple Silicon. scripts/sign-app.sh signs it.
set -euo pipefail
version="${1:-}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Usage: scripts/build-app.sh x.y.z" >&2; exit 1; }
cd "$(dirname "${BASH_SOURCE[0]}")/.."
export HERD_VERSION="$version"
swift build -c release --arch arm64 --jobs "${JOBS:-4}"
products="$(swift build -c release --arch arm64 --show-bin-path)"
contents="dist/HerdOfMacs.app/Contents"
rm -rf dist/HerdOfMacs.app
mkdir -p "$contents/MacOS" "$contents/Helpers" "$contents/Resources/completions"
cp "$products/HerdOfMacs" "$contents/MacOS/HerdOfMacs"
cp "$products/herd" "$contents/Helpers/herd"
cp -R config.example.yaml topgrade.toml launchd app/AppIcon.icns app/*.png "$contents/Resources/"
# The cask links these. macOS drops what the copy inside the bundle writes into the bundle on its
# first run, without an error, so this runs the one outside.
"$products/herd" print completions bash > "$contents/Resources/completions/herd.bash"
"$products/herd" print completions fish > "$contents/Resources/completions/herd.fish"
"$products/herd" print completions zsh > "$contents/Resources/completions/_herd"
for file in "$contents"/Resources/completions/*; do
    [ -s "$file" ] || { echo "$file is empty" >&2; exit 1; }
done
sed "s/@VERSION@/$version/g" app/Info.plist > "$contents/Info.plist"
plutil -lint "$contents/Info.plist"
echo "Built dist/HerdOfMacs.app $version (unsigned)"
