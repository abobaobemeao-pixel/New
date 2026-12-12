# LectureStream for macOS

Native macOS 14+ app (including Sonoma 14.5), universal arm64 and x86_64.

Features: SwiftUI desktop sidebar, course lists and semester navigation, search of loaded lectures, official TUM login, public guest mode, AVKit native HLS player with fullscreen and picture-in-picture where available, playback speed, quality hints, camera/presentation source selection where provided, local history and bookmarks, saved playback position and authorized offline downloads. No lecture web wrapper. Login alone uses WebKit.

Install: download the LectureStream-macOS artifact from the successful Mac Actions run. Extract it, open LectureStream-macOS.dmg and drag the app into Applications. Alternatively unzip LectureStream-macOS.zip. The app is ad-hoc signed, not Developer ID signed or notarized. macOS may require explicit approval for first launch of this trusted self-built app. No Sideloadly required.

Build locally with Xcode 16 and XcodeGen: bash macOS/build-mac.sh. Deployment target 14.0. The script verifies both architectures and ad-hoc signature, then creates a DMG and ZIP.

Downloads respect server-provided download permissions. Downloaded files remain in the current Mac user's Application Support directory and are removed for the account on explicit sign-out. Local positions and downloads are not synchronized with iOS. Actual testing on Sonoma 14.5 with a TUM account remains necessary.
