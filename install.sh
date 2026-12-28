#!/bin/sh
# Builds Maxwell.app and puts it in /Applications, in place of the one there, and starts it.
# As an app Maxwell can open at login and open phone number links. package.sh makes an
# installer of the same app, for a Mac without this repository.
set -eu
cd "$(dirname "$0")"
mac/build-app.sh
app_path="/Applications/Maxwell.app"

# The app is replaced while none runs: pkill exits 1 when there was no Maxwell to stop, which is fine.
pkill -x maxwell || true
# A Maxwell that is still ending holds the lock that makes the new one exit at once.
while pgrep -x maxwell >/dev/null; do
  sleep 0.2
done
# Where install.sh put the app before there was an installer. Two copies would both claim phone number links.
rm -rf "$HOME/Applications/Maxwell.app"
rm -rf "$app_path"
cp -R mac/.build/Maxwell.app "$app_path"
open "$app_path"
echo "Installed and started $app_path"
