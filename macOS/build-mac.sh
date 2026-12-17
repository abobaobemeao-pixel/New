#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
bash build-remux.sh
mkdir -p build/icon/AppIcon.iconset
swift ../scripts/create-icon.swift build/icon/source.png mac
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" build/icon/source.png --out "build/icon/AppIcon.iconset/icon_$size"x"$size.png" >/dev/null
  double=$((size*2))
  sips -z "$double" "$double" build/icon/source.png --out "build/icon/AppIcon.iconset/icon_$size"x"$size@2x.png" >/dev/null
done
iconutil -c icns build/icon/AppIcon.iconset -o build/icon/AppIcon.icns
xcodebuild -project LectureStreamMac.xcodeproj -scheme LectureStreamMac \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath "$PWD/build/DerivedData" \
  ARCHS="arm64" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  MACOSX_DEPLOYMENT_TARGET=14.5 build
app="$PWD/build/DerivedData/Build/Products/Release/CampusStream.app"
test -f "$app/Contents/MacOS/CampusStream"
xcrun lipo "$app/Contents/MacOS/CampusStream" -verify_arch arm64
mkdir -p "$app/Contents/Resources"
cp build/icon/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
# Verify the actual packaged app, not just the Xcode settings.
test -s "$app/Contents/Resources/AppIcon.icns"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$app/Contents/Info.plist")" = AppIcon.icns
/usr/bin/plutil -lint "$app/Contents/Info.plist"
test "$(/usr/libexec/PlistBuddy -c 'Print :NSBonjourServices:0' "$app/Contents/Info.plist")" = _campusstream._tcp

mkdir -p "$app/Contents/Resources/USBHelper"
cp USBHelper/campus_usb.py USBHelper/setup-usb-sync.command "$app/Contents/Resources/USBHelper/"
chmod +x "$app/Contents/Resources/USBHelper/setup-usb-sync.command"
mkdir -p "$app/Contents/Helpers"
install -m 755 build/remux/ffmpeg "$app/Contents/Helpers/ffmpeg"
cp build/remux/COPYING.LGPLv2.1 "$app/Contents/Resources/FFmpeg-LICENSE.txt"
echo 'Includes unmodified FFmpeg under LGPL 2.1 or later. Source and build script accompany this installer in FFmpeg-source.' > "$app/Contents/Resources/FFmpeg.txt"
codesign --force --sign - --options runtime "$app/Contents/Helpers/ffmpeg"
codesign --force --sign - --options runtime "$app"
codesign --verify --deep --strict --verbose=2 "$app"
test "$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$app/Contents/Info.plist")" = 14.5
test "$(xcrun lipo -archs "$app/Contents/MacOS/CampusStream")" = arm64
xcrun swiftc -swift-version 5 Sources/Models.swift Sources/Downloads.swift Tests/DownloadChecks.swift -o build/DownloadChecks
base64 -D -i Tests/lecture.ts.b64 -o build/lecture.ts
helper="$app/Contents/Helpers/ffmpeg"
test "$(xcrun lipo -archs "$helper")" = arm64
xcrun vtool -show-build "$helper" | grep -E 'minos 14\.5(\.0)?$'
if [[ "$(uname -m)" != arm64 ]]; then
  # Exercise the same FFmpeg revision natively without shipping the test binary.
  bash build-remux.sh host
  helper="$PWD/build/remux-host/ffmpeg"
fi
build/DownloadChecks "$helper" "$PWD/build/lecture.ts"
mkdir -p build/FFmpeg-source
cp build/remux/source.tar.gz build/remux/COPYING.LGPLv2.1 build-remux.sh build/FFmpeg-source/
rm -rf build/stage build/CampusStream-macOS.dmg build/CampusStream-macOS.zip
mkdir -p build/stage
ditto "$app" build/stage/CampusStream.app
ln -s /Applications build/stage/Applications
hdiutil create -volname CampusStream -srcfolder build/stage -ov -format UDZO build/CampusStream-macOS.dmg
ditto -c -k --sequesterRsrc --keepParent "$app" build/CampusStream-macOS.zip
hdiutil verify build/CampusStream-macOS.dmg
unzip -t build/CampusStream-macOS.zip

