#!/usr/bin/env bash
# Run the macOS CI job on this Mac, then label the pull request so that GitHub skips it.
# The steps match .github/workflows/ci.yml.
set -euo pipefail

label=ci-passed-locally
[[ "$(uname -sm)" == "Darwin arm64" ]] || { echo "This needs an Apple Silicon Mac." >&2; exit 1; }
[[ -z "$(git status --porcelain)" ]] || { echo "Commit or remove your changes first." >&2; exit 1; }

commit=$(git rev-parse HEAD)
root=$PWD
temp=$(mktemp -d "${TMPDIR:-/tmp}/herdofmacs-ci.XXXXXX")
trap 'rm -rf "$temp"' EXIT
export HERDOFMACS_CONFIG_DIR="$temp/config" HERDOFMACS_DATA_DIR="$temp/data" SKIP_TELEGRAM=1

swift package --force-resolved-versions resolve
make ci
make app VERSION=0.0.0
ln -s "$root/dist/HerdOfMacs.app/Contents/Helpers/herd" "$temp/herdofmacs"
[[ "$(cd "$temp" && ./herdofmacs version)" == "herd 0.0.0" ]]
(cd "$temp" && env -u HERDOFMACS_DIR HOME="$temp/home" ./herdofmacs check config --repair)
[[ -z "$(git status --porcelain)" ]] || { echo "The build changed the checkout." >&2; exit 1; }

# Read again after the tests: a push in between needs its own run.
read -r number head < <(gh pr view --json number,headRefOid --jq '"\(.number) \(.headRefOid)"')
[[ "$head" == "$commit" ]] || { echo "Pull request $number is at $head, not at $commit. Push first." >&2; exit 1; }
# Only adding the label starts a run, so remove an earlier one.
gh pr edit "$number" --remove-label "$label" > /dev/null
gh pr edit "$number" --add-label "$label" > /dev/null
echo "macOS CI passed for $commit. Labeled pull request $number."
