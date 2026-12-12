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
private struct PlaybackSource: Identifiable, Hashable {
    let title: String
    let url: URL
    var id: String { title }
}
private enum PlaybackError: LocalizedError {
    case unavailable
    var errorDescription: String? { "TUM Live did not return a playable video URL for this lecture. Check your enrollment and sign-in, or try again later." }
}

@MainActor private final class NativePlayback: ObservableObject {
    let player = AVPlayer()
    @Published var sources: [PlaybackSource] = []
    @Published var selected: PlaybackSource?
    @Published var loading = false
    @Published var error: String?
    @Published var speed: Float = 1
    @Published var elapsed: Double = 0
    @Published var duration: Double = 0
    @Published var isLive = false
    @Published var isPlaying = false
    private var resumeKey: String?
    private var pendingSeek: Double?
    private var savedSecond: Int = -1
    private var generation = 0

    func load(video: Video, api: TUMAPI, scope: String, localURL: URL?) async {
        generation += 1
        let ticket = generation
        loading = true
        error = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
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
                ("Combined", [result.stream.hlsUrl, result.stream.playlistUrl]),
                ("Presentation", [result.stream.playlistUrlPres]),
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
        let position = time ?? elapsed
        player.pause()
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
        pendingSeek = !isLive && position > 0 && position.isFinite ? position : nil
        player.replaceCurrentItem(with: item)
        selected = source
        player.defaultRate = speed
        player.playImmediately(atRate: speed)
    }

    func update() {
        guard let item = player.currentItem else { return }
        if item.status == .failed {
            player.pause()
            // Do not display raw errors that might contain private signed URLs.
            error = "Native playback failed. The stream may have expired, be unavailable, or require renewed TUM sign-in. Try reloading the lecture."
            isPlaying = false
            return
        }
        isPlaying = player.timeControlStatus == .playing
        let length = item.duration.seconds
        duration = length.isFinite && length > 0 ? length : 0
        if item.status == .readyToPlay, let target = pendingSeek {
            pendingSeek = nil
            seek(duration > 0 ? min(target, max(0, duration - 1)) : target)
            return
        }
        let now = player.currentTime().seconds
        if now.isFinite && now >= 0 { elapsed = now }
        if !isLive && item.status == .readyToPlay && pendingSeek == nil && Int(elapsed) / 5 != savedSecond {
            savedSecond = Int(elapsed) / 5
            persist()
        }
    }

    func seek(_ seconds: Double) {
        guard !isLive, seconds.isFinite else { return }
        let target = min(max(0, seconds), duration > 0 ? duration : max(0, seconds))
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }
    func skip(_ delta: Double) { seek(elapsed + delta) }
    func changeSpeed(_ value: Float) {
        speed = value
        player.defaultRate = value
        if player.rate != 0 { player.rate = value }
    }
    func persist() {
        guard !isLive, pendingSeek == nil, elapsed.isFinite, let resumeKey else { return }
        UserDefaults.standard.set(duration > 0 && elapsed >= duration - 2 ? 0 : elapsed, forKey: resumeKey)
    }
    func stop() {
        generation += 1
        if let item = player.currentItem, item.status == .readyToPlay, pendingSeek == nil {
            let now = player.currentTime().seconds
            if now.isFinite && now >= 0 { elapsed = now }
            persist()
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

private struct SystemVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = true
        controller.allowsPictureInPicturePlayback = true
        controller.videoGravity = .resizeAspect
        return controller
    }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }
}

struct PlayerScreen: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) var dismiss
    @StateObject private var playback = NativePlayback()
    @EnvironmentObject private var downloads: DownloadStore
    @State private var showDownloads = false
    let video: Video
    private let speeds: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ZStack {
                            Color.black
                            SystemVideoPlayer(player: playback.player)
                            if playback.loading {
                                ProgressView("Loading lecture…").tint(.white).foregroundStyle(.white)
                            }
                            if let error = playback.error {
                                VStack(spacing: 10) {
                                    Image(systemName: "exclamationmark.triangle").font(.title2)
                                    Text(error).font(.footnote).multilineTextAlignment(.center)
                                    Button("Retry") { Task { await load() } }.buttonStyle(.borderedProminent)
                                }.foregroundStyle(.white).padding(16).frame(maxWidth: .infinity, maxHeight: .infinity).background(.black.opacity(0.90))
                            }
                        }
                        .frame(height: min(geometry.size.width * 9 / 16, geometry.size.height * 0.72))
                        .background(.black)

                        VStack(alignment: .leading, spacing: 13) {
                            Text(video.lecture.title).font(.title2.bold())
                            Text(video.courseName).font(.subheadline).foregroundStyle(.secondary)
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
                                } label: { Label(speedText(playback.speed), systemImage: "speedometer") }
                            }.buttonStyle(.bordered).disabled(playback.selected == nil || playback.error != nil)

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
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { store.showLogin = true }
                                }.buttonStyle(.bordered)
                            }
                            Label("Native iOS video • TUM Live", systemImage: "play.rectangle").font(.caption).foregroundStyle(.secondary)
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
        .sheet(isPresented: $showDownloads) { DownloadOptionsView(video: video) }
        .task(id: video.id) { await load() }
        .task {
            while !Task.isCancelled {
                playback.update()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        .onDisappear { playback.stop() }
    }

    private func load() async { await playback.load(video: video, api: store.api, scope: downloads.scope, localURL: downloads.localURL(for: video)) }
    private func speedText(_ value: Float) -> String { "\(value.formatted(.number.precision(.fractionLength(0...2))))×" }
}
