#!/bin/sh
# Builds Maxwell.pkg, an installer that puts Maxwell.app in /Applications and starts it, on a
# Mac that has neither this repository nor the tools that build it. The package is not
# notarized, which takes a paid Apple account: a Mac that downloaded it must allow it once,
# under System Settings, Privacy & Security.
set -eu
cd "$(dirname "$0")"
mac/build-app.sh
package_path="mac/.build/Maxwell.pkg"
work_path=$(mktemp -d)
trap 'rm -rf "$work_path"' EXIT

mkdir -p "$work_path/root/Applications" "$work_path/scripts"
cp -R mac/.build/Maxwell.app "$work_path/root/Applications/Maxwell.app"
cp mac/installer/preinstall mac/installer/postinstall "$work_path/scripts/"
pkgbuild --analyze --root "$work_path/root" "$work_path/components.plist"
# Otherwise the installer follows an older Maxwell.app to wherever it finds one.
/usr/libexec/PlistBuddy -c "Set :0:BundleIsRelocatable false" "$work_path/components.plist"
version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" mac/Info.plist)
pkgbuild --root "$work_path/root" --component-plist "$work_path/components.plist" --scripts "$work_path/scripts" \
  --identifier app.maxwell.mac.pkg --version "$version" --install-location / "$package_path"
echo "Built $package_path"
