#!/bin/sh
# Builds cancel and runs analyze.py over each echo-check folder given, in Alpine, which packages
# WebRTC's audio processing 2.x (AEC3) and SpeexDSP.
set -eu
cd "$(dirname "$0")"
work=$(mktemp -d)
docker run --rm -v "$PWD:/analyze:ro" -v "$work:/work" $(for folder in "$@"; do printf -- '-v %s:/data/%s:ro ' "$(cd "$folder" && pwd)" "$(basename "$folder")"; done) \
  ${HTTPS_PROXY:+-e HTTPS_PROXY="$HTTPS_PROXY" --network host} ${ECHO_CHECK_CA:+-v "$ECHO_CHECK_CA:/etc/ssl/certs/ca-certificates.crt:ro"} \
  alpine:3.22 sh -euc '
    apk add -q webrtc-audio-processing-2-dev speexdsp-dev g++ pkgconf python3 py3-numpy >/dev/null
    g++ -O2 -std=c++17 -o /work/cancel /analyze/cancel.cc $(pkg-config --cflags --libs webrtc-audio-processing-2 speexdsp)
    for folder in /data/*; do python3 /analyze/analyze.py "$folder" /work; echo; done'
