# LectureStream
Independent SwiftUI iOS 17+ client for TUM Live. Source repository for the independent LectureStream app.
Features: in-app official TUM sign-in, enrolled and public courses, live and recorded lecture feed, semester selection, local watch later and history, official embedded playback. Authentication and restricted recordings must be verified on a real device with a TUM account.
The GitHub Actions workflow builds an unsigned arm64 iPhone IPA. Download the LectureStream-IPA artifact from the successful run, unzip it and select LectureStream.ipa in Sideloadly. Signing and installation happen on your own device.
For local building on macOS, install Xcode and XcodeGen, then run bash scripts/build-ipa.sh. This generates the project and app icon before compilation.
Never enter TUM credentials anywhere except the official sign-in page. No credential collection or external backend is included.
