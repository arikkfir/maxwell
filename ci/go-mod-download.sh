#!/bin/sh
# Downloads the modules of the Go module it runs in, three tries in all, so that one answer that proxy.golang.org cuts
# short doesn't fail a whole job. Each try keeps what the ones before it downloaded.
set -u
for delay in 5 15; do
  go mod download && exit 0
  echo "go mod download failed: trying again in $delay seconds" >&2
  sleep "$delay"
done
exec go mod download
