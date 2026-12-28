#!/bin/sh
# Builds maxwell-agent.jar, a dex archive that Android's app_process runs on the Pixel.
# Needs a JDK and an Android SDK: ANDROID_HOME with platforms;android-36 and build-tools;36.0.0.
set -eu
cd "$(dirname "$0")"
: "${ANDROID_HOME:?Set ANDROID_HOME to an Android SDK}"
android_jar_path="$ANDROID_HOME/platforms/android-36/android.jar"
d8_path="$ANDROID_HOME/build-tools/36.0.0/d8"
rm -rf build
mkdir -p build/classes
javac -source 11 -target 11 -Xlint:-options -classpath "$android_jar_path" -d build/classes \
  src/app/maxwell/agent/*.java
find build/classes -name '*.class' -exec "$d8_path" --release --min-api 33 --lib "$android_jar_path" \
  --output build/maxwell-agent.jar {} +
echo "Built build/maxwell-agent.jar"
