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
    struct Stream: Decodable {
        let id: Int?
        let liveNow: Bool?
        let hlsUrl: String?
        let playlistUrl: String?
        let playlistUrlCam: String?
        let playlistUrlPres: String?
    }
    let stream: Stream
}

struct OfflineLecture: Codable, Identifiable {
    let video: Video
    let variant: String
    let filename: String
    let bytes: Int64
    var id: Int { video.id }
}

enum OfflineError: LocalizedError {
    case unavailable, invalidMedia, badResponse, unsupportedStream, assemblyFailed, presentationUnavailable, liveLecture, streamMismatch
    case missingHelper, remuxFailed(Int32), http(Int), invalidPlaylist, incompletePlaylist
    var errorDescription: String? {
        switch self {
        case .missingHelper: return "The media helper is missing. Reinstall the packaged CampusStream app."
        case .remuxFailed(let code): return "MP4 conversion failed (FFmpeg exit \(code)). The recording may be incomplete or unsupported."
        case .http(let code):
            return code == 401 || code == 403 ? "Access denied (HTTP \(code)). Sign in again and retry." : "Media server returned HTTP \(code)."
        case .invalidPlaylist: return "Expected a video playlist. Check your sign-in and retry."
        case .incompletePlaylist: return "This recording is still being processed. Try again later."
        case .liveLecture: return "The lecture is still live. Only completed recordings can be saved."
        case .streamMismatch: return "TUM Live returned a different lecture ID."
        case .presentationUnavailable: return "No presentation stream is available for this lecture."
        case .unavailable: return "This lecture is not available for offline viewing."
        case .invalidMedia: return "The server did not return a playable video file."
        case .badResponse: return "The download was refused or interrupted."
        case .unsupportedStream: return "This stream uses an unsupported playlist format."
        case .assemblyFailed: return "The downloaded segments could not be assembled into an MP4."
        }
    }
}

private final class TransferDelegate: NSObject, URLSessionTaskDelegate {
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
    @Published private(set) var failedVideo: Video?
    @Published private(set) var errorMessage: String?

    func clearFailure() {
        failedVideo = nil
        errorMessage = nil
    }
    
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
        clearFailure()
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
        clearFailure()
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
        
        // Stream-based offline viewing: Check for available HLS playlist
        if let value = result.stream.playlistUrlPres,
           let url = presentationURL(value) {
            return [DownloadOption(friendlyName: "Save presentation for offline", downloadUrl: url.absoluteString, streamAssembly: true)]
        }
        
        throw OfflineError.presentationUnavailable
    }
    
    // Strip the stream template placeholder only in the path. Signed queries
    // must reach the media server byte-for-byte, including any "quality" key.
    private func presentationURL(_ value: String) -> URL? {
        guard let url = safeURL(value),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.percentEncodedPath = parts.percentEncodedPath
            .replacingOccurrences(of: "/quality/", with: "/")
            .replacingOccurrences(of: "quality", with: "")
        return parts.url
    }

    private func safeURL(_ value: String) -> URL? {
        guard !value.isEmpty, let url = URL(string: value, relativeTo: TUMAPI.base)?.absoluteURL,
              url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }
    
    func retry(api: TUMAPI) {
        guard let video = failedVideo else { return }
        begin(video: video, choice: nil, api: api)
    }

    func begin(video: Video, choice: DownloadOption?, api: TUMAPI) {
        guard activeVideo == nil else { return }
        let ticket = UUID()
        token = ticket
        activeVideo = video.localCopy
        progress = nil
        message = nil
        clearFailure()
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
    
    private func perform(video: Video, choice: DownloadOption?, api: TUMAPI, ticket: UUID) async {
        var staged: URL?
        var completed = false
        var stage = "Checking availability"
        defer {
            if !completed, let staged { try? FileManager.default.removeItem(at: staged) }
            if token == ticket {
                activeVideo = nil
                progress = nil
                transfer = nil
            }
        }
        do {
            try Task.checkCancellation()
            // Use the choice the dialog just validated. Retry resolves a new signed URL.
            let option: DownloadOption
            if let choice { option = choice }
            else {
                guard let fresh = try await options(for: video, api: api).first else { throw OfflineError.unavailable }
                option = fresh
            }
            guard let url = safeURL(option.downloadUrl) else { throw OfflineError.unavailable }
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
            
            try Task.checkCancellation()
            guard token == ticket else { return }
            stage = "Preparing storage"
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            
            var folder = directory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var exclude = URLResourceValues(); exclude.isExcludedFromBackup = true
            try folder.setResourceValues(exclude)
            
            let filename = UUID().uuidString + ".mp4"
            let destination = folder.appendingPathComponent(filename)
            staged = destination
            
            stage = "Downloading presentation"
            try await assemble(url: url, destination: destination, session: session, cookies: cookies, ticket: ticket)
            
            stage = "Checking saved video"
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
            message = "Saved for offline viewing."
        } catch {
            guard token == ticket, !Task.isCancelled else { return }
            let diagnostic = error as NSError
            let cause = (diagnostic.userInfo[NSUnderlyingErrorKey] as? NSError).map { " Underlying error: \($0.domain) (\($0.code))." } ?? ""
            let reason = (error as? OfflineError)?.localizedDescription
                ?? (error as? APIError)?.localizedDescription
                ?? "\(diagnostic.domain) (code \(diagnostic.code)).\(cause)"
            errorMessage = "\(stage) failed. \(reason)"
            failedVideo = video.localCopy
        }
    }

    private func assemble(url: URL, destination: URL, session: URLSession, cookies: [HTTPCookie], ticket: UUID) async throws {
        let work = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        
        let redirect = TransferDelegate()
        func request(_ url: URL) throws -> URLRequest {
            guard safeURL(url.absoluteString) != nil else { throw OfflineError.unsupportedStream }
            var request = URLRequest(url: url)
            request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            request.setValue(TUMAPI.base.absoluteString + "/", forHTTPHeaderField: "Referer")
            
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
            guard let http = response as? HTTPURLResponse, let final = http.url, safeURL(final.absoluteString) != nil else { throw OfflineError.badResponse }
            guard http.statusCode == 200 else { throw OfflineError.http(http.statusCode) }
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
            guard lines.first == "#EXTM3U" else { throw OfflineError.invalidPlaylist }
            guard !lines.contains(where: { $0.hasPrefix("#EXT-X-SESSION-KEY") || ($0.hasPrefix("#EXT-X-KEY:") && attributes($0, "METHOD") != "NONE") }) else { throw OfflineError.unsupportedStream }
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
        guard playlists.allSatisfy({ $0.0.contains("#EXT-X-ENDLIST") }) else { throw OfflineError.incompletePlaylist }
        guard playlists.allSatisfy({ !$0.0.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") || $0.hasPrefix("#EXT-X-GAP") }) }) else { throw OfflineError.unsupportedStream }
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
        
        var inputs: [URL] = []
        for (index, item) in playlists.enumerated() {
            guard item.0.filter({ $0.hasPrefix("#EXT-X-MAP:") }).count <= 1 else { throw OfflineError.unsupportedStream }
            
            let fragmented = item.0.contains { $0.hasPrefix("#EXT-X-MAP:") }
            let firstURI = item.0.first { !$0.hasPrefix("#") } ?? ""
            let firstURL = try resolve(firstURI, item.1)
            let ext = fragmented ? "mp4" : (firstURL.pathExtension.lowercased() == "aac" ? "aac" : "ts")
            let joined = work.appendingPathComponent("joined-\(index).\(ext)")
            guard FileManager.default.createFile(atPath: joined.path, contents: nil) else { throw OfflineError.assemblyFailed }
            
            let writer = try FileHandle(forWritingTo: joined)
            defer { try? writer.close() }
            
            var previous: (url: URL, end: UInt64)?
            func append(_ uri: String, range: String?) async throws {
                let remote = try resolve(uri, item.1)
                let name = try await fetch(uri, base: item.1)
                let reader = try FileHandle(forReadingFrom: work.appendingPathComponent(name))
                defer { try? reader.close() }
                let size = try reader.seekToEnd()
                guard size > 0 else { throw OfflineError.invalidMedia }
                var start: UInt64 = 0
                var count = size
                if let range {
                    let fields = range.split(separator: "@", omittingEmptySubsequences: false)
                    guard let first = fields.first, let length = UInt64(first), length > 0 else { throw OfflineError.unsupportedStream }
                    if fields.count == 2, let offset = UInt64(fields[1]) { start = offset }
                    else if fields.count == 1, let last = previous, last.url == remote { start = last.end }
                    else { throw OfflineError.unsupportedStream }
                    guard start <= size, length <= size - start else { throw OfflineError.invalidMedia }
                    count = length
                    previous = (remote, start + length)
                } else { previous = nil }
                try reader.seek(toOffset: start)
                while count > 0 {
                    try Task.checkCancellation()
                    guard let bytes = try reader.read(upToCount: Int(min(count, 1_048_576))), !bytes.isEmpty else { throw OfflineError.invalidMedia }
                    try writer.write(contentsOf: bytes)
                    count -= UInt64(bytes.count)
                }
            }

            var sawMedia = false
            var pendingRange: String?
            for line in item.0 {
                if line == "#EXT-X-DISCONTINUITY" && sawMedia {
                    throw OfflineError.unsupportedStream
                } else if line.hasPrefix("#EXT-X-MAP:") {
                    guard !sawMedia, let uri = attributes(line, "URI") else { throw OfflineError.unsupportedStream }
                    try await append(uri, range: attributes(line, "BYTERANGE"))
                } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                    guard pendingRange == nil else { throw OfflineError.unsupportedStream }
                    pendingRange = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                } else if !line.hasPrefix("#") {
                    sawMedia = true
                    try await append(line, range: pendingRange)
                    pendingRange = nil
                }
            }
            guard sawMedia, pendingRange == nil else { throw OfflineError.unsupportedStream }
            try writer.synchronize()
            inputs.append(joined)
        }
        
        try Task.checkCancellation()
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ffmpeg")
        try await Self.remux(inputs: inputs, destination: destination, helper: helper)
        if token == ticket { progress = 1 }
    }
    
    // Only local, app-created files reach this process. No playlist URLs or cookies.
    static func remux(inputs: [URL], destination: URL, helper: URL) async throws {
        guard (1...2).contains(inputs.count), inputs.allSatisfy({ $0.isFileURL }),
              destination.isFileURL else { throw OfflineError.invalidMedia }
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw OfflineError.missingHelper }
        var arguments = ["-nostdin", "-hide_banner", "-loglevel", "error", "-n"]
        for input in inputs {
            arguments += ["-protocol_whitelist", "file", "-i", input.path]
        }
        arguments += ["-map", "0:v:0", "-map", inputs.count == 2 ? "1:a:0" : "0:a:0?",
                      "-map_metadata", "-1", "-c", "copy", "-f", "mp4", destination.path]
        let process = Process()
        process.executableURL = helper
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        do {
            while process.isRunning { try await Task.sleep(nanoseconds: 100_000_000) }
            try Task.checkCancellation()
        } catch {
            if process.isRunning { process.terminate() }
            await Task.detached { process.waitUntilExit() }.value
            throw error
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw OfflineError.remuxFailed(process.terminationStatus)
        }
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

struct DownloadProgressRow: View {
    @EnvironmentObject var downloads: DownloadStore
    
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(downloads.activeVideo?.lecture.title ?? "Saving").font(.subheadline.bold()).lineLimit(2)
            if let progress = downloads.progress {
                ProgressView(value: progress)
                Text(progress >= 0.95 ? (progress < 1 ? "Preparing MP4…" : "Checking saved video…") : progress.formatted(.percent.precision(.fractionLength(0)))).font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView("Saving…")
            }
            Button("Cancel", role: .destructive) { downloads.cancel() }.font(.footnote)
        }
    }
}

struct DownloadFailureRow: View {
    @EnvironmentObject private var downloads: DownloadStore
    @EnvironmentObject private var store: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(downloads.failedVideo?.lecture.title ?? "Download failed", systemImage: "exclamationmark.triangle")
                .font(.subheadline.bold()).lineLimit(2)
            Text(downloads.errorMessage ?? "Download failed.").font(.callout).textSelection(.enabled)
            HStack {
                Button("Retry") { downloads.retry(api: store.api) }
                Button("Dismiss") { downloads.clearFailure() }
            }
        }
    }
}
