#!/bin/sh
# Builds maxwell and wraps it as build/Maxwell.app, which macOS needs before it lets a program
# show notifications. The signature is ad hoc: the app is for this Mac only.
set -eu

cd "$(dirname "$0")"
swift build -c release
productsPath=$(swift build -c release --show-bin-path)
appPath=build/Maxwell.app

rm -rf "$appPath"
mkdir -p "$appPath/Contents/MacOS"
cp "$productsPath/maxwell" "$appPath/Contents/MacOS/maxwell"
cp Info.plist "$appPath/Contents/Info.plist"
codesign --force --sign - "$appPath"
echo "Built $(pwd)/$appPath"
