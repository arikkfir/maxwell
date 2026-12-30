#!/bin/sh
# Tests and builds the Mac app on the Mac that job mac borrows for one run, and leaves in image/ what a release
# publishes: the disk image and a file that describes it, under the commit's name and under latest/.
# The Pixel's side comes from job agent, in pixel/, and the messages helper from job messages, in helper/. The Mac is new
# and is deleted after, so this installs what it needs each time. docs/maxwell/designs/releases.mdx says who holds the
# keys.
# Usage: mac/ci.sh <commit>
set -eu
cd "$(dirname "$0")/.."
commit="$1"
platform_tools_url="https://dl.google.com/android/repository/platform-tools_r36.0.0-darwin.zip"
platform_tools_sha256="d3e9fa1df3345cf728586908426615a60863d2632f73f1ce14f0f1349ef000fd"
# The owner's Developer ID: its name is in every release's signature.
identity_name="Developer ID Application: Arye Kfir (9ARDRAN4L7)"
identity_path="$HOME/.nomac/secrets/MAXWELL_DEVELOPER_ID_IDENTITY"
notary_key_path="$HOME/.nomac/secrets/MAXWELL_NOTARY_KEY"
# Apple's certificate between its root and a Developer ID, which a new Mac lacks and codesign needs.
intermediate_url="https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer"
intermediate_sha256="f16cd3c54c7f83cea4bf1a3e6a0819c8aaa8e4a1528fd144715f350643d2df3a"
keychain_path="$HOME/Library/Keychains/login.keychain-db"
work_path=$(mktemp -d)
trap 'rm -rf "$work_path"' EXIT

mac/webrtc/build.sh
swift test --package-path mac

# Every release is signed with the owner's Developer ID and notarized by Apple, so that a Mac opens it without a
# warning and keeps what its owner allowed Maxwell across updates.
for secret_path in "$identity_path" "$notary_key_path"; do
  if [ ! -f "$secret_path" ]; then
    echo "NoMac's secret file $(basename "$secret_path") is missing on this Mac." >&2
    exit 1
  fi
done
: "${MAXWELL_DEVELOPER_ID_PASSWORD:?NoMac has no secret MAXWELL_DEVELOPER_ID_PASSWORD, the password of the Developer ID file}"
: "${MAXWELL_NOTARY_KEY_ID:?NoMac has no secret MAXWELL_NOTARY_KEY_ID, the ID of the App Store Connect key}"
: "${MAXWELL_NOTARY_ISSUER_ID:?NoMac has no secret MAXWELL_NOTARY_ISSUER_ID, the issuer of the App Store Connect key}"
: "${NOMAC_MAC_PASSWORD:?This Mac gave no login password, which unlocks its keychain}"
curl -fsSL -o "$work_path/intermediate.cer" "$intermediate_url"
echo "$intermediate_sha256  $work_path/intermediate.cer" | shasum -a 256 -c -
security unlock-keychain -p "$NOMAC_MAC_PASSWORD" "$keychain_path"
security import "$work_path/intermediate.cer" -k "$keychain_path"
security import "$identity_path" -f pkcs12 -k "$keychain_path" -P "$MAXWELL_DEVELOPER_ID_PASSWORD" -T /usr/bin/codesign
# Lets codesign use the key without the dialog that nobody is there to answer.
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$NOMAC_MAC_PASSWORD" "$keychain_path" >/dev/null
# Only identities that macOS trusts for signing, which leaves out an expired or revoked one.
identities=$(security find-identity -v -p codesigning)
# grep exits 1 when it counts none, which is an answer here and not a failure.
identity_count=$(printf '%s\n' "$identities" | grep -c "\"$identity_name\"" || true)
if [ "$identity_count" -ne 1 ]; then
  echo "Expected one valid signing identity named \"$identity_name\" in the keychain, found $identity_count." >&2
  exit 1
fi

curl -fsSL -o "$work_path/platform-tools.zip" "$platform_tools_url"
echo "$platform_tools_sha256  $work_path/platform-tools.zip" | shasum -a 256 -c -
unzip -q "$work_path/platform-tools.zip" platform-tools/adb -d "$work_path"

MAXWELL_PIXEL_PATH=pixel MAXWELL_MESSAGES_PATH=helper MAXWELL_ADB_PATH="$work_path/platform-tools/adb" \
  MAXWELL_COMMIT="$commit" MAXWELL_SIGNING_IDENTITY_NAME="$identity_name" ./package.sh
# A release must carry the layered icon, which the Dock tints; without it a tinted Dock shows a plain square.
if [ ! -f mac/.build/Maxwell.app/Contents/Resources/Assets.car ]; then
  echo "Maxwell.app has no Assets.car: actool did not compile mac/icon/Maxwell.icon." >&2
  exit 1
fi

# Apple's notary checks the image and the app in it, and its ticket is stapled to the image, so that a Mac
# opens it without asking Apple first.
codesign --timestamp --sign "$identity_name" mac/.build/Maxwell.dmg
if ! xcrun notarytool submit mac/.build/Maxwell.dmg --key "$notary_key_path" --key-id "$MAXWELL_NOTARY_KEY_ID" \
  --issuer "$MAXWELL_NOTARY_ISSUER_ID" --wait --timeout 20m --output-format json > "$work_path/notarization.json"; then
  cat "$work_path/notarization.json" >&2
  echo "Apple's notary could not be asked, or did not answer in 20 minutes." >&2
  exit 1
fi
notarization_status=$(plutil -extract status raw -o - "$work_path/notarization.json")
if [ "$notarization_status" != "Accepted" ]; then
  submission_id=$(plutil -extract id raw -o - "$work_path/notarization.json")
  # Apple's own list of what it found, which is the only place that says why.
  xcrun notarytool log "$submission_id" --key "$notary_key_path" --key-id "$MAXWELL_NOTARY_KEY_ID" \
    --issuer "$MAXWELL_NOTARY_ISSUER_ID" >&2
  echo "Apple's notary answered \"$notarization_status\" for the image." >&2
  exit 1
fi
xcrun stapler staple mac/.build/Maxwell.dmg
# What the updater checks a download against (mac/Sources/maxwell/Updater.swift), so that no release it would refuse
# is published. The image's signature names its file, so only the app's is checked for Maxwell's identifier.
team_requirement='anchor apple generic and certificate leaf[subject.OU] = "9ARDRAN4L7"'
codesign --verify --strict --deep -R "=$team_requirement and identifier \"app.maxwell.mac\"" mac/.build/Maxwell.app
codesign --verify -R "=$team_requirement and notarized" mac/.build/Maxwell.dmg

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
