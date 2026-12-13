import AppKit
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
    private var skipTarget: Double?
    private var skipDate = Date.distantPast
    private var sessionKey: String?
    private var loadTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?

    init() {
        player.automaticallyWaitsToMinimizeStalling = true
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
        guard !isLive, player.currentItem?.status == .readyToPlay else { return }
        let now = player.currentTime().seconds
        let base = Date().timeIntervalSince(skipDate) < 0.55 ? (skipTarget ?? now) : now
        let target = min(max(0, (base.isFinite ? base : elapsed) + delta), duration > 0 ? duration : .greatestFiniteMagnitude)
        skipTarget = target
        skipDate = Date()
        player.currentItem?.cancelPendingSeeks()
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: CMTime(seconds: 0.25, preferredTimescale: 600),
                    toleranceAfter: CMTime(seconds: 0.25, preferredTimescale: 600))
    }
    func changeSpeed(_ value: Float) {
        guard value.isFinite else { return }
        let ticks = Int((min(2, max(0.5, value)) * 20).rounded())
        speed = Float(ticks) / 20
        UserDefaults.standard.set(ticks, forKey: "player.speedTicks")
        player.defaultRate = speed
        if player.timeControlStatus != .paused && !resuming { player.play() }
    }
    func persist() {
        guard !isLive, pendingSeek == nil, !resuming, elapsed.isFinite, let resumeKey else { return }
        UserDefaults.standard.set(duration > 0 && elapsed >= duration - 2 ? 0 : elapsed, forKey: resumeKey)
    }
    func stop() {
        skipTarget = nil; skipDate = .distantPast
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
    }
}


struct MacVideoSurface: NSViewRepresentable {
    let player: AVPlayer
    var active: Bool
    var skip: (Double) -> Void
    var onPiPChanged: (Bool) -> Void
    var onPiPFailed: () -> Void
    var restoreLecture: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        view.allowsPictureInPicturePlayback = true
        view.pictureInPictureDelegate = context.coordinator
        view.videoGravity = .resizeAspect
        context.coordinator.view = view
        context.coordinator.active = active
        context.coordinator.skip = skip
        context.coordinator.onPiPChanged = onPiPChanged
        context.coordinator.onPiPFailed = onPiPFailed
        context.coordinator.restoreLecture = restoreLecture
        context.coordinator.start()
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
        context.coordinator.active = active
        context.coordinator.skip = skip
        context.coordinator.onPiPChanged = onPiPChanged
        context.coordinator.onPiPFailed = onPiPFailed
        context.coordinator.restoreLecture = restoreLecture
    }
    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) { coordinator.stop() }

    final class Coordinator: NSObject, AVPlayerViewPictureInPictureDelegate {
        weak var view: AVPlayerView?
        var onPiPChanged: ((Bool) -> Void)?
        var onPiPFailed: (() -> Void)?
        var restoreLecture: (() -> Void)?
        func playerViewShouldAutomaticallyDismissAtPicture(inPictureStart playerView: AVPlayerView) -> Bool { false }
        func playerViewDidStartPicture(inPicture playerView: AVPlayerView) { onPiPChanged?(true) }
        func playerViewDidStopPicture(inPicture playerView: AVPlayerView) { onPiPChanged?(false) }
        func playerView(_ playerView: AVPlayerView, failedToStartPictureInPictureWithError error: Error) { onPiPFailed?() }
        func playerView(_ playerView: AVPlayerView, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
            restoreLecture?()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak playerView] in
                completionHandler(playerView?.window != nil && playerView?.player?.currentItem != nil)
            }
        }
        var active = false
        var skip: ((Double) -> Void)?
        private var monitor: Any?
        func start() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.active, let view = self.view,
                      let window = view.window, event.window === window,
                      let responder = window.firstResponder as? NSView,
                      responder === view || responder.isDescendant(of: view),
                      !(responder is NSTextView),
                      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return event }
                if event.keyCode == 123 { self.skip?(-10); return nil }
                if event.keyCode == 124 { self.skip?(10); return nil }
                return event
            }
        }
        func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
        deinit { stop() }
    }
}
