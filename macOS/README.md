# CampusStream for macOS v0.4.4

Native macOS 14+ app (including Sonoma 14.5), universal arm64 and x86_64. Retains the existing de.lecturestream.mac bundle ID.

One app with a campus launcher and separate TUM Live and Moodle workspaces. Live uses native AVKit for recordings and livestreams, adaptive quality, fullscreen and PiP where supported, saved positions, 0.05x speed steps, watch later/history and authorized offline downloads. Moodle uses native SwiftUI course/material lists, actual semester metadata, per-user hidden-course state and verified official hide/show actions, session-cached recursive folder search and a resizable native PDFKit reading pane with text-layer search and highlighted matches. Other downloaded documents can be shared or opened in the default Mac app. The separate official TUM sign-ins use WebKit, as do complex Moodle activities and explicit fallback pages. Moodle integration reads authorized pages rather than an assumed mobile API.

Download CampusStream-macOS from the successful Mac Actions run, extract, open the DMG and drag CampusStream into Applications. ZIP alternative included. Ad-hoc signed, not notarized or Developer ID signed; macOS may require explicit first-launch approval. No Sideloadly.

Build locally using Xcode 16 and XcodeGen: bash macOS/build-mac.sh. Deployment target 14.0. Script checks both architectures and signature. iOS files unchanged. Real Sonoma 14.5 account login, hidden course management, streaming and PDF behavior require testing. Mac and iPhone local libraries are independent.
