#!/bin/sh
# Builds Maxwell.dmg, a disk image with Maxwell.app and a shortcut to Applications to drag it
# onto, for a Mac that has neither this repository nor the tools that build it. The app is
# not notarized, which takes a paid Apple account: a Mac that downloaded the image must allow
# Maxwell once, under System Settings, Privacy & Security.
set -eu
cd "$(dirname "$0")"
mac/build-app.sh
image_path="mac/.build/Maxwell.dmg"
work_path=$(mktemp -d)
trap 'rm -rf "$work_path"' EXIT

cp -R mac/.build/Maxwell.app "$work_path/Maxwell.app"
ln -s /Applications "$work_path/Applications"
hdiutil create -volname Maxwell -srcfolder "$work_path" -ov -format UDZO "$image_path"
echo "Built $image_path"
