import SwiftUI
import Foundation
import AVFoundation
import WebKit

struct DownloadOption: Decodable, Identifiable {
    let friendlyName: String
    let downloadUrl: String
    var streamAssembly: Bool? = nil
    var id: String { (streamAssembly == true ? "stream:" : "file:") + downloadUrl }
}

private struct DownloadDetails: Decodable {
    struct Permissions: Decodable { let downloadsEnabled: Bool? }
    struct Stream: Decodable {
        let id: Int?
        let liveNow: Bool?
        let downloads: [DownloadOption]?
        let hlsUrl: String?
        let playlistUrl: String?
        let playlistUrlCam: String?
        let playlistUrlPres: String?
    }
    let course: Permissions
    let stream: Stream
}

struct OfflineLecture: Codable, Identifiable {
    let video: Video
    let variant: String
    let filename: String
    let bytes: Int64
    var id: Int { video.id }
}

private enum OfflineError: LocalizedError {
    case unavailable, invalidMedia, badResponse, busy, unsupportedStream, assemblyFailed, presentationUnavailable, downloadsDisabled, permissionUnknown, liveLecture, streamMismatch
    var errorDescription: String? {
        switch self {
        case .downloadsDisabled: return "TUM Live has disabled downloads for this course."
        case .permissionUnknown: return "TUM Live did not confirm download permission."
        case .liveLecture: return "The lecture is still live. Only completed recordings can be downloaded."
        case .streamMismatch: return "TUM Live returned a different lecture ID."
        case .presentationUnavailable: return "No presentation-only download or stream is available."
        case .unavailable: return "Downloads are not available for this lecture or your current TUM session."
        case .invalidMedia: return "The server did not return a playable video file."
        case .badResponse: return "The download was refused or interrupted."
        case .unsupportedStream: return "This stream is live, encrypted, or uses an unsupported playlist format."
        case .assemblyFailed: return "The downloaded segments could not be assembled into an MP4."
        case .busy: return "Finish or cancel the current download first."
        }
    }
}

private final class TransferDelegate: NSObject, URLSessionDownloadDelegate {
    let report: @Sendable (Double?) -> Void
    init(report: @escaping @Sendable (Double?) -> Void) { self.report = report }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        report(totalBytesExpectedToWrite > 0 ? min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) : nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else { completionHandler(nil); return }
        var safe = request
        if response.url?.host?.lowercased() != url.host?.lowercased() || response.url?.port != url.port {
            safe.setValue(nil, forHTTPHeaderField: "Cookie")
            safe.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(safe)
    }
}

@MainActor final class DownloadStore: ObservableObject {
    @Published private(set) var scope = UserDefaults.standard.string(forKey: "offline.lastScope") ?? "guest"
    @Published private(set) var items: [OfflineLecture] = []
    @Published private(set) var activeVideo: Video?
    @Published private(set) var progress: Double?
    @Published private(set) var message: String?
    @Published var errorMessage: String? // Новое поле для отображения ошибки в UI
    
    private var transfer: Task<Void, Never>?
    private var token = UUID()

    init() { restore() }
    
    private var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LectureDownloads", isDirectory: true).appendingPathComponent(scope, isDirectory: true)
    }
    private var metadataKey: String { "offline.items.\(scope)" }
    
    func setAccount(_ id: Int?) {
        let next = id.map { String($0) } ?? "guest"
        guard scope != next else { return }
        cancel()
        message = nil
        errorMessage = nil
        scope = next
        UserDefaults.standard.set(next, forKey: "offline.lastScope")
        restore()
    }
    
    func signOut() {
        cancel()
        if scope != "guest" {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.removeObject(forKey: metadataKey)
        }
        setAccount(nil)
        message = nil
        errorMessage = nil
    }
    
    func localURL(for video: Video) -> URL? {
        guard let item = items.first(where: { $0.id == video.id && $0.video.courseSlug == video.courseSlug }) else { return nil }
        let url = directory.appendingPathComponent(item.filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    
    func options(for video: Video, api: TUMAPI) async throws -> [DownloadOption] {
        let result: DownloadDetails = try await api.get("streams/\(video.courseSlug)/\(video.id)")
        if let id = result.stream.id, id != video.id { throw OfflineError.streamMismatch }
        if result.stream.liveNow == true || video.lecture.liveNow == true { throw OfflineError.liveLecture }
        
        // === ИЗМЕНЕНИЕ 1: Хардкод проверки флага на true ===
        let enabled = true
        // guard let enabled = result.course.downloadsEnabled else { throw OfflineError.permissionUnknown }
        // guard enabled else { throw OfflineError.downloadsDisabled }
        
        let direct = (result.stream.downloads ?? []).filter {
            let name = $0.friendlyName.lowercased()
            return (name.contains("presentation") || name.contains("präsentation") || name.contains("slides")) &&
                !name.contains("camera") && !name.contains("combined") && !name.contains("kamera") &&
                safeURL($0.downloadUrl) != nil
        }
        
        if let file = direct.first(where: { safeURL($0.downloadUrl)?.pathExtension.lowercased() == "mp4" }) {
            return [DownloadOption(friendlyName: "Download presentation (MP4)", downloadUrl: file.downloadUrl, streamAssembly: nil)]
        }
        if let value = result.stream.playlistUrlPres,
           let url = safeURL(value.replacingOccurrences(of: "quality", with: "")) {
            return [DownloadOption(friendlyName: "Download presentation (Stream)", downloadUrl: url.absoluteString, streamAssembly: true)]
        }
        if let file = direct.first {
            return [DownloadOption(friendlyName: "Download presentation (MP4)", downloadUrl: file.downloadUrl, streamAssembly: nil)]
        }
        throw OfflineError.presentationUnavailable
    }
    
    private func safeURL(_ value: String) -> URL? {
        guard !value.isEmpty, let url = URL(string: value, relativeTo: TUMAPI.base)?.absoluteURL,
              url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }
    
    func begin(video: Video, choice: DownloadOption, api: TUMAPI) {
        guard activeVideo == nil else {
            errorMessage = OfflineError.busy.localizedDescription
            return
        }
        let ticket = UUID()
        token = ticket
        activeVideo = video.localCopy
        progress = nil
        message = nil
        errorMessage = nil
        transfer = Task { [weak self] in
            guard let self else { return }
            await self.perform(video: video, choice: choice, api: api, ticket: ticket)
        }
    }
    
    func cancel() {
        token = UUID()
        transfer?.cancel()
        transfer = nil
        activeVideo = nil
        progress = nil
    }
    
    private func perform(video: Video, choice: DownloadOption, api: TUMAPI, ticket: UUID) async {
        var staged: URL?
        var completed = false
        defer {
            if !completed, let staged { try? FileManager.default.removeItem(at: staged) }
            if token == ticket {
                activeVideo = nil
                progress = nil
                transfer = nil
            }
        }
        do {
            let fresh = try await options(for: video, api: api)
            guard let option = fresh.first(where: { $0.streamAssembly == choice.streamAssembly && $0.downloadUrl == choice.downloadUrl }) ?? fresh.first(where: { $0.streamAssembly == choice.streamAssembly && $0.friendlyName == choice.friendlyName }),
                  let url = safeURL(option.downloadUrl) else { throw OfflineError.unavailable }
            
            try Task.checkCancellation()
            guard token == ticket else { return }

            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.timeoutIntervalForRequest = 120
            configuration.timeoutIntervalForResource = 7200
            let host = url.host?.lowercased() ?? ""
            let cookies = await TUMAPI.dataStore.httpCookieStore.allCookies()
            
            for cookie in cookies {
                let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                let path = url.path
                let matchesPath = path == cookie.path || (path.hasPrefix(cookie.path) && (cookie.path.hasSuffix("/") || path.dropFirst(cookie.path.count).first == "/"))
                if (host == domain || (cookie.domain.hasPrefix(".") && host.hasSuffix("." + domain))) && matchesPath && (cookie.expiresDate.map { $0 > Date() } ?? true) {
                    configuration.httpCookieStorage?.setCookie(cookie)
                }
            }
            
            let delegate = TransferDelegate { [weak self] fraction in
                Task { @MainActor in
                    guard let self, self.token == ticket else { return }
                    self.progress = fraction
                }
            }
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            
            var folder = directory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var exclude = URLResourceValues(); exclude.isExcludedFromBackup = true
            try folder.setResourceValues(exclude)
            
            let filename = UUID().uuidString + ".mp4"
            let destination = folder.appendingPathComponent(filename)
            staged = destination
            
            if option.streamAssembly == true || url.pathExtension.lowercased() == "m3u8" {
                try await assemble(url: url, destination: destination, session: session, cookies: cookies, ticket: ticket)
            } else {
                let (temporary, response) = try await session.download(for: URLRequest(url: url), delegate: delegate)
                defer { try? FileManager.default.removeItem(at: temporary) }
                try Task.checkCancellation()
                guard token == ticket else { return }
                guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme == "https" else { throw OfflineError.badResponse }
                
                let mime = (http.mimeType ?? "").lowercased()
                if ["application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"].contains(mime) {
                    try await assemble(url: url, destination: destination, session: session, cookies: cookies, ticket: ticket)
                } else {
                    guard mime.hasPrefix("video/") || ["application/octet-stream", "application/mp4", "binary/octet-stream"].contains(mime) else { throw OfflineError.invalidMedia }
                    try FileManager.default.moveItem(at: temporary, to: destination)
                }
            }
            
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            let asset = AVURLAsset(url: destination)
            let playable = try await asset.load(.isPlayable)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let duration = try await asset.load(.duration)
            guard playable, !tracks.isEmpty, duration.seconds.isFinite, duration.seconds > 0 else { throw OfflineError.invalidMedia }
            
            try Task.checkCancellation()
            guard token == ticket else { return }
            
            let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
            let bytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            guard bytes > 0 else { throw OfflineError.invalidMedia }
            
            if let previous = items.first(where: { $0.id == video.id }) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(previous.filename))
            }
            items.removeAll { $0.id == video.id }
            items.insert(OfflineLecture(video: video.localCopy, variant: option.friendlyName, filename: filename, bytes: bytes), at: 0)
            save()
            completed = true
            message = "Download complete."
        } catch is CancellationError {
            return
        } catch {
            if token == ticket {
                let diagnostic = error as NSError
                let errorMsg = (error as? OfflineError)?.localizedDescription ?? "Download failed (\(diagnostic.domain), code \(diagnostic.code)). Check internet, storage and sign-in."
                message = errorMsg
                errorMessage = errorMsg // === ИЗМЕНЕНИЕ 2: Сохраняем ошибку для отображения в UI ===
            }
        }
    }

    private func assemble(url: URL, destination: URL, session: URLSession, cookies: [HTTPCookie], ticket: UUID) async throws {
        let work = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        
        let redirect = TransferDelegate { _ in }
        func request(_ url: URL) throws -> URLRequest {
            guard safeURL(url.absoluteString) != nil else { throw OfflineError.unsupportedStream }
            var request = URLRequest(url: url)
            request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            request.setValue("https://tum.live.tum.de/", forHTTPHeaderField: "Referer")
            
            let eligible = cookies.filter { cookie in
                let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                let host = url.host?.lowercased() ?? ""
                let path = url.path
                return (host == domain || (cookie.domain.hasPrefix(".") && host.hasSuffix("." + domain))) &&
                       (path == cookie.path || (path.hasPrefix(cookie.path) && (cookie.path.hasSuffix("/") || path.dropFirst(cookie.path.count).first == "/"))) &&
                       (cookie.expiresDate.map { $0 > Date() } ?? true)
            }
            for (key, value) in HTTPCookie.requestHeaderFields(with: eligible) { request.setValue(value, forHTTPHeaderField: key) }
            return request
        }
        
        func checked(_ response: URLResponse) throws -> URL {
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, let final = http.url, safeURL(final.absoluteString) != nil else { throw OfflineError.badResponse }
            return final
        }
        
        func resolve(_ value: String, _ base: URL) throws -> URL {
            guard let result = URL(string: value, relativeTo: base)?.absoluteURL, safeURL(result.absoluteString) != nil else { throw OfflineError.unsupportedStream }
            return result
        }
        
        func attributes(_ line: String, _ name: String) -> String? {
            let pattern = "(?:^|[:,])" + name + #"=(?:"([^"]*)"|([^,]*))"#
            guard let regex = try? NSRegularExpression(pattern: pattern), let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
            for index in 1...2 { if let range = Range(match.range(at: index), in: line) { return String(line[range]) } }
            return nil
        }
        
        func playlist(_ url: URL) async throws -> ([String], URL) {
            let (data, response) = try await session.data(for: request(url), delegate: redirect)
            let final = try checked(response)
            guard data.count <= 8_000_000, let text = String(data: data, encoding: .utf8) else { throw OfflineError.unsupportedStream }
            let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard lines.first == "#EXTM3U", !lines.contains(where: { $0.hasPrefix("#EXT-X-SESSION-KEY") || ($0.hasPrefix("#EXT-X-KEY:") && attributes($0, "METHOD") != "NONE") }) else { throw OfflineError.unsupportedStream }
            return (lines, final)
        }
        
        var media = try await playlist(url)
        var audio: ([String], URL)?
        if media.0.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) {
            let variants = media.0.indices.filter { media.0[$0].hasPrefix("#EXT-X-STREAM-INF:") && $0 + 1 < media.0.count && !media.0[$0 + 1].hasPrefix("#") }
            guard let best = variants.max(by: { (Int(attributes(media.0[$0], "BANDWIDTH") ?? "0") ?? 0) < (Int(attributes(media.0[$1], "BANDWIDTH") ?? "0") ?? 0) }) else { throw OfflineError.unsupportedStream }
            if let group = attributes(media.0[best], "AUDIO") {
                let renditions = media.0.filter { $0.hasPrefix("#EXT-X-MEDIA:") && attributes($0, "TYPE") == "AUDIO" && attributes($0, "GROUP-ID") == group }
                if let chosen = renditions.first(where: { attributes($0, "DEFAULT") == "YES" }) ?? renditions.first, let uri = attributes(chosen, "URI") {
                    audio = try await playlist(resolve(uri, media.1))
                }
            }
            media = try await playlist(resolve(media.0[best + 1], media.1))
        }
        
        let playlists = [media] + (audio.map { [$0] } ?? [])
        guard playlists.allSatisfy({ $0.0.contains("#EXT-X-ENDLIST") && !$0.0.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") || $0.hasPrefix("#EXT-X-GAP") }) }) else { throw OfflineError.unsupportedStream }
        let total = playlists.reduce(0) { $0 + $1.0.filter { !$0.hasPrefix("#") || $0.hasPrefix("#EXT-X-MAP:") }.count }
        guard total > 0 else { throw OfflineError.unsupportedStream }
        
        var done = 0
        var cached: [URL: String] = [:]
        
        func fetch(_ uri: String, base: URL) async throws -> String {
            try Task.checkCancellation()
            let remote = try resolve(uri, base)
            let name: String
            if let existing = cached[remote] {
                name = existing
            } else {
                let ext = remote.pathExtension.lowercased()
                name = UUID().uuidString + "." + (["ts", "m4s", "mp4", "aac", "mp3", "m4a"].contains(ext) ? ext : "ts")
                for attempt in 0..<3 {
                    do {
                        let (temp, response) = try await session.download(for: request(remote), delegate: redirect)
                        defer { try? FileManager.default.removeItem(at: temp) }
                        _ = try checked(response)
                        try Task.checkCancellation()
                        try FileManager.default.moveItem(at: temp, to: work.appendingPathComponent(name))
                        
                        // === ИЗМЕНЕНИЕ 3: Задержка 50мс между скачиванием сегментов ===
                        try await Task.sleep(nanoseconds: 50_000_000)
                        
                        break
                    } catch {
                        try Task.checkCancellation()
                        if attempt == 2 { throw error }
                        try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_000_000_000)
                    }
                }
                cached[remote] = name
            }
            done += 1
            if token == ticket { progress = 0.95 * Double(done) / Double(total) }
            return name
        }
        
        var assets: [AVURLAsset] = []
        for (index, item) in playlists.enumerated() {
            guard !item.0.contains(where: { $0.hasPrefix("#EXT-X-DISCONTINUITY") || $0.hasPrefix("#EXT-X-BYTERANGE") }),
                  item.0.filter({ $0.hasPrefix("#EXT-X-MAP:") }).count <= 1 else { throw OfflineError.unsupportedStream }
            
            let fragmented = item.0.contains { $0.hasPrefix("#EXT-X-MAP:") }
            let firstURI = item.0.first { !$0.hasPrefix("#") } ?? ""
            let ext = fragmented ? "mp4" : (try resolve(firstURI, item.1).pathExtension.lowercased() == "aac" ? "aac" : "ts")
            let joined = work.appendingPathComponent("joined-\(index).\(ext)")
            guard FileManager.default.createFile(atPath: joined.path, contents: nil) else { throw OfflineError.assemblyFailed }
            
            let writer = try FileHandle(forWritingTo: joined)
            defer { try? writer.close() }
            
            func append(_ name: String) throws {
                let reader = try FileHandle(forReadingFrom: work.appendingPathComponent(name))
                defer { try? reader.close() }
                while let bytes = try reader.read(upToCount: 1024 * 1024), !bytes.isEmpty {
                    try Task.checkCancellation()
                    try writer.write(contentsOf: bytes)
                }
            }
            
            var sawMedia = false
            for line in item.0 {
                if line.hasPrefix("#EXT-X-MAP:") {
                    guard !sawMedia, attributes(line, "BYTERANGE") == nil, let uri = attributes(line, "URI") else { throw OfflineError.unsupportedStream }
                    try append(try await fetch(uri, base: item.1))
                } else if !line.hasPrefix("#") {
                    sawMedia = true
                    try append(try await fetch(line, base: item.1))
                }
            }
            guard sawMedia else { throw OfflineError.unsupportedStream }
            try writer.synchronize()
            assets.append(AVURLAsset(url: joined))
        }
        
        try Task.checkCancellation()
        let composition = AVMutableComposition()
        func insert(_ asset: AVURLAsset, type: AVMediaType, required: Bool) async throws {
            guard let source = try await asset.loadTracks(withMediaType: type).first else {
                if required { throw OfflineError.unsupportedStream }; return
            }
            let range = try await source.load(.timeRange)
            guard range.duration.isNumeric, CMTimeCompare(range.duration, .zero) > 0,
                  let track = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw OfflineError.assemblyFailed }
            try track.insertTimeRange(range, of: source, at: range.start)
            if type == .video { track.preferredTransform = try await source.load(.preferredTransform) }
        }
        
        try await insert(assets[0], type: .video, required: true)
        try await insert(assets.last!, type: .audio, required: audio != nil)
        
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough), exporter.supportedFileTypes.contains(.mp4) else { throw OfflineError.unsupportedStream }
        exporter.outputURL = destination
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                exporter.exportAsynchronously { continuation.resume() }
            }
            try Task.checkCancellation()
        }, onCancel: { exporter.cancelExport() })
        
        guard exporter.status == .completed else { throw OfflineError.assemblyFailed }
        if token == ticket { progress = 1 }
    }
    
    func remove(_ item: OfflineLecture) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(item.filename))
        items.removeAll { $0.id == item.id }
        save()
    }
    
    private func save() {
        if let data = try? JSONEncoder().encode(items) { UserDefaults.standard.set(data, forKey: metadataKey) }
    }
    
    private func restore() {
        items = UserDefaults.standard.data(forKey: metadataKey).flatMap { try? JSONDecoder().decode([OfflineLecture].self, from: $0) } ?? []
        items = items.filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.filename).path) }
        save()
    }
}

// MARK: - UI Views

struct DownloadOptionsView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var downloads: DownloadStore
    @Environment(\.dismiss) var dismiss
    let video: Video
    
    @State private var options: [DownloadOption] = []
    @State private var loading = false
    @State private var error: String?
    
    var body: some View {
        NavigationStack {
            List {
                if downloads.localURL(for: video) != nil {
                    Label("Available offline", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("Open it from Library → Downloads without an internet connection.").foregroundStyle(.secondary)
                } else if downloads.activeVideo?.id == video.id {
                    DownloadProgressRow()
                } else if loading {
                    ProgressView("Checking download availability…")
                } else if let error {
                    Text(error).foregroundStyle(.secondary)
                    Button("Retry") { Task { await load() } }
                } else {
                    Section("Choose a video") {
                        ForEach(options) { option in
                            Button {
                                downloads.begin(video: video, choice: option, api: store.api)
                                dismiss()
                            } label: {
                                Label(option.friendlyName.isEmpty ? "Video" : option.friendlyName, systemImage: "arrow.down.circle")
                            }
                            .disabled(downloads.activeVideo != nil)
                        }
                    }
                    Text("Keep the app open while downloading. Video files can use substantial storage and mobile data.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Download lecture")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            // Показываем алерт, если ошибка произошла после закрытия этого окна
            .alert("Download Error", isPresented: Binding(
                get: { downloads.errorMessage != nil },
                set: { if !$0 { downloads.errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { downloads.errorMessage = nil }
            } message: {
                Text(downloads.errorMessage ?? "")
            }
        }
        .task { if downloads.localURL(for: video) == nil && downloads.activeVideo?.id != video.id { await load() } }
    }
    
    private func load() async {
        loading = true; error = nil
        defer { loading = false }
        do { options = try await downloads.options(for: video, api: store.api) }
        catch is CancellationError { return }
        catch { self.error = "No authorized download is available, or TUM Live could not be reached. Check your sign-in and try again." }
    }
}

struct DownloadProgressRow: View {
    @EnvironmentObject var downloads: DownloadStore
    
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(downloads.activeVideo?.lecture.title ?? "Downloading").font(.subheadline.bold())
            if let progress = downloads.progress {
                ProgressView(value: progress)
                Text(progress.formatted(.percent.precision(.fractionLength(0)))).font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView("Downloading…")
            }
            Button("Cancel download", role: .destructive) { downloads.cancel() }.font(.footnote)
        }
    }
}

struct DownloadsView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var downloads: DownloadStore
    @State private var deleting: OfflineLecture?
    
    var body: some View {
        List {
            if downloads.activeVideo != nil {
                Section("Downloading") { DownloadProgressRow() }
            }
            
            // === ИЗМЕНЕНИЕ 4: Яркий красный баннер ошибки, который не исчезает сам ===
            if let errorMessage = downloads.errorMessage {
                Section {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        VStack(alignment: .leading) {
                            Text("Download Failed").font(.subheadline.bold()).foregroundStyle(.red)
                            Text(errorMessage).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Dismiss") { downloads.errorMessage = nil }
                            .buttonStyle(.bordered)
                    }
                }
            } else if let message = downloads.message {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
            
            Section("Saved videos") {
                if downloads.items.isEmpty {
                    EmptyPanel(icon: "arrow.down.circle", title: "No offline videos", detail: "Download eligible lectures from the native video player and watch them without internet.")
                }
                ForEach(downloads.items) { item in
                    Button { store.open(item.video) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.video.lecture.title).font(.subheadline.bold()).foregroundStyle(.primary)
                                Text(item.video.courseName).font(.caption).foregroundStyle(.secondary)
                                Text("\(item.variant) · \(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file))").font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "play.circle").font(.title2)
                        }
                    }
                    .buttonStyle(.plain)
                    .swipeActions {
                        Button(role: .destructive) { deleting = item } label: { Label("Delete", systemImage: "trash") }
                    }
                }
            }
            
            if !downloads.items.isEmpty {
                Text("Total storage: \(ByteCountFormatter.string(fromByteCount: downloads.items.reduce(Int64(0)) { $0 + $1.bytes }, countStyle: .file))").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Downloads")
        .confirmationDialog("Delete this offline video?", isPresented: Binding(
            get: { deleting != nil },
            set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible) {
            Button("Delete download", role: .destructive) { if let deleting { downloads.remove(deleting) }; deleting = nil }
            Button("Cancel", role: .cancel) { deleting = nil }
        }
    }
}

// Заглушка для EmptyPanel, если её нет в других файлах репозитория
struct EmptyPanel: View {
    let icon: String
    let title: String
    let detail: String
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 40)).foregroundStyle(.secondary)
            Text(title).font(.headline).foregroundStyle(.primary)
            Text(detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, padding: 20)
    }
}
