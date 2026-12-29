#!/bin/sh
# Tests and builds the Mac app on the Mac that job mac borrows for one run, and leaves in image/ what a release
# publishes: the disk image and a file that describes it, under the commit's name and under latest/.
# The Pixel's side comes from job agent, in pixel/. The Mac is new and is deleted after, so this installs what it
# needs each time. docs/maxwell/designs/releases.mdx says who holds the keys.
# Usage: mac/ci.sh <commit>
set -eu
cd "$(dirname "$0")/.."
commit="$1"
platform_tools_url="https://dl.google.com/android/repository/platform-tools_r36.0.0-darwin.zip"
platform_tools_sha256="d3e9fa1df3345cf728586908426615a60863d2632f73f1ce14f0f1349ef000fd"
identity_name="Maxwell Local Signing"
identity_path="$HOME/.nomac/secrets/MAXWELL_SIGNING_IDENTITY"
keychain_path="$HOME/Library/Keychains/login.keychain-db"
work_path=$(mktemp -d)
trap 'rm -rf "$work_path"' EXIT

swift test --package-path mac

# Every release is signed with one key, so that macOS keeps what its owner allowed Maxwell across updates. Without
# it mac/sign.sh would make a key of this Mac's own, and the run would pass with an app no update can follow.
if [ ! -f "$identity_path" ]; then
  echo "The signing key isn't on this Mac: NoMac's secret file MAXWELL_SIGNING_IDENTITY is missing." >&2
  exit 1
fi
: "${MAXWELL_SIGNING_PASSWORD:?NoMac has no secret MAXWELL_SIGNING_PASSWORD, the password of the signing key}"
: "${NOMAC_MAC_PASSWORD:?This Mac gave no login password, which unlocks its keychain}"
security unlock-keychain -p "$NOMAC_MAC_PASSWORD" "$keychain_path"
security import "$identity_path" -f pkcs12 -k "$keychain_path" -P "$MAXWELL_SIGNING_PASSWORD" -T /usr/bin/codesign
# Lets codesign use the key without the dialog that nobody is there to answer.
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$NOMAC_MAC_PASSWORD" "$keychain_path" >/dev/null
identities=$(security find-identity)
# grep exits 1 when it counts none, which is an answer here and not a failure.
identity_count=$(printf '%s\n' "$identities" | grep -c "\"$identity_name\"" || true)
if [ "$identity_count" -ne 1 ]; then
  echo "Expected one signing key named \"$identity_name\" in the keychain, found $identity_count." >&2
  exit 1
fi

curl -fsSL -o "$work_path/platform-tools.zip" "$platform_tools_url"
echo "$platform_tools_sha256  $work_path/platform-tools.zip" | shasum -a 256 -c -
unzip -q "$work_path/platform-tools.zip" platform-tools/adb -d "$work_path"

MAXWELL_PIXEL_PATH=pixel MAXWELL_ADB_PATH="$work_path/platform-tools/adb" MAXWELL_COMMIT="$commit" ./package.sh

version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" mac/Info.plist)
image_sha256=$(shasum -a 256 mac/.build/Maxwell.dmg | cut -d' ' -f1)
image_byte_count=$(stat -f%z mac/.build/Maxwell.dmg)
rm -rf image
mkdir -p "image/releases/$commit" image/latest
cp mac/.build/Maxwell.dmg "image/releases/$commit/Maxwell.dmg"
# A file of the release's own, so that no release rewrites what another published: the list of releases is the
# bucket's own list of these.
printf '{"version":"%s","commit":"%s","builtAt":"%s","imagePath":"%s","imageSHA256":"%s","imageByteCount":%s}\n' \
  "$version" "$commit" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "releases/$commit/Maxwell.dmg" "$image_sha256" \
  "$image_byte_count" > "image/releases/$commit/release.json"
cp "image/releases/$commit/Maxwell.dmg" "image/releases/$commit/release.json" image/latest/
echo "Built image/releases/$commit/Maxwell.dmg, release $version"
