import SwiftUI
import Foundation
import AVFoundation
import WebKit

struct DownloadOption: Decodable, Identifiable {
    let friendlyName: String
    let downloadUrl: String
    var id: String { downloadUrl }
    var presentation = false
    init(friendlyName: String, downloadUrl: String, presentation: Bool = false) {
        self.friendlyName = friendlyName
        self.downloadUrl = downloadUrl
        self.presentation = presentation
    }
    private enum CodingKeys: String, CodingKey { case friendlyName, downloadUrl, downloadURL }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        friendlyName = try c.decodeIfPresent(String.self, forKey: .friendlyName) ?? "Video"
        if let url = try c.decodeIfPresent(String.self, forKey: .downloadUrl) { downloadUrl = url }
        else { downloadUrl = try c.decode(String.self, forKey: .downloadURL) }
    }
}
private struct DownloadDetails: Decodable {
    struct Permissions: Decodable { let downloadsEnabled: Bool? }
    struct Stream: Decodable { let id: Int?; let liveNow: Bool?; let downloads: [DownloadOption]?; let playlistUrlPres: String? }
    let course: Permissions
    let stream: Stream
}
struct OfflineLecture: Codable, Identifiable {
    let video: Video
    let variant: String
    let filename: String
    let bytes: Int64
    var packagePath: String? = nil
    var id: Int { video.id }
}
private enum OfflineError: LocalizedError {
    case busy, unavailable, invalidMedia, badResponse, unsupportedStream, assemblyFailed, presentationUnavailable, liveLecture, streamMismatch
    case remuxFailed(Int32), http(Int), invalidPlaylist, incompletePlaylist
    var errorDescription: String? {
        switch self {
        case .busy: return "Finish or cancel the current download first."
        case .remuxFailed(let code): return "MP4 conversion failed (FFmpeg code \(code)). The recording may be incomplete or unsupported."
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
    @Published private(set) var failedVideo: Video?
    private var failedChoice: DownloadOption?
    func retry(api: TUMAPI) {
        guard let video = failedVideo, let choice = failedChoice else { return }
        begin(video: video, choice: choice, api: api)
    }
    func clearFailure() { failedVideo = nil; failedChoice = nil; message = nil }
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
        clearFailure()
        scope = next
        UserDefaults.standard.set(next, forKey: "offline.lastScope")
        restore()
    }
    func signOut() {
        cancel()
        if scope != "guest" {
            for item in items where item.packagePath != nil {
                if let url = storedURL(item) { try? FileManager.default.removeItem(at: url) }
            }
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.removeObject(forKey: metadataKey)
        }
        setAccount(nil)
        clearFailure()
    }
    // AVFoundation owns the package location. Keep a container-relative path
    // because the absolute sandbox prefix can change after an app update.
    private var home: URL { URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).resolvingSymlinksInPath() }
    private func storedURL(_ item: OfflineLecture) -> URL? {
        guard let path = item.packagePath else { return directory.appendingPathComponent(item.filename) }
        let url = home.appendingPathComponent(path).resolvingSymlinksInPath()
        guard url.path.hasPrefix(home.path + "/"), url.pathExtension == "movpkg" else { return nil }
        return url
    }
    func localURL(for video: Video) -> URL? {
        guard let item = items.first(where: { $0.id == video.id && $0.video.courseSlug == video.courseSlug }) else { return nil }
        guard let url = storedURL(item) else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    func options(for video: Video, api: TUMAPI) async throws -> [DownloadOption] {
        let result: DownloadDetails = try await api.get("streams/\(video.courseSlug)/\(video.id)")
        guard result.course.downloadsEnabled == true, result.stream.liveNow != true, video.lecture.liveNow != true,
              result.stream.id == nil || result.stream.id == video.id else { throw OfflineError.unavailable }
        var options = (result.stream.downloads ?? []).filter { safeURL($0.downloadUrl) != nil }
        if let value = result.stream.playlistUrlPres, let url = presentationURL(value),
           !options.contains(where: { safeURL($0.downloadUrl) == url }) {
            options.append(DownloadOption(friendlyName: "Presentation (offline)", downloadUrl: url.absoluteString, presentation: true))
        }
        guard !options.isEmpty else { throw OfflineError.unavailable }
        return options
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
    func begin(video: Video, choice: DownloadOption, api: TUMAPI) {
        guard activeVideo == nil else { message = OfflineError.busy.localizedDescription; return }
        let ticket = UUID()
        token = ticket
        activeVideo = video.localCopy
        progress = nil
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
    private func perform(video: Video, choice: DownloadOption, api: TUMAPI, ticket: UUID) async {
        var staged: URL?
        var completed = false
        defer {
            if !completed, let staged { try? FileManager.default.removeItem(at: staged) }
            if token == ticket { activeVideo = nil; progress = nil; transfer = nil }
        }
        do {
            // Recheck server permission and resolve a fresh link immediately before transfer.
            let fresh = try await options(for: video, api: api)
            guard let option = fresh.first(where: { $0.downloadUrl == choice.downloadUrl }) ?? fresh.first(where: { $0.presentation == choice.presentation && $0.friendlyName == choice.friendlyName }),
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
            try Task.checkCancellation()
            guard token == ticket else { return }
            let delegate = TransferDelegate { [weak self] fraction in
                Task { @MainActor in
                    guard let self, self.token == ticket else { return }
                    self.progress = fraction
                }
            }
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            var request = URLRequest(url: url)
            request.setValue(TUMAPI.base.absoluteString + "/", forHTTPHeaderField: "Referer")
            let (temporary, response) = try await session.download(for: request, delegate: delegate)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try Task.checkCancellation()
            guard token == ticket else { return }
            guard let http = response as? HTTPURLResponse, http.url?.scheme == "https" else { throw OfflineError.badResponse }
            guard http.statusCode == 200 else { throw OfflineError.http(http.statusCode) }
            let mime = (http.mimeType ?? "").lowercased()
            let handle = try FileHandle(forReadingFrom: temporary)
            let prefix = try handle.read(upToCount: 4096) ?? Data()
            try handle.close()
            let playlist = prefix.starts(with: Data("#EXTM3U".utf8))
            if playlist {
                progress = nil
            } else {
                // Some download servers send generic or missing MIME types. Reject
                // HTML/login responses, then let AVFoundation validate actual media.
                guard !mime.contains("html"), !mime.contains("json"),
                  mime.hasPrefix("video/") || mime.isEmpty || ["application/octet-stream", "application/mp4", "binary/octet-stream", "text/plain", "application/force-download"].contains(mime) else { throw OfflineError.invalidMedia }
            }
            var folder = directory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var exclude = URLResourceValues(); exclude.isExcludedFromBackup = true
            try folder.setResourceValues(exclude)
            let filename = UUID().uuidString + ".mp4"
            let destination = folder.appendingPathComponent(filename)
            staged = destination
            if playlist {
                try await assemble(url: url, destination: destination, session: session, cookies: cookies, ticket: ticket, initial: (temporary, http))
            } else {
                try FileManager.default.moveItem(at: temporary, to: destination)
            }
            try Task.checkCancellation()
            guard token == ticket else { return }
            #if os(iOS)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
            #endif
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
            if let previous = items.first(where: { $0.id == video.id }), let old = storedURL(previous), old != destination { try? FileManager.default.removeItem(at: old) }
            items.removeAll { $0.id == video.id }
            items.insert(OfflineLecture(video: video.localCopy, variant: option.friendlyName, filename: filename, bytes: bytes), at: 0)
            save()
            completed = true
            message = "Download complete."
        } catch {
            if token == ticket && !Task.isCancelled {
                // Avoid leaking signed URLs in error messages.
                failedVideo = video.localCopy
                failedChoice = choice
                let ns = error as NSError
                message = (error as? OfflineError)?.localizedDescription ?? (error as? APIError)?.localizedDescription ?? "Download failed (\(ns.domain == NSURLErrorDomain ? "network" : "file/media") error \(ns.code)). Check connection, storage and sign-in."
            }
        }
    }
    private func assemble(url: URL, destination: URL, session: URLSession, cookies: [HTTPCookie], ticket: UUID, initial: (URL, HTTPURLResponse)) async throws {
        let work = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        
        let redirect = TransferDelegate { _ in }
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
        
        func playlist(_ url: URL, first: (URL, HTTPURLResponse)? = nil) async throws -> ([String], URL) {
            let data: Data
            let response: URLResponse
            if let first {
                data = try Data(contentsOf: first.0, options: .mappedIfSafe)
                response = first.1
            } else {
                (data, response) = try await session.data(for: request(url), delegate: redirect)
            }
            let final = try checked(response)
            guard data.count <= 8_000_000, let text = String(data: data, encoding: .utf8) else { throw OfflineError.unsupportedStream }
            let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard lines.first == "#EXTM3U" else { throw OfflineError.invalidPlaylist }
            guard !lines.contains(where: { $0.hasPrefix("#EXT-X-SESSION-KEY") || ($0.hasPrefix("#EXT-X-KEY:") && attributes($0, "METHOD") != "NONE") }) else { throw OfflineError.unsupportedStream }
            return (lines, final)
        }
        
        var media = try await playlist(url, first: initial)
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
        try await Self.remux(inputs: inputs, destination: destination)
        if token == ticket { progress = 1 }
    }

    // The local-only FFmpeg library runs off the UI actor. Calling it from the
    // current task lets its packet loop observe cancellation before cleanup.
    nonisolated static func remux(inputs: [URL], destination: URL) async throws {
        guard (1...2).contains(inputs.count), inputs.allSatisfy({ $0.isFileURL }),
              destination.isFileURL else { throw OfflineError.invalidMedia }
        try Task.checkCancellation()
        let audio: String? = inputs.count == 2 ? inputs[1].path : nil
        let result = CSRemux(inputs[0].path, audio, destination.path) { Task.isCancelled ? 1 : 0 }
        try Task.checkCancellation()
        guard result >= 0 else { throw OfflineError.remuxFailed(result) }
    }

    func remove(_ item: OfflineLecture) {
        if let url = storedURL(item) { try? FileManager.default.removeItem(at: url) }
        items.removeAll { $0.id == item.id }
        save()
    }
    private func save() {
        if let data = try? JSONEncoder().encode(items) { UserDefaults.standard.set(data, forKey: metadataKey) }
    }
    private func restore() {
        items = UserDefaults.standard.data(forKey: metadataKey).flatMap { try? JSONDecoder().decode([OfflineLecture].self, from: $0) } ?? []
        items = items.filter { item in storedURL(item).map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
        save()
    }
}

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
                } else if downloads.failedVideo?.id == video.id {
                    Text(downloads.message ?? "Download failed").foregroundStyle(.secondary)
                    Button("Retry download") { downloads.retry(api: store.api) }
                    Button("Choose another download") { downloads.clearFailure() }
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
                            } label: { Label(option.friendlyName.isEmpty ? "Video" : option.friendlyName, systemImage: "arrow.down.circle") }
                            .disabled(downloads.activeVideo != nil)
                        }
                    }
                    Text("Keep the app open while downloading. Video files can use substantial storage and mobile data.").font(.footnote).foregroundStyle(.secondary)
                }
            }.navigationTitle("Download lecture").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }.task(id: downloads.activeVideo?.id == video.id || downloads.failedVideo?.id == video.id) {
            if downloads.localURL(for: video) == nil && downloads.activeVideo?.id != video.id && downloads.failedVideo?.id != video.id { await load() }
        }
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
                Text(progress >= 0.95 && progress < 1 ? "Preparing MP4…" : progress.formatted(.percent.precision(.fractionLength(0)))).font(.caption).foregroundStyle(.secondary)
            } else { ProgressView("Downloading…") }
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
            if downloads.activeVideo != nil { Section("Downloading") { DownloadProgressRow() } }
            if let failed = downloads.failedVideo {
                Section("Failed download") {
                    Text(failed.lecture.title).font(.headline)
                    Text(downloads.message ?? "Download failed").font(.caption).foregroundStyle(.secondary)
                    Button("Retry") { downloads.retry(api: store.api) }.disabled(downloads.activeVideo != nil)
                    Button("Dismiss", role: .destructive) { downloads.clearFailure() }
                }
            } else if let message = downloads.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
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
                    }.buttonStyle(.plain)
                    .swipeActions { Button(role: .destructive) { deleting = item } label: { Label("Delete", systemImage: "trash") } }
                }
            }
            if !downloads.items.isEmpty {
                Text("Total storage: \(ByteCountFormatter.string(fromByteCount: downloads.items.reduce(Int64(0)) { $0 + $1.bytes }, countStyle: .file))").font(.footnote).foregroundStyle(.secondary)
            }
        }.navigationTitle("Downloads")
            .confirmationDialog("Delete this offline video?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button("Delete download", role: .destructive) { if let deleting { downloads.remove(deleting) }; deleting = nil }
                Button("Cancel", role: .cancel) { deleting = nil }
            }
    }
}
