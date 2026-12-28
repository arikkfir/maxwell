#!/bin/sh
# Signs an app with a key of this Mac's own, which it makes once and keeps in the login
# keychain. macOS ties what its owner allowed an app, such as Accessibility, to the app's
# signature, and an ad hoc signature changes with every build, so every build lost it.
# Usage: mac/sign.sh <path to the app>
set -eu
app_path="$1"
identity_name="Maxwell Local Signing"

identities=$(security find-identity)
# grep exits 1 when it counts none, which is an answer here and not a failure.
identity_count=$(printf '%s\n' "$identities" | grep -c "\"$identity_name\"" || true)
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
codesign --force --sign "$identity_name" "$app_path"
