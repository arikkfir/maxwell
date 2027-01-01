#!/bin/sh
# Runs a command that downloads something, and again when it fails, three times at most, so that one answer a site
# cut short doesn't fail a whole job.
#
#   retry.sh <command> [argument...]
set -eu
for delay in 5 15; do
  "$@" && exit 0
  echo "$1 failed: trying again in $delay seconds" >&2
  sleep "$delay"
done
exec "$@"
