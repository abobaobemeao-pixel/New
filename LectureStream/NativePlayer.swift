import SwiftUI
import AVKit
import AVFoundation
import WebKit

private struct PlaybackResponse: Decodable {
    let stream: PlaybackStream
}
private struct PlaybackStream: Decodable {
    let id: Int?
    let hlsUrl: String?
    let playlistUrl: String?
    let playlistUrlCam: String?
    let playlistUrlPres: String?
    let liveNow: Bool?
}
struct PlaybackSource: Identifiable, Hashable {
    let title: String
    let url: URL
    var id: String { title }
}
private enum PlaybackError: LocalizedError {
    case unavailable
    var errorDescription: String? { "TUM Live did not return a playable video URL for this lecture. Check your enrollment and sign-in, or try again later." }
}

enum StreamQuality: String, CaseIterable, Identifiable {
    case automatic, balanced, dataSaver, high
    var id: String { rawValue }
    var title: String {
        switch self {
        case .automatic: return "Auto (adaptive)"
        case .balanced: return "Balanced"
        case .dataSaver: return "Data saver"
        case .high: return "High"
        }
    }
    var bitRate: Double {
        switch self {
        case .automatic: return 0
        case .balanced: return 2_500_000
        case .dataSaver: return 900_000
        case .high: return 5_000_000
        }
    }
    var detail: String {
        switch self {
        case .automatic: return "No preferred bitrate limit"
        case .balanced: return "Prefer up to 2.5 Mbps"
        case .dataSaver: return "Prefer up to 0.9 Mbps"
        case .high: return "Prefer up to 5 Mbps"
        }
    }
}
@MainActor final class NativePlayback: ObservableObject {
    let player = AVPlayer()
    @Published var sources: [PlaybackSource] = []
    @Published var selected: PlaybackSource?
    @Published var loading = false
    @Published var error: String?
    @Published private(set) var speed: Float = {
        let saved = UserDefaults.standard.integer(forKey: "player.speedTicks")
        return (10...40).contains(saved) ? Float(saved) / 20 : 1
    }()
    // AVKit draws its own timeline. These values must not invalidate the entire
    // SwiftUI hierarchy on each playback tick.
    private var elapsed: Double = 0
    private var duration: Double = 0
    @Published var isLive = false
    @Published private(set) var buffering = false
    @Published private(set) var quality = StreamQuality(rawValue: UserDefaults.standard.string(forKey: "player.streamQuality") ?? "") ?? .balanced
    private var resuming = false
    private var resumeKey: String?
    private var pendingSeek: Double?
    private var savedSecond: Int = -1
    private var generation = 0
    private var sessionKey: String?
    private var nowPlayingTitle = ""
    private var nowPlayingCourse = ""
    private var loadTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?

    init() {
        player.automaticallyWaitsToMinimizeStalling = true
        // Keep lecture audio playing when the screen locks or the app backgrounds.
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
    }

    private func setBuffering(_ value: Bool) {
        if buffering != value { buffering = value }
    }

    func changeQuality(_ value: StreamQuality) {
        guard quality != value else { return }
        quality = value
        UserDefaults.standard.set(value.rawValue, forKey: "player.streamQuality")
        if selected?.url.isFileURL == false {
            player.currentItem?.preferredPeakBitRate = value.bitRate
        }
    }

    // Playback belongs to the lecture presentation, not the embedded view.
    // AVKit fullscreen/PiP can temporarily hide the SwiftUI hierarchy.
    func begin(video: Video, api: TUMAPI, scope: String, localURL: URL?, force: Bool = false) {
        let key = "\(scope)/\(video.courseSlug)/\(video.id)"
        guard force || sessionKey != key else { return }
        if sessionKey != nil && sessionKey != key { stop() }
        sessionKey = key
        nowPlayingTitle = video.lecture.title
        nowPlayingCourse = video.courseName
        loadTask?.cancel()
        generation += 1
        loadTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.load(video: video, api: api, scope: scope, localURL: localURL)
        }
        if monitorTask == nil {
            monitorTask = Task { [weak self] in
                while !Task.isCancelled {
                    self?.update()
                    do { try await Task.sleep(nanoseconds: 500_000_000) }
                    catch { break }
                }
            }
        }
    }

    private func load(video: Video, api: TUMAPI, scope: String, localURL: URL?) async {
        generation += 1
        let ticket = generation
        loading = true
        error = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        pendingSeek = nil
        resuming = false
        setBuffering(false)
        sources = []
        selected = nil
        elapsed = 0
        duration = 0
        resumeKey = "playback.\(scope).\(video.id)"
        savedSecond = -1
        defer { if ticket == generation { loading = false } }
        if let localURL, FileManager.default.fileExists(atPath: localURL.path) {
            isLive = false
            let source = PlaybackSource(title: "Offline", url: localURL)
            sources = [source]
            let resume = resumeKey.map { UserDefaults.standard.double(forKey: $0) } ?? 0
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            await select(source, at: resume)
            return
        }
        do {
            // Resolve again on every open, including saved videos. No stored stream
            // URLs, no scraped HTML, and no anonymous retry for a denied request.
            let result: PlaybackResponse = try await api.get("streams/\(video.courseSlug)/\(video.id)")
            try Task.checkCancellation()
            guard ticket == generation else { return }
            if let id = result.stream.id, id != video.id { throw PlaybackError.unavailable }
            isLive = result.stream.liveNow ?? (video.lecture.liveNow == true)
            let fields: [(String, [String?])] = [
                // Prefer lecture slides on a fresh playback session.
                // Keep presentation first before URL deduplication.
                ("Presentation", [result.stream.playlistUrlPres]),
                ("Combined", [result.stream.hlsUrl, result.stream.playlistUrl]),
                ("Camera", [result.stream.playlistUrlCam])
            ]
            var seen = Set<URL>()
            sources = fields.compactMap { name, values in
                for value in values {
                    guard let value, !value.isEmpty,
                          let url = URL(string: value.replacingOccurrences(of: "quality", with: ""), relativeTo: TUMAPI.base)?.absoluteURL,
                          url.scheme?.lowercased() == "https", url.host != nil,
                          url.user == nil, url.password == nil, seen.insert(url).inserted else { continue }
                    return PlaybackSource(title: name, url: url)
                }
                return nil
            }
            guard let source = sources.first else { throw PlaybackError.unavailable }
            let resume = resumeKey.map { UserDefaults.standard.double(forKey: $0) } ?? 0
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            await select(source, at: isLive ? 0 : resume)
        } catch is CancellationError {
            return
        } catch {
            if ticket == generation { self.error = error.localizedDescription }
        }
    }

    func select(_ source: PlaybackSource, at time: Double? = nil) async {
        generation += 1
        let ticket = generation
        let current = player.currentTime().seconds
        let position = time ?? (current.isFinite && current >= 0 ? current : elapsed)
        player.pause()
        pendingSeek = nil
        resuming = false
        setBuffering(false)
        loading = true
        error = nil
        defer { if ticket == generation { loading = false } }
        let allCookies = source.url.isFileURL ? [] : await TUMAPI.dataStore.httpCookieStore.allCookies()
        guard !Task.isCancelled, ticket == generation else { return }
        // Only cookies scoped to the media origin are made available to AVFoundation.
        let host = source.url.host?.lowercased() ?? ""
        let cookies = allCookies.filter { cookie in
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            let path = source.url.path
            let pathMatches = path == cookie.path || (path.hasPrefix(cookie.path) && (cookie.path.hasSuffix("/") || path.dropFirst(cookie.path.count).first == "/"))
            return (domain == host || (cookie.domain.hasPrefix(".") && host.hasSuffix("." + domain))) && pathMatches && (cookie.expiresDate.map { $0 > Date() } ?? true)
        }
        let asset = AVURLAsset(url: source.url, options: source.url.isFileURL ? nil : [AVURLAssetHTTPCookiesKey: cookies])
        let item = AVPlayerItem(asset: asset)
        // AVKit uses the item's external metadata for the system Now Playing UI.
        let title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.value = nowPlayingTitle as NSString
        title.extendedLanguageTag = "und"
        let artist = AVMutableMetadataItem()
        artist.identifier = .commonIdentifierArtist
        artist.value = nowPlayingCourse as NSString
        artist.extendedLanguageTag = "und"
        item.externalMetadata = [title, artist]
        if !source.url.isFileURL {
            // Give recordings a larger buffer; keep live lectures closer to real time.
            item.preferredForwardBufferDuration = isLive ? 8 : 25
            item.preferredPeakBitRate = quality.bitRate
        }
        pendingSeek = !isLive && position > 0 && position.isFinite ? position : nil
        player.replaceCurrentItem(with: item)
        selected = source
        player.defaultRate = speed
        setBuffering(true)
        // Do not play the beginning of a recording and then seek again: prepare
        // the saved position first, and let AVPlayer build a sufficient buffer.
        if pendingSeek == nil { player.play() }
    }

    func update() {
        guard let item = player.currentItem else { return }
        if item.status == .failed {
            player.pause()
            setBuffering(false)
            // Do not display raw errors that might contain private signed URLs.
            if error == nil { error = "Native playback failed. The stream may have expired, be unavailable, or require renewed TUM sign-in. Try reloading the lecture." }
            return
        }
        setBuffering(item.status == .unknown || pendingSeek != nil || resuming || player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
        let length = item.duration.seconds
        duration = length.isFinite && length > 0 ? length : 0
        if item.status == .readyToPlay, let target = pendingSeek {
            pendingSeek = nil
            resuming = true
            let ticket = generation
            let seconds = duration > 0 ? min(target, max(0, duration - 1)) : target
            player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                        toleranceBefore: CMTime(seconds: 0.5, preferredTimescale: 600),
                        toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600)) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.generation == ticket else { return }
                    self.resuming = false
                    self.player.defaultRate = self.speed
                    self.player.play()
                }
            }
            return
        }
        let now = player.currentTime().seconds
        if now.isFinite && now >= 0 { elapsed = now }
        if !isLive && item.status == .readyToPlay && pendingSeek == nil && !resuming && Int(elapsed) / 15 != savedSecond {
            savedSecond = Int(elapsed) / 15
            persist()
        }
    }

    func seek(_ seconds: Double) {
        guard !isLive, seconds.isFinite else { return }
        let target = min(max(0, seconds), duration > 0 ? duration : max(0, seconds))
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }
    func skip(_ delta: Double) {
        let now = player.currentTime().seconds
        seek((now.isFinite && now >= 0 ? now : elapsed) + delta)
    }
    func changeSpeed(_ value: Float) {
        guard value.isFinite else { return }
        // Integer ticks eliminate accumulated rounding errors from repeated +/-.
        let ticks = Int((min(2, max(0.5, value)) * 20).rounded())
        let rate = Float(ticks) / 20
        speed = rate
        UserDefaults.standard.set(ticks, forKey: "player.speedTicks")
        player.defaultRate = rate
        if player.timeControlStatus != .paused && !resuming { player.play() }
    }
    func persist() {
        guard !isLive, pendingSeek == nil, !resuming, elapsed.isFinite, let resumeKey else { return }
        UserDefaults.standard.set(duration > 0 && elapsed >= duration - 2 ? 0 : elapsed, forKey: resumeKey)
    }
    func stop() {
        generation += 1
        loadTask?.cancel()
        loadTask = nil
        monitorTask?.cancel()
        monitorTask = nil
        sessionKey = nil
        if let item = player.currentItem, item.status == .readyToPlay, pendingSeek == nil, !resuming {
            let now = player.currentTime().seconds
            if now.isFinite && now >= 0 { elapsed = now }
            persist()
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        pendingSeek = nil
        resuming = false
        selected = nil
        sources = []
        loading = false
        error = nil
        setBuffering(false)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

private struct SystemVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    var onPiPChanged: (Bool) -> Void
    var onPiPFailed: () -> Void
    var restoreLecture: (@escaping (Bool) -> Void) -> Void
    func makeCoordinator() -> Coordinator {
        Coordinator(player: player, onPiPChanged: onPiPChanged, onPiPFailed: onPiPFailed, restoreLecture: restoreLecture)
    }
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.delegate = context.coordinator
        controller.showsPlaybackControls = true
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.updatesNowPlayingInfoCenter = true
        controller.videoGravity = .resizeAspect
        return controller
    }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
        context.coordinator.onPiPChanged = onPiPChanged
        context.coordinator.onPiPFailed = onPiPFailed
        context.coordinator.restoreLecture = restoreLecture
    }

    @MainActor final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        let player: AVPlayer
        var onPiPChanged: (Bool) -> Void
        var onPiPFailed: () -> Void
        var restoreLecture: (@escaping (Bool) -> Void) -> Void
        init(player: AVPlayer, onPiPChanged: @escaping (Bool) -> Void, onPiPFailed: @escaping () -> Void,
             restoreLecture: @escaping (@escaping (Bool) -> Void) -> Void) {
            self.player = player; self.onPiPChanged = onPiPChanged
            self.onPiPFailed = onPiPFailed; self.restoreLecture = restoreLecture
        }

        // AVKit may otherwise dismiss its own presentation on PiP start.
        // Our lecture cover is the playback owner and must remain alive.
        func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(_ playerViewController: AVPlayerViewController) -> Bool { false }

        func playerViewControllerDidStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
            onPiPChanged(true)
        }
        func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
            onPiPChanged(false)
        }
        func playerViewController(_ playerViewController: AVPlayerViewController, failedToStartPictureInPictureWithError error: Error) {
            onPiPFailed()
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
            preservePlayback(playerViewController, coordinator)
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
            preservePlayback(playerViewController, coordinator)
        }

        // The lecture cover remains presented while PiP is active. Restore that
        // same controller rather than opening a new lecture or replacing its item.
        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
            guard player.currentItem != nil else { completionHandler(false); return }
            restoreLecture { [weak playerViewController] restored in
                completionHandler(restored && playerViewController?.viewIfLoaded?.window != nil)
            }
        }

        private func preservePlayback(_ controller: AVPlayerViewController, _ transition: UIViewControllerTransitionCoordinator) {
            let item = player.currentItem
            let shouldPlay = player.timeControlStatus != .paused
            transition.animate(alongsideTransition: nil) { [weak self, weak controller] _ in
                guard let self, let controller, let item, self.player.currentItem === item else { return }
                if controller.player !== self.player { controller.player = self.player }
                if shouldPlay && self.player.timeControlStatus == .paused { self.player.play() }
            }
        }
    }
}

struct PlayerScreen: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) var dismiss
    @EnvironmentObject private var window: CampusWindow
    @ObservedObject var playback: NativePlayback
    @EnvironmentObject private var downloads: DownloadStore
    @State private var showDownloads = false
    @State private var showCustomSpeed = false
    @State private var pipActive = false
    @State private var browseRequested = false
    @State private var browsingMoodle = false
    @State private var pipNotice: String?
    let video: Video
    let moodle: MoodleBrowserModel
    private let speeds: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]

    var body: some View {
        ZStack {
        NavigationStack {
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ZStack {
                            Color.black
                            SystemVideoPlayer(player: playback.player, onPiPChanged: { active in
                                pipActive = active
                                if active && browseRequested {
                                    browseRequested = false
                                    pipNotice = nil
                                    browsingMoodle = true
                                }
                            }, onPiPFailed: {
                                browseRequested = false
                                pipNotice = "Picture in Picture could not start. Try the player’s PiP control again."
                            }, restoreLecture: { completion in
                                // Do not discard an active PDF/Markup presentation.
                                guard moodle.preview == nil || !browsingMoodle else {
                                    completion(false)
                                    return
                                }
                                browsingMoodle = false
                                browseRequested = false
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { completion(true) }
                            })
                            if playback.loading || playback.buffering {
                                ProgressView(playback.loading ? "Loading lecture…" : "Buffering…")
                                    .tint(.white).foregroundStyle(.white)
                                    .padding(12).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
                                    .allowsHitTesting(false)
                            }
                            if let error = playback.error {
                                VStack(spacing: 10) {
                                    Image(systemName: "exclamationmark.triangle").font(.title2)
                                    Text(error).font(.footnote).multilineTextAlignment(.center)
                                    Button("Retry") { load(force: true) }.buttonStyle(.borderedProminent)
                                }.foregroundStyle(.white).padding(16).frame(maxWidth: .infinity, maxHeight: .infinity).background(.black.opacity(0.90))
                            }
                        }
                        .frame(height: min(geometry.size.width * 9 / 16, geometry.size.height * 0.72))
                        .background(.black)

                        CampusPlayerLectureNotes(video: video, playback: playback, scope: downloads.scope) { url, page in
                            let file = CampusStudyPDF.file(at: url)
                            CampusPageRequest.request(file.url, page: page)
                            moodle.preview = file
                            browsingMoodle = true
                        }
                            .padding(.horizontal)
                        Divider().padding(.horizontal)

                        VStack(alignment: .leading, spacing: 13) {
                            Text(video.lecture.title).font(.title2.bold())
                            Text(video.courseName).font(.subheadline).foregroundStyle(.secondary)
                            if AVPictureInPictureController.isPictureInPictureSupported() {
                                Button {
                                    if pipActive {
                                        browseRequested = false; pipNotice = nil; browsingMoodle = true
                                    } else {
                                        browseRequested = true
                                        pipNotice = "Tap the PiP icon in the video controls. Moodle will open when the floating video starts."
                                    }
                                } label: { Label("Browse Moodle in PiP", systemImage: "pip") }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(playback.selected == nil || playback.error != nil)
                                if let pipNotice {
                                    HStack {
                                        Text(pipNotice).font(.caption).foregroundStyle(.secondary)
                                        if browseRequested {
                                            Button("Cancel") { browseRequested = false; self.pipNotice = nil }.font(.caption)
                                        }
                                    }
                                }
                            }
                            HStack {
                                if playback.isLive {
                                    Label("LIVE", systemImage: "dot.radiowaves.left.and.right").font(.caption.bold()).foregroundStyle(.red)
                                } else {
                                    Button { playback.skip(-10) } label: { Image(systemName: "gobackward.10").font(.title2) }.accessibilityLabel("Back 10 seconds")
                                    Button { playback.skip(10) } label: { Image(systemName: "goforward.10").font(.title2) }.accessibilityLabel("Forward 10 seconds")
                                }
                                Spacer()
                                Menu {
                                    ForEach(speeds, id: \.self) { value in
                                        Button { playback.changeSpeed(value) } label: {
                                            if value == playback.speed { Label(speedText(value), systemImage: "checkmark") }
                                            else { Text(speedText(value)) }
                                        }
                                    }
                                    Divider()
                                    Button { showCustomSpeed = true } label: {
                                        Label("Custom speed…", systemImage: "slider.horizontal.3")
                                    }
                                } label: { Label(speedText(playback.speed), systemImage: "speedometer") }
                            }.buttonStyle(.bordered).disabled(playback.selected == nil || playback.error != nil)

                            if playback.selected?.url.isFileURL == false {
                                Menu {
                                    ForEach(StreamQuality.allCases) { mode in
                                        Button { playback.changeQuality(mode) } label: {
                                            if mode == playback.quality { Label(mode.title, systemImage: "checkmark") }
                                            else { Text(mode.title) }
                                        }
                                    }
                                } label: {
                                    Label("Quality: " + playback.quality.title, systemImage: "gearshape")
                                }.buttonStyle(.bordered)
                                Text(playback.quality.detail + " · Actual quality depends on the available stream variants.")
                                    .font(.caption).foregroundStyle(.secondary)
                                if downloads.activeVideo != nil {
                                    Label("A download is running. Cancel it in Library if streaming stalls.", systemImage: "arrow.down.circle")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            if playback.sources.count > 1 {
                                Menu {
                                    ForEach(playback.sources) { source in
                                        Button { Task { await playback.select(source) } } label: {
                                            if source == playback.selected { Label(source.title, systemImage: "checkmark") }
                                            else { Text(source.title) }
                                        }
                                    }
                                } label: {
                                    Label(playback.selected?.title ?? "Video source", systemImage: "rectangle.on.rectangle")
                                }.buttonStyle(.bordered)
                            }

                            HStack {
                                Button { store.toggle(video) } label: {
                                    Label(store.isSaved(video) ? "Saved" : "Save", systemImage: store.isSaved(video) ? "bookmark.fill" : "bookmark")
                                }.buttonStyle(.bordered)
                                ShareLink(item: video.watchURL) { Label("Share", systemImage: "square.and.arrow.up") }.buttonStyle(.bordered)
                            }
                            if video.lecture.liveNow != true {
                                Button { showDownloads = true } label: {
                                    Label(downloads.localURL(for: video) != nil ? "Downloaded" : "Download", systemImage: downloads.localURL(for: video) != nil ? "checkmark.circle.fill" : "arrow.down.circle")
                                }.buttonStyle(.bordered)
                            }
                            if playback.error != nil {
                                Button("Sign in again") {
                                    dismiss()
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { window.showLogin = true }
                                }.buttonStyle(.bordered)
                            }
                            Label("Native iOS video • TUM Live", systemImage: "play.rectangle").font(.caption).foregroundStyle(.secondary)
                            if AVPictureInPictureController.isPictureInPictureSupported() {
                                Label("Start PiP with the video controls, then browse Moodle without closing the lecture. Lock the screen to keep listening.", systemImage: "pip")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else {
                                Label("Lock the screen to keep listening.", systemImage: "headphones")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.horizontal)
                        Divider().padding(.horizontal)
                        Text("More lectures").font(.headline).padding(.horizontal)
                        ForEach(Array(store.videos.filter { $0.courseSlug == video.courseSlug && $0.id != video.id }.prefix(8))) { next in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(next.lecture.title).font(.subheadline.bold())
                                Text(next.courseName).font(.caption).foregroundStyle(.secondary)
                            }.padding(.horizontal)
                        }
                    }.padding(.bottom)
                }
            }.navigationTitle("Now watching").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .allowsHitTesting(!browsingMoodle)
        .accessibilityHidden(browsingMoodle)
        if browsingMoodle {
            // Keep the original AVPlayerViewController mounted behind this
            // opaque sibling; presenting Moodle never destroys the player.
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Button {
                        browsingMoodle = false
                    } label: { Label("Return to lecture", systemImage: "play.rectangle") }
                    Spacer()
                    if pipActive {
                        Label("PiP active", systemImage: "pip.fill").font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal).padding(.vertical, 8).background(.bar)
                Divider()
                MoodleScreen(model: moodle, onCampus: { browsingMoodle = false })
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(uiColor: .systemBackground))
                .zIndex(1)
        }
        }
        .sheet(isPresented: $showDownloads) { DownloadOptionsView(video: video) }
        .sheet(isPresented: $showCustomSpeed) {
            CustomSpeedSheet(playback: playback)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .onAppear { load() }
    }

    private func load(force: Bool = false) {
        playback.begin(video: video, api: store.api, scope: downloads.scope, localURL: downloads.localURL(for: video), force: force)
    }
    private func speedText(_ value: Float) -> String { "\(value.formatted(.number.precision(.fractionLength(2))))×" }
}


private struct CustomSpeedSheet: View {
    @ObservedObject var playback: NativePlayback
    @Environment(\.dismiss) private var dismiss
    private var ticks: Int { Int((playback.speed * 20).rounded()) }
    private var speedLabel: String {
        "\(playback.speed.formatted(.number.precision(.fractionLength(2))))×"
    }
    private func setTicks(_ value: Int) {
        playback.changeSpeed(Float(min(40, max(10, value))) / 20)
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                Text(speedLabel)
                    .font(.system(size: 48, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .accessibilityLabel("Playback speed \(speedLabel)")
                HStack(spacing: 20) {
                    Button { setTicks(ticks - 1) } label: {
                        Image(systemName: "minus.circle.fill").font(.title)
                    }.disabled(ticks <= 10).accessibilityLabel("Decrease speed by 0.05")
                    Slider(value: Binding(get: { Double(ticks) }, set: { setTicks(Int($0.rounded())) }), in: 10...40, step: 1)
                        .accessibilityLabel("Playback speed")
                        .accessibilityValue(speedLabel)
                    Button { setTicks(ticks + 1) } label: {
                        Image(systemName: "plus.circle.fill").font(.title)
                    }.disabled(ticks >= 40).accessibilityLabel("Increase speed by 0.05")
                }
                HStack {
                    Text("0.50×")
                    Spacer()
                    Text("2.00×")
                }.font(.caption).foregroundStyle(.secondary)
                Text("Adjust by 0.05×. Changes apply immediately and your speed is remembered.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Reset to 1.00×") { setTicks(20) }.buttonStyle(.bordered)
                Spacer(minLength: 0)
            }.padding(24)
                .navigationTitle("Custom playback speed")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}


@MainActor private struct CampusPlayerLectureNotes: View {
    let video: Video
    @ObservedObject var playback: NativePlayback
    let scope: String
    var openSlides: (URL, Int) -> Void = { _, _ in }
    @ObservedObject private var notes = CampusLectureTextStore.shared
    @AppStorage("lectureNotes.expanded") private var expanded = true
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                expanded.toggle()
            } label: {
                HStack {
                    Label("Lecture notes", systemImage: "note.text").font(.headline).foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(expanded ? "Hide lecture notes" : "Show lecture notes")
            if expanded {
                HStack {
                    Button {
                        let time = playback.player.currentTime().seconds
                        guard time.isFinite, time >= 0, time < Double(Int.max) else { return }
                        let n = Int(time)
                        var stamp = "[" + String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60) + "]"
                        if let slides = CampusReadingPosition.shared.recent {
                            stamp += " · " + CampusTimestamps.slideTitle(slides.title) + " p. \(slides.page + 1)"
                            CampusTimestamps.remember(title: slides.title, url: slides.url)
                        }
                        let old = notes.text(video.id, scope: scope)
                        notes.set(old + (old.isEmpty || old.hasSuffix("\n") ? "" : "\n") + stamp + " ", lectureID: video.id, scope: scope, video: video)
                    } label: { Label("Timestamp", systemImage: "clock") }
                    .buttonStyle(.bordered)
                    Spacer()
                    CampusLectureNoteHistory(lectureID: video.id, scope: scope)
                }
                TextEditor(text: notes.binding(video, scope: scope))
                    .frame(minHeight: 180)
                    .padding(5)
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.25)))
                let stamps = CampusTimestamps.parse(notes.text(video.id, scope: scope))
                if !stamps.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(stamps) { stamp in
                                Menu {
                                    Button { seek(stamp.seconds) } label: { Label("Jump to \(stamp.time)", systemImage: "play.circle") }
                                    if let slides = stamp.slides, let url = CampusTimestamps.url(for: slides) {
                                        Button { openSlides(url, stamp.page - 1) } label: { Label("Open \(slides) p. \(stamp.page)", systemImage: "doc.richtext") }
                                        Button { seek(stamp.seconds); openSlides(url, stamp.page - 1) } label: { Label("Both", systemImage: "rectangle.split.2x1") }
                                    }
                                } label: {
                                    Label(stamp.slides == nil ? stamp.time : "\(stamp.time) · p. \(stamp.page)", systemImage: stamp.slides == nil ? "clock" : "doc.richtext")
                                        .font(.caption)
                                } primaryAction: { seek(stamp.seconds) }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                    Text("Tap a timestamp to jump there. Hold it to open the linked slide page.").font(.caption2).foregroundStyle(.secondary)
                }
                if let warning = notes.warning {
                    Text(warning).font(.caption).foregroundStyle(.red)
                } else {
                    Text("Saved automatically · USB sync when enabled").font(.caption).foregroundStyle(.secondary)
                }
            }
        }.padding(.vertical, 8)
            .task(id: video.id) { notes.register([video], scope: scope) }
    }
    private func seek(_ seconds: Int) {
        playback.player.seek(to: CMTime(seconds: Double(seconds), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }
}

/// "[0:12:34] · Slides p. 5" lines in lecture notes. The slide link itself
/// is remembered on this device, the text syncs as written.
@MainActor enum CampusTimestamps {
    struct Stamp: Identifiable {
        let id: Int
        let seconds: Int
        let time: String
        let slides: String?
        let page: Int
    }
    private static let key = "CampusTimestamps.slides"
    static func slideTitle(_ title: String) -> String {
        title.replacingOccurrences(of: "]", with: ")").replacingOccurrences(of: "\n", with: " ")
    }
    static func remember(title: String, url: URL) {
        var map = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        map[slideTitle(title)] = url.path
        if map.count > 300 { map = Dictionary(uniqueKeysWithValues: map.prefix(300).map { ($0.key, $0.value) }) }
        UserDefaults.standard.set(map, forKey: key)
    }
    static func url(for title: String) -> URL? {
        guard let path = (UserDefaults.standard.dictionary(forKey: key) as? [String: String])?[title],
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }
    static func parse(_ text: String) -> [Stamp] {
        guard let pattern = try? NSRegularExpression(pattern: #"\[(\d+):(\d{2}):(\d{2})\](?: · (.+?) p\. (\d+))?"#) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return pattern.matches(in: text, range: range).prefix(60).enumerated().compactMap { (index, match) -> Stamp? in
            func group(_ i: Int) -> String? { Range(match.range(at: i), in: text).map { String(text[$0]) } }
            guard let h = group(1).flatMap(Int.init), let m = group(2).flatMap(Int.init), let s = group(3).flatMap(Int.init), m < 60, s < 60 else { return nil }
            let time = h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
            return Stamp(id: index, seconds: h * 3600 + m * 60 + s, time: time, slides: group(4), page: group(5).flatMap(Int.init) ?? 1)
        }
    }
}
