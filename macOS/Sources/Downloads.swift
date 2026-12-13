import SwiftUI
import Foundation
import AVFoundation
import WebKit

struct DownloadOption: Decodable, Identifiable {
    let friendlyName: String
    let downloadUrl: String
    var id: String { downloadUrl }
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
    struct Stream: Decodable { let id: Int?; let liveNow: Bool?; let downloads: [DownloadOption]? }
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
    case unavailable, invalidMedia, badResponse, busy, http(Int), playlist
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Downloads are not available for this lecture or your current TUM session."
        case .invalidMedia: return "The server did not return a playable video file."
        case .badResponse: return "The download was refused or interrupted. Try signing in again or retry later."
        case .busy: return "Finish or cancel the current download first."
        case .http(let code): return "TUM Live download returned HTTP \(code). Check sign-in or retry."
        case .playlist: return "This option returns an HLS playlist, not a downloadable video. Choose an authorized MP4 option if available."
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
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LectureStreamMac/Downloads", isDirectory: true).appendingPathComponent(scope, isDirectory: true)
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
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.removeObject(forKey: metadataKey)
        }
        setAccount(nil)
        clearFailure()
    }
    func localURL(for video: Video) -> URL? {
        guard let item = items.first(where: { $0.id == video.id && $0.video.courseSlug == video.courseSlug }) else { return nil }
        let url = directory.appendingPathComponent(item.filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    func options(for video: Video, api: TUMAPI) async throws -> [DownloadOption] {
        let result: DownloadDetails = try await api.get("streams/\(video.courseSlug)/\(video.id)")
        guard result.course.downloadsEnabled == true, result.stream.liveNow != true,
              result.stream.id == nil || result.stream.id == video.id else { throw OfflineError.unavailable }
        let options = (result.stream.downloads ?? []).filter { safeURL($0.downloadUrl) != nil }
        guard !options.isEmpty else { throw OfflineError.unavailable }
        return options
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
            guard let option = fresh.first(where: { $0.downloadUrl == choice.downloadUrl }) ?? fresh.first(where: { $0.friendlyName == choice.friendlyName }),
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
            let (temporary, response) = try await session.download(for: URLRequest(url: url), delegate: delegate)
            try Task.checkCancellation()
            guard token == ticket else { return }
            guard let http = response as? HTTPURLResponse, http.url?.scheme == "https" else { throw OfflineError.badResponse }
            guard http.statusCode == 200 else { throw OfflineError.http(http.statusCode) }
            let mime = (http.mimeType ?? "").lowercased()
            let handle = try FileHandle(forReadingFrom: temporary)
            let prefix = try handle.read(upToCount: 4096) ?? Data()
            try handle.close()
            if http.url?.pathExtension.lowercased() == "m3u8" || mime.contains("mpegurl") || prefix.starts(with: Data("#EXTM3U".utf8)) {
                throw OfflineError.playlist
            }
            // Some download servers send generic or missing MIME types. Reject
            // HTML/login responses, then let AVFoundation validate actual media.
            guard !mime.contains("html"), !mime.contains("json"),
                  mime.hasPrefix("video/") || mime.isEmpty || ["application/octet-stream", "application/mp4", "binary/octet-stream", "text/plain", "application/force-download"].contains(mime) else { throw OfflineError.invalidMedia }
            var folder = directory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var exclude = URLResourceValues(); exclude.isExcludedFromBackup = true
            try folder.setResourceValues(exclude)
            let filename = UUID().uuidString + ".mp4"
            let destination = folder.appendingPathComponent(filename)
            try FileManager.default.moveItem(at: temporary, to: destination)
            staged = destination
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
            if let previous = items.first(where: { $0.id == video.id }) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(previous.filename)) }
            items.removeAll { $0.id == video.id }
            items.insert(OfflineLecture(video: video.localCopy, variant: option.friendlyName, filename: filename, bytes: bytes), at: 0)
            save()
            completed = true
            message = "Download complete."
        } catch is CancellationError {
            return
        } catch {
            if token == ticket {
                // Avoid leaking signed URLs in error messages.
                failedVideo = video.localCopy
                failedChoice = choice
                let ns = error as NSError
                message = (error as? OfflineError)?.localizedDescription ?? (error as? APIError)?.localizedDescription ?? "Download failed (\(ns.domain == NSURLErrorDomain ? "network" : "file/media") error \(ns.code)). Check connection, storage and sign-in."
            }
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

