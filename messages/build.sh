#!/bin/sh
# Builds maxwell-messages, the helper inside Maxwell.app that holds the owner's messages, into messages/build. It takes
# only Go, on any system, for the Apple silicon Macs that Maxwell runs on. The app names the commit, so the helper doesn't:
# Go would ask Git, which refuses a job's checkout, another user's.
set -eu
cd "$(dirname "$0")"
GOOS=darwin GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -buildvcs=false -ldflags="-s -w" -o build/maxwell-messages .
echo "Built messages/build/maxwell-messages"
