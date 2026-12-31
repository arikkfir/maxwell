#!/bin/sh
# Builds what runs on the Pixel: maxwell-agent.jar, a dex archive that Android's app_process runs,
# and maxwell-companion.apk, the small app that the agent installs for what only an app may do.
# Needs a JDK and an Android SDK: ANDROID_HOME with platforms;android-36 and build-tools;36.0.0.
set -eu
cd "$(dirname "$0")"
: "${ANDROID_HOME:?Set ANDROID_HOME to an Android SDK}"
android_jar_path="$ANDROID_HOME/platforms/android-36/android.jar"
build_tools_path="$ANDROID_HOME/build-tools/36.0.0"
d8_path="$build_tools_path/d8"
# The app's signing key, made once and kept: Android updates an app only with the key it was installed with.
# Its password is the one Android's own debug keys use: the key is guarded where it is stored, not by the password.
keystore_path="$HOME/.maxwell/companion.keystore"
keystore_password=android
# A job that builds a release gets the key that every release is signed with, in base64, since a job's secret is text.
if [ -n "${MAXWELL_COMPANION_KEYSTORE_BASE64:-}" ]; then
  keystore_path=$(mktemp)
  trap 'rm -f "$keystore_path"' EXIT
  printf '%s' "$MAXWELL_COMPANION_KEYSTORE_BASE64" | base64 -d > "$keystore_path"
fi
rm -rf build
mkdir -p build/classes
javac -source 11 -target 11 -Xlint:-options -classpath "$android_jar_path" -d build/classes \
  src/app/maxwell/agent/*.java
# The classes that need nothing of Android are tested here, before they go to a Pixel.
mkdir -p build/test-classes
javac -source 11 -target 11 -Xlint:-options -classpath build/classes -d build/test-classes test/app/maxwell/agent/*.java
java -classpath build/classes:build/test-classes app.maxwell.agent.UplinkQueueTest
rm -r build/test-classes
find build/classes -name '*.class' -exec "$d8_path" --release --min-api 33 --lib "$android_jar_path" \
  --output build/maxwell-agent.jar {} +
echo "Built build/maxwell-agent.jar"

mkdir -p build/companion/classes build/companion/dex
javac -source 11 -target 11 -Xlint:-options -classpath "$android_jar_path" -d build/companion/classes \
  companion/src/app/maxwell/companion/*.java
find build/companion/classes -name '*.class' -exec "$d8_path" --release --min-api 33 --lib "$android_jar_path" \
  --output build/companion/dex {} +
"$build_tools_path/aapt2" link -o build/companion/unaligned.apk --manifest companion/AndroidManifest.xml \
  -I "$android_jar_path" --min-sdk-version 33 --target-sdk-version 36 --version-code 1 --version-name 1
(cd build/companion/dex && zip -q ../unaligned.apk classes.dex)
"$build_tools_path/zipalign" -f 4 build/companion/unaligned.apk build/companion/unsigned.apk
if [ ! -f "$keystore_path" ]; then
  (umask 077 && mkdir -p "$(dirname "$keystore_path")")
  keytool -genkeypair -keystore "$keystore_path" -storepass "$keystore_password" -alias maxwell \
    -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Maxwell companion"
fi
"$build_tools_path/apksigner" sign --ks "$keystore_path" --ks-pass "pass:$keystore_password" \
  --out build/maxwell-companion.apk build/companion/unsigned.apk
echo "Built build/maxwell-companion.apk"
