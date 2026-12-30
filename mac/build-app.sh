#!/bin/sh
# Builds Maxwell.app into mac/.build: the Mac program, the helper that holds the messages, the phone's agent and its
# companion app, and adb, so that the Mac it runs on needs none of the tools that built it. install.sh and
# package.sh both start here.
# A Mac that can't build the Pixel's side, such as the one a job borrows, names what it was given:
#   MAXWELL_PIXEL_PATH  a directory with maxwell-agent.jar and maxwell-companion.apk; unset, agent/build.sh builds them
#   MAXWELL_MESSAGES_PATH  a directory with maxwell-messages; unset, messages/build.sh builds it
#   MAXWELL_ADB_PATH    the adb to carry; unset, the one on PATH
#   MAXWELL_COMMIT      the commit the app is built from; unset, the checkout's
set -eu
cd "$(dirname "$0")/.."
if [ -z "${MAXWELL_PIXEL_PATH:-}" ]; then
  agent/build.sh
fi
if [ -z "${MAXWELL_MESSAGES_PATH:-}" ]; then
  messages/build.sh
fi
messages_path="${MAXWELL_MESSAGES_PATH:-messages/build}"
pixel_path="${MAXWELL_PIXEL_PATH:-agent/build}"
adb_path="${MAXWELL_ADB_PATH:-$(command -v adb)}"
commit="${MAXWELL_COMMIT:-$(git rev-parse HEAD)}"
mac/webrtc/build.sh
swift build -c release --package-path mac
products_path=$(swift build -c release --package-path mac --show-bin-path)
app_path="mac/.build/Maxwell.app"

rm -rf "$app_path"
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Helpers" "$app_path/Contents/Resources"
cp "$products_path/maxwell" "$app_path/Contents/MacOS/maxwell"
cp "$messages_path/maxwell-messages" "$app_path/Contents/Helpers/maxwell-messages"
# The way from a Linux job to the Mac may lose it.
chmod 755 "$app_path/Contents/Helpers/maxwell-messages"
cp "$pixel_path/maxwell-agent.jar" "$app_path/Contents/Resources/maxwell-agent.jar"
cp "$pixel_path/maxwell-companion.apk" "$app_path/Contents/Resources/maxwell-companion.apk"
# -L: Homebrew's adb is a link into its own directories.
cp -L "$adb_path" "$app_path/Contents/Resources/adb"
cp LICENSE NOTICE "$app_path/Contents/Resources/"
cp -R mac/.build/webrtc/licenses "$app_path/Contents/Resources/licenses"
cp mac/Info.plist "$app_path/Contents/Info.plist"
# The Dock's icon, in every size macOS asks for, from mac/icon/maxwell-icon.png, which mac/icon/maxwell-icon.svg draws.
iconset_path="mac/.build/Maxwell.iconset"
rm -rf "$iconset_path"
mkdir -p "$iconset_path"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" mac/icon/maxwell-icon.png --out "$iconset_path/icon_${size}x${size}.png" >/dev/null
  double_size=$((size * 2))
  sips -z "$double_size" "$double_size" mac/icon/maxwell-icon.png --out "$iconset_path/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset_path" -o "$app_path/Contents/Resources/Maxwell.icns"
# The same icon in layers, mac/icon/Maxwell.icon, which macOS 26 and later tint, darken or clear with the Dock's style:
# a flat icon shows there as a plain square. Only Xcode 26 and later compile it; any other build keeps the flat icon,
# and names no icon asset, which macOS would prefer to the flat one. ci.sh fails a release without the layers.
actool_path=$(xcrun --find actool 2>/dev/null || true)
if [ -z "$actool_path" ]; then
  echo "No actool, which comes with Xcode: the app carries only the flat icon." >&2
elif "$actool_path" mac/icon/Maxwell.icon --compile "$app_path/Contents/Resources" --platform macosx \
  --minimum-deployment-target 14.4 --app-icon Maxwell --output-partial-info-plist mac/.build/icon-info.plist \
  --target-device mac >mac/.build/actool.log 2>&1; then
  /usr/libexec/PlistBuddy -c "Add :CFBundleIconName string Maxwell" "$app_path/Contents/Info.plist"
else
  echo "actool could not compile mac/icon/Maxwell.icon (it needs Xcode 26 or later): the app carries only the flat icon." >&2
  cat mac/.build/actool.log >&2
fi
# The About window names the commit the app was built from, by its first seven characters, as Git abbreviates it.
/usr/libexec/PlistBuddy -c "Add :MaxwellCommit string $(printf '%s' "$commit" | cut -c1-7)" "$app_path/Contents/Info.plist"
mac/sign.sh "$app_path"
echo "Built $app_path"
