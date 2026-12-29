#!/bin/sh
# Signs an app, with the hardened runtime that Apple's notary asks for. A release names its identity, the
# owner's Developer ID, in MAXWELL_SIGNING_IDENTITY_NAME. Without one, the app is signed with a key of this
# Mac's own, which it makes once and keeps in the login keychain: macOS ties what its owner allowed an app,
# such as Accessibility, to the app's signature, and an ad hoc signature changes with every build, so every
# build lost it.
# Usage: mac/sign.sh <path to the app>
set -eu
app_path="$1"
local_identity_name="Maxwell Local Signing"
identity_name="${MAXWELL_SIGNING_IDENTITY_NAME:-$local_identity_name}"
entitlements_path="$(dirname "$0")/Maxwell.entitlements"

identities=$(security find-identity)
# grep exits 1 when it counts none, which is an answer here and not a failure.
identity_count=$(printf '%s\n' "$identities" | grep -c "\"$identity_name\"" || true)
if [ "$identity_count" -eq 0 ] && [ "$identity_name" != "$local_identity_name" ]; then
  echo "The keychain has no signing identity named \"$identity_name\"." >&2
  exit 1
fi
if [ "$identity_count" -eq 0 ]; then
  work_path=$(mktemp -d)
  trap 'rm -rf "$work_path"' EXIT
  # macOS's own openssl: one from Homebrew writes a file that the keychain cannot read.
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$identity_name" \
    -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" \
    -keyout "$work_path/key.pem" -out "$work_path/certificate.pem"
  # The file lives for a moment in a directory only its owner reads, so its password guards nothing.
  /usr/bin/openssl pkcs12 -export -name "$identity_name" -inkey "$work_path/key.pem" \
    -in "$work_path/certificate.pem" -out "$work_path/identity.p12" -passout pass:maxwell
  security import "$work_path/identity.p12" -P maxwell -T /usr/bin/codesign
  echo "Made the signing key \"$identity_name\" in the login keychain. macOS may ask once to let codesign use it: choose Always Allow."
fi
# The notary takes only signatures with Apple's timestamp, which a key of this Mac's own can't get.
case "$identity_name" in
  "Developer ID Application:"*) timestamp_option="--timestamp" ;;
  *) timestamp_option="--timestamp=none" ;;
esac
# The programs in the app first: its signature covers them, and the notary wants each signed as the app is.
for program_path in "$app_path/Contents/Resources/adb" "$app_path/Contents/Helpers/maxwell-messages"; do
  codesign --force --options runtime "$timestamp_option" --sign "$identity_name" "$program_path"
done
# The hardened runtime gives the microphone only to an app that asks for it in its entitlements.
codesign --force --options runtime "$timestamp_option" --entitlements "$entitlements_path" --sign "$identity_name" "$app_path"
