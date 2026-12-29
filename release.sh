#!/bin/zsh
# Builds "build/release/Speaker-Sync-<version>.zip" for Apple silicon and Intel Macs.
# Signed ad hoc, so no personal certificate is included.
set -e
cd "${0:A:h}"
unset SDKROOT
version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
out=build/release
app="$out/Speaker Sync.app"
rm -rf "$out"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
for arch in arm64 x86_64; do
  xcrun --sdk macosx swift build -c release --product SpeakerSync --triple $arch-apple-macosx14.4 \
    --scratch-path .build/release-$arch &
done
wait
lipo -create .build/release-{arm64,x86_64}/release/SpeakerSync -output "$app/Contents/MacOS/SpeakerSync"
strip -S -x "$app/Contents/MacOS/SpeakerSync"  # drops local file paths
cp Info.plist "$app/Contents/Info.plist"
cp LICENSE "$app/Contents/Resources/LICENSE"
codesign --force --sign - "$app"
ditto -c -k --norsrc --keepParent "$app" "$out/Speaker-Sync-$version.zip"
echo "Built $out/Speaker-Sync-$version.zip"
