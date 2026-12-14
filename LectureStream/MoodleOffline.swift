import SwiftUI
import Foundation
import WebKit
import Network
import CryptoKit

struct OfflineMoodleEntry: Codable, Identifiable {
    let url: URL
    var title: String
    var section: String
    var filename: String?
    var bytes: Int64?
    var etag: String?
    var modified: String?
    var digest: String?
    var viewed = false
    var large = false
    var note: MoodleNote?
    var id: String { url.absoluteString }
    var link: MoodleLink { MoodleLink(title: title, url: url, section: section, note: note) }
}
struct OfflineMoodleCourse: Codable, Identifiable {
    let id: String
    let url: URL
    var title: String
    var includeLarge: Bool
    var version = 0
    var lastChecked: Date?
    var entries: [OfflineMoodleEntry] = []
    // Page snapshots preserve the same weekly sections and folder hierarchy offline.
    // Optional for migration from earlier manifests.
    var pages: [String: [OfflineMoodleEntry]]?
}
private enum OfflineSyncError: Error, Equatable { case invalid, unavailable, large, webPage }
private final class MoodleTransferDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let limit: Int64?
    private let lock = NSLock()
    private var exceeded = false
    private var length: Int64?
    init(limit: Int64?) { self.limit = limit }
    var sizeExceeded: Bool { lock.lock(); defer { lock.unlock() }; return exceeded }
    var knownLength: Int64? { lock.lock(); defer { lock.unlock() }; return length }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        lock.lock()
        if totalBytesExpectedToWrite > 0 { length = totalBytesExpectedToWrite }
        let stop = limit.map { totalBytesWritten > $0 || totalBytesExpectedToWrite > $0 } ?? false
        if stop { exceeded = true }
        lock.unlock()
        if stop { downloadTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, Self.fileURL(url), request.httpMethod == "GET" else { completionHandler(nil); return }
        var safe = request
        if response.url?.host != url.host {
            safe.setValue(nil, forHTTPHeaderField: "Cookie")
            safe.setValue(nil, forHTTPHeaderField: "Authorization")
            safe.setValue(nil, forHTTPHeaderField: "If-None-Match")
            safe.setValue(nil, forHTTPHeaderField: "If-Modified-Since")
        }
        completionHandler(safe)
    }
    static func fileURL(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              ["moodle.tum.de", "www.moodle.tum.de"].contains(url.host?.lowercased() ?? "") else { return false }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard !query.contains(where: { ["sesskey", "action", "edit", "delete"].contains($0.name.lowercased()) }) else { return false }
        return url.path.hasPrefix("/pluginfile.php/") || url.path == "/mod/resource/view.php"
    }
}

@MainActor final class MoodleOfflineLibrary: ObservableObject {
    @Published private(set) var courses: [OfflineMoodleCourse] = []
    @Published private(set) var online = true
    @Published private(set) var busy = false
    @Published private(set) var progress = 0.0
    @Published private(set) var status = ""
    @Published private var marks: [String: Bool] = [:]
    private let monitor = NWPathMonitor()
    private var task: Task<Void, Never>?
    private var cancelPage: (() -> Void)?
    private var ticket = UUID()
    private let limit: Int64 = 20_000_000
    private let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CampusStream/MoodleOffline", isDirectory: true)
    private var manifest: URL { root.appendingPathComponent("manifest.json") }
    private var marksFile: URL { root.appendingPathComponent("viewed.json") }
    init() {
        if let data = try? Data(contentsOf: marksFile),
           let saved = try? JSONDecoder().decode([String: Bool].self, from: data) { marks = saved }
        if let data = try? Data(contentsOf: manifest),
           let saved = try? JSONDecoder().decode([OfflineMoodleCourse].self, from: data) { courses = saved }
        var legacy: [String: Bool] = [:]
        for course in courses {
            for item in course.entries where item.viewed {
                legacy[progressKey(item.url, course: course.url)] = true
            }
        }
        for (key, value) in marks {
            legacy[CampusProgress.key("moodle", key)] = value
        }
        CampusProgress.shared.seed(legacy, scope: "moodle")
        monitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            Task { @MainActor in self?.online = connected }
        }
        monitor.start(queue: DispatchQueue(label: "CampusStream.MoodleNetwork"))
    }
    deinit { monitor.cancel() }
    func id(for url: URL) -> String {
        if let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value,
           let value = Int(raw), value > 0 { return String(value) }
        return "invalid"
    }
    func materialKey(_ url: URL) -> String {
        if let fragment = url.fragment, fragment.hasPrefix("campus-note-") {
            return url.path + "?" + (url.query ?? "") + "#" + fragment
        }
        if url.path.hasPrefix("/pluginfile.php/") { return url.path }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let id = query.first(where: { $0.name == "id" })?.value {
            if url.path == "/course/view.php", let section = query.first(where: { $0.name == "section" })?.value,
               let number = Int(section), number >= 0 { return url.path + "?id=" + id + "&section=" + String(number) }
            return url.path + "?id=" + id
        }
        return url.path + "?" + (url.query ?? "")
    }
    private func markKey(_ url: URL, course: URL) -> String { id(for: course) + "|" + materialKey(url) }
    private func navigationCaption(_ title: String) -> Bool {
        let s = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.first.map { "◀◄‹«←".contains($0) } == true ||
               s.last.map { "▶►›»→".contains($0) } == true
    }
    func page(_ url: URL, in course: OfflineMoodleCourse) -> [MoodleLink]? {
        course.pages?[materialKey(url)]?.map { $0.link }.filter { link in
            guard link.isFolder, link.url.path == "/course/section.php" else { return true }
            return url.path == "/course/view.php" && !navigationCaption(link.title)
        }
    }
    // Hide legacy navigation in flat search results without removing files.
    func materialsForDisplay(in course: OfflineMoodleCourse) -> [MoodleLink] {
        let rootKeys = page(course.url, in: course).map { Set($0.map { materialKey($0.url) }) }
        return course.entries.map { $0.link }.filter { link in
            guard link.isFolder, link.url.path == "/course/section.php" else { return true }
            if let rootKeys { return rootKeys.contains(materialKey(link.url)) && !navigationCaption(link.title) }
            return !navigationCaption(link.title)
        }
    }
    private func snapshot(_ links: [MoodleLink]) -> [OfflineMoodleEntry] {
        links.map { link in
            var item = OfflineMoodleEntry(url: link.url, title: link.title, section: link.section)
            item.note = link.note
            return item
        }
    }
    func entry(_ url: URL, in course: OfflineMoodleCourse) -> OfflineMoodleEntry? {
        let key = materialKey(url)
        return course.entries.first { materialKey($0.url) == key }
    }
    private func progressKey(_ url: URL, course: URL) -> String {
        CampusProgress.key("moodle", markKey(url, course: course))
    }
    func isViewed(_ url: URL, course: URL) -> Bool {
        if let value = CampusProgress.shared.value(progressKey(url, course: course)) { return value }
        if let mark = marks[markKey(url, course: course)] { return mark }
        return self.course(for: course).flatMap { entry(url, in: $0) }?.viewed ?? false
    }
    func toggleViewed(_ url: URL, course: URL) {
        setViewed(!isViewed(url, course: course), url: url, course: course)
    }
    private func setViewed(_ value: Bool, url: URL, course: URL) {
        guard CampusProgress.shared.set(progressKey(url, course: course), scope: "moodle", viewed: value) else {
            status = "Could not save reading progress."; return
        }
        let previous = marks
        marks[markKey(url, course: course)] = value
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(marks).write(to: marksFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marksFile.path)
        } catch { marks = previous; status = "Could not save reading progress." }
    }
    func course(for url: URL) -> OfflineMoodleCourse? { selected(id(for: url)) }
    func selected(_ id: String?) -> OfflineMoodleCourse? { courses.first { $0.id == id } }
    private func folder(_ course: OfflineMoodleCourse) -> URL { root.appendingPathComponent(course.id, isDirectory: true) }
    /// Where a course's downloaded materials are stored (for the storage overview).
    func storageFolder(_ course: OfflineMoodleCourse) -> URL { folder(course) }
    func localURL(_ item: OfflineMoodleEntry, course: OfflineMoodleCourse) -> URL? {
        guard let name = item.filename, !name.contains(".."), !name.hasPrefix("/") else { return nil }
        let url = folder(course).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    private func save() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(courses)
        try data.write(to: manifest, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifest.path)
    }
    private func commit(_ course: OfflineMoodleCourse) throws {
        let previous = courses
        if let i = courses.firstIndex(where: { $0.id == course.id }) { courses[i] = course }
        else { courses.append(course) }
        do { try save() } catch { courses = previous; throw error }
    }
    func toggleViewed(_ item: OfflineMoodleEntry, in course: OfflineMoodleCourse) {
        toggleViewed(item.url, course: course.url)
    }
    // Remove only cached server resources. The Moodle manifest can download them again.
    func removeDownloads(_ item: MoodleLink, in course: OfflineMoodleCourse) throws {
        guard !busy, item.url.scheme == "https", item.url.host == "moodle.tum.de" || item.url.host == "www.moodle.tum.de",
              var updated = self.course(for: course.url) else { throw OfflineSyncError.unavailable }
        var keys: Set<String> = [materialKey(item.url)]
        if item.isFolder {
            var pending = [item.url]
            while let next = pending.popLast() {
                for child in page(next, in: updated) ?? [] where child.url.scheme == "https" {
                    if keys.insert(materialKey(child.url)).inserted && child.isFolder { pending.append(child.url) }
                }
            }
            let prefix = item.section + " / " + item.title
            for entry in updated.entries where entry.section == prefix || entry.section.hasPrefix(prefix + " / ") {
                keys.insert(materialKey(entry.url))
            }
        }
        let targets = updated.entries.filter { keys.contains(materialKey($0.url)) }.compactMap { localURL($0, course: updated) }
        for i in updated.entries.indices where keys.contains(materialKey(updated.entries[i].url)) {
            updated.entries[i].filename = nil
            updated.entries[i].bytes = nil
            updated.entries[i].etag = nil
            updated.entries[i].modified = nil
            updated.entries[i].digest = nil
        }
        try commit(updated)
        let retained = Set(updated.entries.compactMap { localURL($0, course: updated)?.path })
        for target in Set(targets) where !retained.contains(target.path) { try FileManager.default.removeItem(at: target) }
        status = "Local downloads removed. Moodle sync can restore them."
    }
    func remove(_ course: OfflineMoodleCourse) {
        guard !busy else { return }
        let previous = courses
        courses.removeAll { $0.id == course.id }
        do { try save(); try? FileManager.default.removeItem(at: folder(course)) }
        catch { courses = previous; status = "Could not remove offline course." }
    }
    func clear() {
        cancel()
        courses = []; marks = [:]
        try? FileManager.default.removeItem(at: root)
        status = ""
    }
    func cancel() {
        ticket = UUID()
        task?.cancel(); task = nil
        cancelPage?(); cancelPage = nil
        busy = false
        status = "Synchronization cancelled. Existing downloads retained."
    }

    func begin(course: MoodleLink, includeLarge: Bool, cookies: @escaping () async -> [HTTPCookie],
               readPage: @escaping (URL) async -> [MoodleLink]?, cancelPage: @escaping () -> Void) {
        guard !busy, online, course.isCourse, id(for: course.url) != "invalid" else { return }
        busy = true; progress = 0; status = "Reading current Moodle course…"
        let currentTicket = UUID(); ticket = currentTicket
        self.cancelPage = cancelPage
        task = Task { [weak self] in
            guard let self else { return }
            await self.sync(course: course, includeLarge: includeLarge, cookies: cookies, readPage: readPage, ticket: currentTicket)
        }
    }
    private func valid(_ t: UUID) throws {
        guard t == ticket, !Task.isCancelled else { throw CancellationError() }
    }
    private func folderLink(_ link: MoodleLink) -> Bool {
        link.isFolder
    }
    private func sync(course: MoodleLink, includeLarge: Bool, cookies: () async -> [HTTPCookie],
                      readPage: (URL) async -> [MoodleLink]?, ticket t: UUID) async {
        defer { if ticket == t { busy = false; task = nil; cancelPage = nil } }
        var saved = self.course(for: course.url) ?? OfflineMoodleCourse(id: id(for: course.url), url: course.url, title: course.title, includeLarge: includeLarge)
        saved.includeLarge = includeLarge
        var changed = 0, failed = 0, skipped = 0
        var versionAdvanced = false
        do {
            guard let roots = await readPage(course.url) else { throw OfflineSyncError.unavailable }
            try valid(t)
            var pages = saved.pages ?? [:]
            pages[materialKey(course.url)] = snapshot(roots)
            var queue = roots
            var seen = Set<URL>()
            var material: [MoodleLink] = []
            var traversed = 0
            // Discover a fresh course tree, independent of the browsing cache.
            while !queue.isEmpty && seen.count < 5000 && traversed < 120 {
                try valid(t)
                let link = queue.removeFirst()
                guard seen.insert(link.url).inserted else { continue }
                if folderLink(link) {
                    material.append(link)
                    traversed += 1
                    status = "Reading course folders (\(traversed))…"
                    if let children = await readPage(link.url) {
                        pages[materialKey(link.url)] = snapshot(children)
                        for child in children {
                            queue.append(MoodleLink(title: child.title, url: child.url,
                                section: link.section + " / " + link.title, note: child.note))
                        }
                    } else { failed += 1 }
                    try valid(t)
                } else if !link.isCourse { material.append(link) }
            }
            if !queue.isEmpty { failed += 1 }
            try valid(t)
            let structureChanged = saved.pages != nil && saved.pages?.mapValues({ $0.map { $0.link } }) != pages.mapValues({ $0.map { $0.link } })
            saved.pages = pages
            if structureChanged { saved.version += 1; versionAdvanced = true }
            try commit(saved)
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 45
            config.timeoutIntervalForResource = 3600
            for cookie in await cookies() {
                let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                if domain == "moodle.tum.de" || domain == "www.moodle.tum.de" || domain == "tum.de" {
                    config.httpCookieStorage?.setCookie(cookie)
                }
            }
            try valid(t)
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            var completed = 0
            var processed = Set<URL>()
            var i = 0
            while i < material.count && i < 5000 {
                try valid(t)
                let link = material[i]; i += 1
                guard processed.insert(link.url).inserted else { continue }
                // Read the latest manifest to preserve checkmarks changed during sync.
                if let latest = selected(saved.id) { saved.entries = latest.entries }
                let old = entry(link.url, in: saved)
                var item = old ?? OfflineMoodleEntry(url: link.url, title: link.title, section: link.section)
                item.title = link.title; item.section = link.section
                item.note = link.note
                status = "Checking \(link.title)"
                var newFile: URL?
                var oldFileToRemove: URL?
                var changedThis = old == nil || old?.title != item.title || old?.section != item.section || old?.note != item.note
                if let note = link.note {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = .sortedKeys
                    let data = try encoder.encode(note)
                    item.digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                } else if MoodleTransferDelegate.fileURL(link.url) {
                    let delegate = MoodleTransferDelegate(limit: includeLarge ? nil : limit)
                    do {
                        var request = URLRequest(url: link.url, cachePolicy: .reloadIgnoringLocalCacheData)
                        if let old, localURL(old, course: saved) != nil {
                            if let tag = old.etag { request.setValue(tag, forHTTPHeaderField: "If-None-Match") }
                            if let date = old.modified { request.setValue(date, forHTTPHeaderField: "If-Modified-Since") }
                        }
                        let (temporary, raw) = try await session.download(for: request, delegate: delegate)
                        defer { try? FileManager.default.removeItem(at: temporary) }
                        try valid(t)
                        guard let response = raw as? HTTPURLResponse, let final = response.url,
                              MoodleTransferDelegate.fileURL(final) else { throw OfflineSyncError.unavailable }
                        if response.statusCode == 304, let old, localURL(old, course: saved) != nil {
                            // Existing bytes are current.
                        } else {
                            guard response.statusCode == 200 else { throw OfflineSyncError.unavailable }
                            let mime = (response.mimeType ?? "").lowercased()
                            if mime == "text/html" || mime == "application/xhtml+xml" {
                                if link.url.path == "/mod/resource/view.php", let children = await readPage(link.url) {
                                    for child in children where MoodleTransferDelegate.fileURL(child.url) && child.url != link.url {
                                        material.append(MoodleLink(title: child.title, url: child.url, section: link.section))
                                    }
                                    try valid(t)
                                }
                                throw OfflineSyncError.webPage
                            }
                            let attributes = try FileManager.default.attributesOfItem(atPath: temporary.path)
                            let bytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                            guard bytes > 0 else { throw OfflineSyncError.invalid }
                            if !includeLarge && bytes > limit { item.bytes = bytes; throw OfflineSyncError.large }
                            // Fingerprint in a detached task so large files do not stall the UI.
                            let hash = try await Task.detached(priority: .utility) { try Self.hash(temporary) }.value
                            try valid(t)
                            if item.digest != hash || localURL(item, course: saved) == nil {
                                let name = URL(fileURLWithPath: response.suggestedFilename ?? final.lastPathComponent).lastPathComponent
                                var safeName = name.isEmpty || name == "." || name == ".." ? "document" : name
                                if mime == "application/pdf", URL(fileURLWithPath: safeName).pathExtension.lowercased() != "pdf" {
                                    safeName += ".pdf"
                                }
                                let relative = UUID().uuidString + "/" + safeName
                                let destination = folder(saved).appendingPathComponent(relative)
                                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                                try FileManager.default.moveItem(at: temporary, to: destination)
                                newFile = destination
                                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                                if let old { oldFileToRemove = localURL(old, course: saved) }
                                item.filename = relative
                                if item.digest != hash { item.viewed = false; changedThis = true }
                                item.digest = hash
                            }
                            item.bytes = bytes
                            item.large = bytes > limit
                            item.etag = response.value(forHTTPHeaderField: "ETag")
                            item.modified = response.value(forHTTPHeaderField: "Last-Modified")
                        }
                    } catch {
                        try valid(t)
                        if delegate.sizeExceeded || (error as? OfflineSyncError) == .large {
                            skipped += 1; item.large = true
                            if item.filename == nil { item.bytes = delegate.knownLength ?? item.bytes }
                        } else if (error as? OfflineSyncError) == .webPage {
                            // HTML activities and resource wrappers remain online-only.
                        } else {
                            failed += 1
                            if let newFile { try? FileManager.default.removeItem(at: newFile); item = old ?? OfflineMoodleEntry(url: link.url, title: link.title, section: link.section) }
                            newFile = nil; oldFileToRemove = nil
                        }
                    }
                }
                try valid(t)
                let resetMark = old?.digest != nil && item.digest != old?.digest
                item.viewed = resetMark ? false : isViewed(item.url, course: saved.url)
                let key = materialKey(item.url)
                saved.entries.removeAll { materialKey($0.url) == key }; saved.entries.append(item)
                if changedThis {
                    changed += 1
                    if !versionAdvanced { saved.version += 1; versionAdvanced = true }
                }
                saved.entries.sort { a,b in a.section == b.section ? a.title.localizedStandardCompare(b.title) == .orderedAscending : a.section < b.section }
                do { try commit(saved) } catch {
                    if let newFile { try? FileManager.default.removeItem(at: newFile) }
                    throw error
                }
                if resetMark { setViewed(false, url: item.url, course: saved.url) }
                if let oldFileToRemove { try? FileManager.default.removeItem(at: oldFileToRemove) }
                completed += 1
                progress = min(0.99, Double(completed) / Double(max(1, material.count)))
                await Task.yield()
            }
            try valid(t)
            if let latest = selected(saved.id) { saved.entries = latest.entries }
            if saved.version == 0 { saved.version = 1 }
            if failed == 0 { saved.lastChecked = Date() }
            try commit(saved)
            progress = 1
            status = "\(changed) new/changed · \(skipped) large skipped" + (failed > 0 ? " · \(failed) items or folders could not be checked. Existing copies retained." : " · Up to date.")
        } catch is CancellationError {
            return
        } catch {
            if ticket == t { status = "Sync incomplete. Check your connection, Moodle sign-in and disk space. Existing copies retained." }
        }
    }
    nonisolated private static func hash(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
