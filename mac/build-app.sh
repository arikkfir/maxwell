#!/bin/sh
# Builds Maxwell.app into mac/.build: the Mac program, the phone's agent and its companion app,
# and adb, so that the Mac it runs on needs none of the tools that built it. install.sh and
# package.sh both start here.
set -eu
cd "$(dirname "$0")/.."
agent/build.sh
swift build -c release --package-path mac
products_path=$(swift build -c release --package-path mac --show-bin-path)
adb_path=$(command -v adb)
app_path="mac/.build/Maxwell.app"

rm -rf "$app_path"
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources"
cp "$products_path/maxwell" "$app_path/Contents/MacOS/maxwell"
cp agent/build/maxwell-agent.jar "$app_path/Contents/Resources/maxwell-agent.jar"
cp agent/build/maxwell-companion.apk "$app_path/Contents/Resources/maxwell-companion.apk"
# -L: Homebrew's adb is a link into its own directories.
cp -L "$adb_path" "$app_path/Contents/Resources/adb"
cp mac/Info.plist "$app_path/Contents/Info.plist"
# The About window names the commit the app was built from.
/usr/libexec/PlistBuddy -c "Add :MaxwellCommit string $(git rev-parse --short HEAD)" "$app_path/Contents/Info.plist"
mac/sign.sh "$app_path"
echo "Built $app_path"
