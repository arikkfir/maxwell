#!/bin/sh
# Builds hfp-probe with the Xcode Command Line Tools. No Xcode project needed.
set -eu
cd "$(dirname "$0")"
clang -fobjc-arc -Wall -O1 \
  -framework Foundation -framework IOBluetooth -framework CoreAudio \
  -Wl,-sectcreate,__TEXT,__info_plist,Info.plist \
  main.m -o hfp-probe
codesign --force --sign - hfp-probe
echo "Built ./hfp-probe"
