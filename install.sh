#!/bin/sh
# Builds Maxwell.app, with the phone's agent inside, into ~/Applications, and starts it. As an
# app Maxwell can open at login and open phone number links. The signature is ad hoc: the app
# is for this Mac only.
set -eu
cd "$(dirname "$0")"
agent/build.sh
swift build -c release --package-path mac
products_path=$(swift build -c release --package-path mac --show-bin-path)
app_path="$HOME/Applications/Maxwell.app"

# The app is replaced while none runs: pkill exits 1 when there was no Maxwell to stop, which is fine.
pkill -x maxwell || true
# A Maxwell that is still ending holds the lock that makes the new one exit at once.
while pgrep -x maxwell >/dev/null; do
  sleep 0.2
done
rm -rf "$app_path"
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources"
cp "$products_path/maxwell" "$app_path/Contents/MacOS/maxwell"
cp agent/build/maxwell-agent.jar "$app_path/Contents/Resources/maxwell-agent.jar"
cp agent/build/maxwell-companion.apk "$app_path/Contents/Resources/maxwell-companion.apk"
cp mac/Info.plist "$app_path/Contents/Info.plist"
# The About window names the commit the app was built from.
/usr/libexec/PlistBuddy -c "Add :MaxwellCommit string $(git rev-parse --short HEAD)" "$app_path/Contents/Info.plist"
codesign --force --sign - "$app_path"
open "$app_path"
echo "Installed and started $app_path"
