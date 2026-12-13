# LectureStream
Independent SwiftUI iOS 17+ client for TUM Live. Source repository for the independent LectureStream app.
Features: in-app official TUM sign-in, enrolled and public courses, live and recorded lecture feed, semester selection, local watch later and history, native AVPlayer HLS playback, system fullscreen and picture-in-picture controls where available, speed and skip controls, alternate camera/presentation sources when provided, and local playback position. Native playback, authentication and restricted recordings must be verified on a real device with a TUM account.
The GitHub Actions workflow builds an unsigned arm64 iPhone IPA. Download the LectureStream-IPA artifact from the successful run, unzip it and select LectureStream.ipa in Sideloadly. Signing and installation happen on your own device.
For local building on macOS, install Xcode and XcodeGen, then run bash scripts/build-ipa.sh. This generates the project and app icon before compilation.
Never enter TUM credentials anywhere except the official sign-in page. No credential collection or external backend is included.

Lecture playback does not open a web view. The authenticated stream detail API resolves fresh HLS sources for each play request. The official web view is retained solely for university sign-in. If the server denies access or provides no playable URL, the app displays an error rather than bypassing restrictions or opening the website.

Offline downloads: Library → Downloads. The stream-detail API must indicate downloads_enabled and supply a download_url. The app downloads only these authorized files, validates the downloaded media, stores it locally (not backed up), and plays it with AVPlayer without a network connection. One file per lecture; downloads run in the foreground with progress and cancellation. Account downloads are separated and removed at explicit sign-out. No HLS ripping or permission bypass. Real-device download, offline playback and sign-out testing are still required.

Playback performance (0.3.1): AVPlayer waits for sufficient buffer, requests 25 seconds forward buffering for recordings and 8 seconds for live streams, resumes at the stored position before playback, and avoids publishing timeline ticks to the SwiftUI screen. Quality preferences are Auto, Balanced (default), Data saver and High; these are HLS bitrate hints rather than forced resolution, and depend on the server's available variants. Real-device network and playback measurements are still needed.

Fullscreen lifecycle (0.3.2): the root lecture presentation retains one native playback session. AVKit fullscreen transitions and download sheets no longer trigger destructive cleanup or a fresh API load on reappearance. Monitoring runs for the session lifetime, and the player is cleared when the lecture cover actually closes. Fullscreen transition callbacks retain the same player item and restore playback if it had been playing before transition. Requires real-device fullscreen and rotation verification.

## macOS
A separate native macOS 14+ desktop app lives in [macOS/](macOS/README.md). Its own workflow builds universal Intel/Apple Silicon DMG and ZIP installers. The iOS app is unchanged.

## iOS background playback (0.3.3)
The iOS target declares UIBackgroundModes audio and the IPA build checks the resulting Info.plist. AVPlayer uses continuesIfPossible background playback policy and the existing playback audio session. AVKit allows manual and automatic picture in picture where supported and manages system Now Playing from the lecture title and course metadata. The retained playback session continues across background transitions; explicitly closing the lecture stops it. To test on iPhone, play a lecture, leave the app, use the native PiP button, return to the lecture, lock the screen, and check audio plus system media controls. Device settings, interruptions and supported streams may affect playback. Force quitting the app stops playback. Mac source is unchanged.

## iOS custom playback speed (0.3.4)
The speed menu includes a Custom speed sheet with a slider and +/- buttons for 0.50×–2.00× in 0.05× increments. The chosen value applies immediately without rebuilding the player item and is saved locally for future lectures. Native system controls can independently change the current playback rate. Actual playback at nonstandard speeds depends on the stream and needs device testing. macOS remains unchanged.
