#!/usr/bin/env bash
# Sign, notarize and staple an app on a disposable CI machine, then zip it.
# Usage: scripts/sign-app.sh HerdOfMacs.app OUTPUT.zip
set -euo pipefail
app="$1"
output="$2"
for name in APPLE_CERTIFICATE_P12_BASE64 APPLE_CERTIFICATE_PASSWORD APPLE_API_KEY_P8_BASE64 \
  APPLE_API_KEY_ID APPLE_API_ISSUER_ID APPLE_TEAM_ID; do
  [ -n "${!name:-}" ] || { echo "Missing $name in the release environment" >&2; exit 1; }
done
umask 077
work="$(mktemp -d "${RUNNER_TEMP:?Run this in CI: it replaces the keychain search list}/sign.XXXXXX")"
keychain="$work/signing.keychain-db"
cleanup() {
  security delete-keychain "$keychain" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

password="$(openssl rand -base64 32)"
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$password" "$keychain"
printf '%s' "$APPLE_CERTIFICATE_P12_BASE64" | base64 --decode > "$work/certificate.p12"
security import "$work/certificate.p12" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign -f pkcs12 -k "$keychain"
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" > /dev/null
security list-keychains -d user -s "$keychain"
identity="$(security find-identity -v -p codesigning "$keychain" \
  | awk -v team="($APPLE_TEAM_ID)" '/Developer ID Application/ && index($0, team) { print $2; exit }')"
[ -n "$identity" ] || { echo "No Developer ID Application certificate for the team in APPLE_TEAM_ID" >&2; exit 1; }

# One identifier for both programs, so macOS stores one permission entry for the app and its jobs.
codesign --force --options runtime --timestamp --identifier com.herdofmacs.app --sign "$identity" "$app/Contents/Helpers/herd"
codesign --force --options runtime --timestamp --sign "$identity" "$app"
codesign --verify --deep --strict --verbose=2 "$app"

printf '%s' "$APPLE_API_KEY_P8_BASE64" | base64 --decode > "$work/key.p8"
ditto -c -k --keepParent "$app" "$work/notarize.zip"
xcrun notarytool submit "$work/notarize.zip" --key "$work/key.p8" --key-id "$APPLE_API_KEY_ID" \
  --issuer "$APPLE_API_ISSUER_ID" --wait --timeout 30m
# notarytool can exit 0 for a rejected app; stapling then fails.
xcrun stapler staple "$app"
spctl --assess --type execute --verbose=2 "$app"
ditto -c -k --keepParent "$app" "$output"
