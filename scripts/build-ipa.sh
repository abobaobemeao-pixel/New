#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash scripts/build-av.sh iphoneos
swift scripts/create-icon.swift LectureStream/Assets.xcassets/AppIcon.appiconset/AppIcon.png
xcodegen generate
build_dir="$PWD/build"
mkdir -p "$build_dir"
xcodebuild -project LectureStream.xcodeproj -scheme LectureStream -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath "$build_dir/DerivedData" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY='' build
app="$build_dir/DerivedData/Build/Products/Release-iphoneos/LectureStream.app"
test -f "$app/Info.plist"
# Fail rather than publish an IPA without iOS Background Modes: audio/AirPlay/PiP.
test "$(/usr/libexec/PlistBuddy -c 'Print :UIBackgroundModes:0' "$app/Info.plist")" = audio
test -f "$app/LectureStream"
test "$(/usr/libexec/PlistBuddy -c 'Print :UIDeviceFamily:0' "$app/Info.plist")" = 1
test "$(/usr/libexec/PlistBuddy -c 'Print :UIDeviceFamily:1' "$app/Info.plist")" = 2
echo "Verified iPhone and iPad support"
# Without these keys iOS silently blocks Bonjour discovery for Wi-Fi sync.
test "$(/usr/libexec/PlistBuddy -c 'Print :NSBonjourServices:0' "$app/Info.plist")" = _campusstream._tcp
/usr/libexec/PlistBuddy -c 'Print :NSLocalNetworkUsageDescription' "$app/Info.plist" >/dev/null
# iPad multitasking (Split View) needs all four orientations and no full-screen flag.
test "$(/usr/libexec/PlistBuddy -c 'Print :UISupportedInterfaceOrientations~ipad' "$app/Info.plist" | grep -c UIInterfaceOrientation)" = 4
test "$(/usr/libexec/PlistBuddy -c 'Print :UIRequiresFullScreen' "$app/Info.plist" 2>/dev/null || echo false)" = false
test "$(/usr/libexec/PlistBuddy -c 'Print :UIApplicationSceneManifest:UIApplicationSupportsMultipleScenes' "$app/Info.plist")" = true
echo "Verified iPad multitasking and multiple-window support"
xcrun lipo "$app/LectureStream" -verify_arch arm64
cp build/av-iphoneos/COPYING.LGPLv2.1 "$app/FFmpeg-LICENSE.txt"
echo 'Includes unmodified FFmpeg libraries under LGPL 2.1 or later. See the accompanying source and rebuild files.' > "$app/FFmpeg.txt"
rm -rf "$build_dir/Payload"
mkdir -p "$build_dir/Payload"
ditto "$app" "$build_dir/Payload/LectureStream.app"
rm -f "$build_dir/LectureStream.ipa"
(cd "$build_dir" && /usr/bin/zip -q -r -y LectureStream.ipa Payload)
/usr/bin/unzip -t "$build_dir/LectureStream.ipa"
