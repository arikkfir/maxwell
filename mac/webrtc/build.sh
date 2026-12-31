#!/bin/sh
# Builds WebRTC's audio processing, whose echo canceller (AEC3) Maxwell runs on the microphone,
# into mac/.build/webrtc as one static library with Maxwell's C interface to it. No package of it
# exists for the Mac, so it is built from the PulseAudio project's release, with Meson and Ninja
# from PyPI in a throwaway environment. It runs once per version; build-app.sh and ci.sh call it.
set -eu
# The library must run on the oldest macOS that Package.swift supports, not only on the Mac that builds it.
export MACOSX_DEPLOYMENT_TARGET=14.4
cd "$(dirname "$0")"
version="2.1"
source_url="https://freedesktop.org/software/pulseaudio/webrtc-audio-processing/webrtc-audio-processing-$version.tar.xz"
source_sha256="ae9302824b2038d394f10213cab05312c564a038434269f11dbf68f511f9f9fe"
abseil_directory="abseil-cpp-20240722.0"
prefix_path="$(cd .. && pwd)/.build/webrtc"
stamp_path="$prefix_path/version"
# A change to this script or to the interface builds the library again.
stamp="$version $(cat build.sh shim.cc | shasum -a 256 | cut -d' ' -f1)"

if [ -f "$stamp_path" ] && [ "$(cat "$stamp_path")" = "$stamp" ]; then
  exit 0
fi
work_path=$(mktemp -d)
trap 'rm -rf "$work_path"' EXIT
curl -fsSL -o "$work_path/source.tar.xz" "$source_url"
echo "$source_sha256  $work_path/source.tar.xz" | shasum -a 256 -c -
tar -xf "$work_path/source.tar.xz" -C "$work_path"
source_path="$work_path/webrtc-audio-processing-$version"
python3 -m venv "$work_path/venv"
"$work_path/venv/bin/pip" install --quiet --disable-pip-version-check meson==1.6.1 ninja==1.11.1.3
PATH="$work_path/venv/bin:$PATH"
# Abseil comes from the release's own pinned wrap, so that the library depends on nothing installed.
meson setup "$work_path/build" "$source_path" --buildtype=release -Ddefault_library=static \
  --force-fallback-for=abseil-cpp --prefix "$work_path/install"
meson compile -C "$work_path/build"
meson install -C "$work_path/build" >/dev/null

rm -rf "$prefix_path"
mkdir -p "$prefix_path"
# The source's own headers, because the installed ones leave out the canceller that shim.cc sets up.
clang++ -std=c++17 -O2 -c shim.cc -o "$work_path/shim.o" \
  -DWEBRTC_POSIX -DWEBRTC_MAC -DWEBRTC_LIBRARY_IMPL -DWEBRTC_APM_DEBUG_DUMP=0 -DNOMINMAX \
  -I../Sources/WebRTCAudio/include -I"$source_path/webrtc" -I"$source_path/subprojects/$abseil_directory"
# One archive with everything, so that Package.swift names one library.
find "$work_path/build" -name '*.a' > "$work_path/archives"
libtool -static -no_warning_for_no_symbols -o "$prefix_path/libmaxwell-webrtc.a" "$work_path/shim.o" $(cat "$work_path/archives")
# Both licences ask that a binary carries them; build-app.sh puts them in the app.
mkdir -p "$prefix_path/licenses"
cp "$source_path/COPYING" "$prefix_path/licenses/webrtc-audio-processing.txt"
cp "$source_path/subprojects/$abseil_directory/LICENSE" "$prefix_path/licenses/abseil.txt"
echo "$stamp" > "$stamp_path"
echo "Built $prefix_path/libmaxwell-webrtc.a"
