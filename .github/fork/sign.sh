#!/usr/bin/env bash
# sign.sh <Spaceman.app.zip> <out>: signs the app the build job made with the fork's certificate and
# writes the Release v1 files for GitHub Pages to <out>/site and Spaceman.zip to <out>.
#
# The app's updater accepts only this certificate (app/update-requirement.txt).
#
# Environment: VERSION, SIGNING_CERTIFICATE (.p12, base64), SIGNING_CERTIFICATE_PASSWORD,
# GITHUB_REPOSITORY, GITHUB_RUN_NUMBER, RUNNER_TEMP.
set -euo pipefail

input=$1
out=$2
root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d "$RUNNER_TEMP/sign.XXXXXX")
keychain="$work/signing.keychain-db"
trap 'security delete-keychain "$keychain" 2>/dev/null || true; rm -rf "$work"' EXIT
die() {
  echo "::error::$*"
  exit 1
}

# --- Only the app that was asked for -----------------------------------------

/usr/bin/ditto -x -k "$input" "$work/unpacked"
app="$work/unpacked/Spaceman.app"
[ "$(ls -A "$work/unpacked")" = Spaceman.app ] || die "The build must hold exactly Spaceman.app."
field() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Contents/Info.plist"; }
[ "$(field CFBundleIdentifier)" = anomaly.spaceman ] || die "Wrong bundle identifier."
[ "$(field CFBundleShortVersionString)" = "$VERSION" ] || die "The build is not version $VERSION."
[ "$(field SpacemanReleaseChannel)" = beta ] || die "The build is not stamped for the beta channel."

# --- Sign --------------------------------------------------------------------

password=$(uuidgen)
(umask 077 && printf '%s' "$SIGNING_CERTIFICATE" | tr -d '\r\n ' | base64 -D > "$work/certificate.p12")
security create-keychain -p "$password" "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$work/certificate.p12" -k "$keychain" -f pkcs12 -P "$SIGNING_CERTIFICATE_PASSWORD" \
  -T /usr/bin/codesign > /dev/null
rm -f "$work/certificate.p12"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" > /dev/null
# shellcheck disable=SC2046
security list-keychains -d user -s "$keychain" $(security list-keychains -d user | tr -d '"')
identity=$(security find-certificate -a -Z "$keychain" | awk '/^SHA-1 hash:/ { print $3; exit }')
[ -n "$identity" ] || die "SIGNING_CERTIFICATE holds no certificate."

sign() { codesign --force --timestamp=none --options runtime --keychain "$keychain" --sign "$identity" "$@"; }
sign "$app/Contents/MacOS/spaceman-agent"
sign "$app/Contents/MacOS/spaceman"
sign --identifier anomaly.spaceman "$app"
codesign --verify --deep --strict --all-architectures -R "=$(< "$root/app/update-requirement.txt")" "$app" ||
  die "The app's own updater would reject this signature."

# --- Release v1 files --------------------------------------------------------

mkdir -p "$out"
(cd "$work/unpacked" && /usr/bin/zip -qry --symlinks "$out/Spaceman.zip" Spaceman.app)
sha256=$(shasum -a 256 "$out/Spaceman.zip" | cut -d' ' -f1)
size=$(stat -f %z "$out/Spaceman.zip")
site="$out/site"
mount="/${GITHUB_REPOSITORY#*/}/release"
live="https://${GITHUB_REPOSITORY%%/*}.github.io$mount"
mkdir -p "$site/release/spaceman/desktop" "$site/release/spaceman/files/$sha256"
cp "$out/Spaceman.zip" "$site/release/spaceman/files/$sha256/Spaceman.zip"

# A deployment replaces the whole site: keep the previous download for apps that already read the
# previous manifest.
if old=$(curl -fsS -m 30 "$live/spaceman/desktop/beta.json" | jq -r '.release.targets["macos-arm64"].sha256') &&
  [[ "$old" =~ ^[0-9a-f]{64}$ ]] && [ "$old" != "$sha256" ]; then
  mkdir -p "$site/release/spaceman/files/$old"
  curl -fsS -m 300 -o "$site/release/spaceman/files/$old/Spaceman.zip" "$live/spaceman/files/$old/Spaceman.zip" ||
    rm -rf "$site/release/spaceman/files/$old"
fi

jq -n --arg version "$VERSION" --arg sha256 "$sha256" --argjson size "$size" \
  --argjson sequence "$GITHUB_RUN_NUMBER" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg url "$mount/spaceman/files/$sha256/Spaceman.zip" \
  --arg notes "https://github.com/$GITHUB_REPOSITORY/releases/tag/v$VERSION" '{
    schema: 1, app: "spaceman", artifact: "desktop", channel: "beta",
    sequence: $sequence, published_at: $at,
    release: {
      version: $version, rollout_percent: 100,
      targets: { "macos-arm64": { url: $url, size: $size, sha256: $sha256 } },
      distributions: [{ kind: "direct" }],
      notes_url: $notes, revoked_versions: []
    }
  }' > "$site/release/spaceman/desktop/beta.json"
cat "$site/release/spaceman/desktop/beta.json"
