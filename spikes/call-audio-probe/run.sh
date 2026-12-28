#!/bin/sh
# Runs call-audio-probe on the phone that adb sees, during a call. Arguments go to the probe.
set -eu
cd "$(dirname "$0")"
phone_jar_path=/data/local/tmp/maxwell-call-audio-probe.jar
phone_recording_path=/data/local/tmp/maxwell-downlink.wav
jar_path=call-audio-probe.jar
if [ ! -f "$jar_path" ]; then
  jar_path=build/call-audio-probe.jar
fi
if ! command -v adb >/dev/null; then
  echo "adb is missing. Install it with: brew install android-platform-tools" >&2
  exit 1
fi
adb push "$jar_path" "$phone_jar_path" >/dev/null
adb shell "CLASSPATH=$phone_jar_path app_process /system/bin app.maxwell.CallAudioProbe $*" \
  | tee "$HOME/call-audio-probe.log"
# No recording exists when Android refused the downlink, so a failed pull is expected then.
adb pull "$phone_recording_path" "$HOME/maxwell-downlink.wav" || true
adb shell rm -f "$phone_jar_path" "$phone_recording_path"
echo "Log: $HOME/call-audio-probe.log"
echo "Recording of the other side, if any: $HOME/maxwell-downlink.wav (play it with: afplay ~/maxwell-downlink.wav)"
