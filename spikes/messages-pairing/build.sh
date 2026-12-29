#!/bin/sh
# Builds "build/Messages pairing test.app". Needs Go 1.26 or newer and the Xcode Command Line Tools.
set -eu
cd "$(dirname "$0")"
app_path="build/Messages pairing test.app"
rm -rf build
mkdir -p "$app_path/Contents/MacOS"
CGO_ENABLED=0 go build -C helper -o "../$app_path/Contents/MacOS/messages-pairing-helper" .
swiftc -O -target arm64-apple-macos14.4 -o "$app_path/Contents/MacOS/messages-pairing" window.swift
cp Info.plist "$app_path/Contents/Info.plist"
codesign --force --sign - "$app_path/Contents/MacOS/messages-pairing-helper"
codesign --force --sign - "$app_path"
echo "Built $app_path"
