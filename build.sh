#!/bin/zsh
# Builds "build/Speaker Sync.app".
set -e
cd "${0:A:h}"
unset SDKROOT
xcrun --sdk macosx swift build -c release --product SpeakerSync --scratch-path .build/app
app="build/Speaker Sync.app"
new="build/new/Speaker Sync.app"  # built aside, so a running copy is not disturbed
rm -rf build/new
mkdir -p "$new/Contents/MacOS"
cp Info.plist "$new/Contents/Info.plist"
cp .build/app/release/SpeakerSync "$new/Contents/MacOS/SpeakerSync"
# A real signing identity keeps the audio permission across rebuilds; "-" is the fallback.
identity=$(security find-identity -v -p codesigning | awk '/[0-9A-F]{40}/ {print $2; exit}')
codesign --force --sign "${identity:--}" "$new"
rm -rf "$app"
mv "$new" "$app"
rmdir build/new
echo "Built $PWD/$app"
