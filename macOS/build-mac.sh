#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build/icon/AppIcon.iconset
swift ../scripts/create-icon.swift build/icon/source.png
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" build/icon/source.png --out "build/icon/AppIcon.iconset/icon_$size"x"$size.png" >/dev/null
  double=$((size*2))
  sips -z "$double" "$double" build/icon/source.png --out "build/icon/AppIcon.iconset/icon_$size"x"$size@2x.png" >/dev/null
done
iconutil -c icns build/icon/AppIcon.iconset -o build/icon/AppIcon.icns
xcodegen generate
xcodebuild -project LectureStreamMac.xcodeproj -scheme LectureStreamMac \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath "$PWD/build/DerivedData" \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  MACOSX_DEPLOYMENT_TARGET=14.0 build
app="$PWD/build/DerivedData/Build/Products/Release/LectureStream.app"
test -f "$app/Contents/MacOS/LectureStream"
xcrun lipo "$app/Contents/MacOS/LectureStream" -verify_arch arm64 x86_64
mkdir -p "$app/Contents/Resources"
cp build/icon/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign - --options runtime "$app"
codesign --verify --deep --strict --verbose=2 "$app"
/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$app/Contents/Info.plist"
rm -rf build/stage build/LectureStream-macOS.dmg build/LectureStream-macOS.zip
mkdir -p build/stage
ditto "$app" build/stage/LectureStream.app
ln -s /Applications build/stage/Applications
hdiutil create -volname LectureStream -srcfolder build/stage -ov -format UDZO build/LectureStream-macOS.dmg
ditto -c -k --sequesterRsrc --keepParent "$app" build/LectureStream-macOS.zip
hdiutil verify build/LectureStream-macOS.dmg
unzip -t build/LectureStream-macOS.zip
