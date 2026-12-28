#!/bin/sh
# Rebuilds the phone's agent and the Mac tool, then starts Maxwell.
set -eu
cd "$(dirname "$0")"
agent/build.sh
exec swift run -c release --package-path mac maxwell --agent agent/build/maxwell-agent.jar
