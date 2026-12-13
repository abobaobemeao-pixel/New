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
    case unavailable, invalidMedia, badResponse, busy, http(Int)
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Downloads are not available for this lecture or your current TUM session."
        case .invalidMedia: return "The server did not return a playable video file."
        case .badResponse: return "The download was refused or interrupted. Try signing in again or retry later."
        case .busy: return "Finish or cancel the current download first."
        case .http(let code): return "TUM Live download returned HTTP \(code). Check sign-in or retry."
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

// Delegate callbacks and continuation setup run on the main queue.
private final class OfflineHLS: NSObject, AVAssetDownloadDelegate, @unchecked Sendable {
    private var location: URL?
    private var completion: CheckedContinuation<URL, Error>?
    private let report: @Sendable (Double?) -> Void

    init(report: @escaping @Sendable (Double?) -> Void) { self.report = report }

    @MainActor func save(url: URL, title: String, cookies: [HTTPCookie]) async throws -> URL {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: url, options: [AVURLAssetHTTPCookiesKey: cookies])
        let configuration = URLSessionConfiguration.background(withIdentifier: "de.lecturestream.hls." + UUID().uuidString)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = false
        let session = AVAssetDownloadURLSession(configuration: configuration, assetDownloadDelegate: self, delegateQueue: .main)
        defer { session.finishTasksAndInvalidate() }
        let task = session.makeAssetDownloadTask(downloadConfiguration: AVAssetDownloadConfiguration(asset: asset, title: title))
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        }, onCancel: { task.cancel() })
    }

    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, willDownloadTo location: URL) {
        self.location = location
    }
    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, didFinishDownloadingTo location: URL) {
        self.location = location
    }
    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, didLoad timeRange: CMTimeRange,
                    totalTimeRangesLoaded loadedTimeRanges: [NSValue], timeRangeExpectedToLoad: CMTimeRange) {
        let total = timeRangeExpectedToLoad.duration.seconds
        let loaded = loadedTimeRanges.reduce(0.0) { $0 + $1.timeRangeValue.duration.seconds }
        if total.isFinite, total > 0, loaded.isFinite { report(min(0.99, max(0, loaded / total))) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let completion else { return }
        self.completion = nil
        if let error {
            if let location { try? FileManager.default.removeItem(at: location) }
            completion.resume(throwing: error)
        } else if let location {
            completion.resume(returning: location)
        } else {
            completion.resume(throwing: OfflineError.invalidMedia)
        }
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
    private nonisolated static func packageSize(_ url: URL) throws -> Int64 {
        guard let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { throw OfflineError.invalidMedia }
        var bytes: Int64 = 0
        for case let file as URL in files {
            let info = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if info.isRegularFile == true { bytes += Int64(info.fileSize ?? 0) }
        }
        return bytes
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
            let destination: URL
            var packagePath: String?
            if playlist {
                guard let final = http.url, safeURL(final.absoluteString) != nil else { throw OfflineError.badResponse }
                let eligible = session.configuration.httpCookieStorage?.cookies(for: final) ?? []
                let downloader = OfflineHLS(report: delegate.report)
                destination = try await downloader.save(url: final, title: video.lecture.title, cookies: eligible)
                staged = destination
                let path = destination.resolvingSymlinksInPath().path
                guard path.hasPrefix(home.path + "/"), destination.pathExtension == "movpkg" else { throw OfflineError.invalidMedia }
                packagePath = String(path.dropFirst(home.path.count + 1))
            } else {
                destination = folder.appendingPathComponent(UUID().uuidString + ".mp4")
                staged = destination
                try FileManager.default.moveItem(at: temporary, to: destination)
            }
            try Task.checkCancellation()
            guard token == ticket else { return }
            if !playlist {
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
            }
            let asset = AVURLAsset(url: destination)
            let playable = try await asset.load(.isPlayable)
            if !playlist {
                let tracks = try await asset.loadTracks(withMediaType: .video)
                guard !tracks.isEmpty else { throw OfflineError.invalidMedia }
            }
            let duration = try await asset.load(.duration)
            guard playable, duration.seconds.isFinite, duration.seconds > 0 else { throw OfflineError.invalidMedia }
            try Task.checkCancellation()
            guard token == ticket else { return }
            let bytes: Int64
            if playlist {
                guard asset.assetCache?.isPlayableOffline == true else { throw OfflineError.invalidMedia }
                bytes = try await Task.detached(priority: .utility) { try Self.packageSize(destination) }.value
                try Task.checkCancellation()
                guard token == ticket else { return }
            } else {
                let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
                bytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            }
            guard bytes > 0 else { throw OfflineError.invalidMedia }
            if let previous = items.first(where: { $0.id == video.id }), let old = storedURL(previous), old != destination { try? FileManager.default.removeItem(at: old) }
            items.removeAll { $0.id == video.id }
            items.insert(OfflineLecture(video: video.localCopy, variant: option.friendlyName, filename: destination.lastPathComponent, bytes: bytes, packagePath: packagePath), at: 0)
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
                Text(progress.formatted(.percent.precision(.fractionLength(0)))).font(.caption).foregroundStyle(.secondary)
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
