import SwiftUI
import Foundation
import UniformTypeIdentifiers
import ZIPFoundation
import CryptoKit
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

private struct ExternalCategory: Codable, Identifiable {
    let id: UUID
    let name: String
}
private struct ExternalMaterial: Codable, Identifiable {
    let path: String
    let folder: Bool
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var parent: String { (path as NSString).deletingLastPathComponent }
}
/// One file or folder in an external course. ZIP contents, files you add
/// and files received from your other devices all become items, so they can
/// be renamed, deleted and synced the same way.
private struct ExternalItem: Codable, Identifiable, Equatable {
    let id: String              // 32 lowercase hex characters
    var parent: String?         // folder item ID, nil for the course root
    var name: String
    let folder: Bool
    var local: String?          // path inside the course folder; nil if not on this device
    var digest: String?         // SHA-256 of the file, filled in lazily
    var size: Int64?
    var origin: String?         // path inside the imported ZIP, if any
    var date: Date              // last change; newest wins when syncing
    var deleted: Bool = false
}
private struct ExternalCourse: Codable, Identifiable {
    let id: UUID
    var title: String
    var category: UUID?
    let base: String
    let materials: [ExternalMaterial]   // as imported; kept for older data
    var viewed: Set<String> = []
    var syncIdentity: String? = nil
    var items: [ExternalItem]? = nil
    var sync: Bool? = nil               // sync this course to other devices
    var large: Bool? = nil              // include files over 20 MB
    var date: Date? = nil               // last change of title, switches or deletion
    var deleted: Bool? = nil            // kept as a marker so deletion syncs
    var syncs: Bool { sync ?? true }
    var includesLarge: Bool { large ?? false }
    var isDeleted: Bool { deleted ?? false }
}
private struct ExternalIndex: Codable {
    var categories: [ExternalCategory] = []
    var courses: [ExternalCourse] = []
}
private enum ExternalImportError: LocalizedError {
    case unsafe, tooLarge, empty, corrupt
    var errorDescription: String? {
        switch self {
        case .unsafe: return "Archive contains an unsafe path, duplicate file or symbolic link."
        case .tooLarge: return "Course exceeds the 4 GB expanded size or 20,000-entry limit."
        case .empty: return "No course files found in the ZIP."
        case .corrupt: return "A file in this ZIP failed its integrity check."
        }
    }
}
private enum ExternalZIP {
    static func components(_ raw: String) throws -> [String] {
        let path = raw.precomposedStringWithCanonicalMapping
        guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains(":"),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw ExternalImportError.unsafe }
        var pieces = path.components(separatedBy: "/")
        if pieces.last == "" { pieces.removeLast() }
        guard !pieces.isEmpty, pieces.count <= 64,
              pieces.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 })
        else { throw ExternalImportError.unsafe }
        return pieces
    }
    // Stable across independent imports, ZIP compression, enclosing folder
    // names and user renames. No content or filenames are sent as progress.
    static func fingerprint(_ materials: [ExternalMaterial], directory: URL) throws -> String {
        var manifest = SHA256()
        for item in materials.filter({ !$0.folder }).sorted(by: { $0.path < $1.path }) {
            let parts = try components(item.path)
            let url = parts.reduce(directory) { $0.appendingPathComponent($1) }
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else { throw ExternalImportError.unsafe }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hash = SHA256()
            while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty { hash.update(data: chunk) }
            manifest.update(data: Data(item.path.utf8))
            manifest.update(data: Data([0]))
            manifest.update(data: Data(hash.finalize()))
        }
        return manifest.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static func extract(_ url: URL, root: URL, id: UUID, category: UUID?) throws -> ExternalCourse {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let staging = root.appendingPathComponent(".import-" + id.uuidString, isDirectory: true)
        let final = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let archive = try Archive(url: url, accessMode: .read)
        let limit: UInt64 = 4_000_000_000
        var total: UInt64 = 0
        var count = 0
        var items: [String: Bool] = [:]
        var explicit = Set<String>()
        var normalizedPaths: [String: String] = [:]
        for entry in archive {
            count += 1
            guard count <= 20_000 else { throw ExternalImportError.tooLarge }
            let parts = try components(entry.path)
            if parts.contains(where: { $0 == "__MACOSX" || $0 == ".DS_Store" || $0.hasPrefix("._") }) { continue }
            guard entry.type != .symlink else { throw ExternalImportError.unsafe }
            // Reject case-insensitive collisions, including implicit parent directories.
            for n in 1...parts.count {
                let name = parts.prefix(n).joined(separator: "/")
                let folded = name.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                if let old = normalizedPaths[folded], old != name { throw ExternalImportError.unsafe }
                normalizedPaths[folded] = name
            }
            let path = parts.joined(separator: "/")
            let key = path.lowercased()
            guard explicit.insert(key).inserted else { throw ExternalImportError.unsafe }
            let target = parts.reduce(staging) { $0.appendingPathComponent($1) }
            guard target.standardizedFileURL.path.hasPrefix(staging.standardizedFileURL.path + "/") else { throw ExternalImportError.unsafe }
            if parts.count > 1 {
                for n in 1..<parts.count {
                    let parent = parts.prefix(n).joined(separator: "/")
                    guard items[parent] != false else { throw ExternalImportError.unsafe }
                    items[parent] = true
                }
            }
            if entry.type == .directory {
                guard items[path] != false else { throw ExternalImportError.unsafe }
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                items[path] = true
            } else {
                guard items[path] == nil else { throw ExternalImportError.unsafe }
                guard entry.uncompressedSize <= limit - total else { throw ExternalImportError.tooLarge }
                total += entry.uncompressedSize
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard !fm.fileExists(atPath: target.path),
                      fm.createFile(atPath: target.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw ExternalImportError.unsafe }
                let handle = try FileHandle(forWritingTo: target)
                defer { try? handle.close() }
                var written: UInt64 = 0
                let crc = try archive.extract(entry) { chunk in
                    guard UInt64(chunk.count) <= entry.uncompressedSize - written else { throw ExternalImportError.tooLarge }
                    try handle.write(contentsOf: chunk)
                    written += UInt64(chunk.count)
                }
                guard crc == entry.checksum, written == entry.uncompressedSize else { throw ExternalImportError.corrupt }
                try handle.close()
                items[path] = false
            }
        }
        guard items.values.contains(false) else { throw ExternalImportError.empty }
        let top = items.keys.filter { !$0.contains("/") }
        let base = top.count == 1 && items[top[0]] == true ? top[0] : ""
        let title = base.isEmpty ? url.deletingPathExtension().lastPathComponent : base
        let materials = items.compactMap { path, folder -> ExternalMaterial? in
            if !base.isEmpty && path == base { return nil }
            let relative = base.isEmpty ? path : String(path.dropFirst(base.count + 1))
            return ExternalMaterial(path: relative, folder: folder)
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        let identity = try fingerprint(materials, directory: base.isEmpty ? staging : staging.appendingPathComponent(base))
        try fm.moveItem(at: staging, to: final)
        return ExternalCourse(id: id, title: title, category: category, base: base, materials: materials, syncIdentity: identity)
    }
}
// MARK: - Files added by hand

private enum ExternalFiles {
    static func newID() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
    static func hex(_ digest: some Sequence<UInt8>) -> String { digest.map { String(format: "%02x", $0) }.joined() }
    static func sha256(_ text: String) -> String { hex(SHA256.hash(data: Data(text.utf8))) }
    static func hashFile(_ url: URL) throws -> (digest: String, size: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        var size: Int64 = 0
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            hash.update(data: chunk)
            size += Int64(chunk.count)
        }
        return (hex(hash.finalize()), size)
    }
    static func cleanName(_ raw: String) -> String? {
        let name = raw.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains(":"),
              name.utf8.count <= 255,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return name
    }
    /// Copies picked files and folders into the course. Folders are copied
    /// recursively. Returns the new items.
    static func copy(_ urls: [URL], parent: String?, into directory: URL) throws -> [ExternalItem] {
        let fm = FileManager.default
        var items: [ExternalItem] = []
        var total: Int64 = 0
        func add(_ url: URL, parent: String?) throws {
            guard items.count < 20_000 else { throw ExternalImportError.tooLarge }
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
            if values.isSymbolicLink == true { return }
            guard let name = cleanName(url.lastPathComponent), name != ".DS_Store", !name.hasPrefix("._") else { return }
            let id = newID()
            if values.isDirectory == true {
                items.append(ExternalItem(id: id, parent: parent, name: name, folder: true, date: Date()))
                let children = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey], options: [.skipsHiddenFiles])
                for child in children.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                    try add(child, parent: id)
                }
            } else if values.isRegularFile == true {
                let relative = "_added/" + id + "/" + name
                let target = directory.appendingPathComponent("_added", isDirectory: true)
                    .appendingPathComponent(id, isDirectory: true).appendingPathComponent(name, isDirectory: false)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try fm.copyItem(at: url, to: target)
                let info = try hashFile(target)
                total += info.size
                guard total <= 4_000_000_000 else { throw ExternalImportError.tooLarge }
                items.append(ExternalItem(id: id, parent: parent, name: name, folder: false, local: relative,
                                          digest: info.digest, size: info.size, date: Date()))
            }
        }
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            try add(url, parent: parent)
        }
        return items
    }
}

// MARK: - Sync envelopes
//
// External courses travel through the same sync folder as study notes
// (USB and Wi-Fi), as three kinds of envelope:
//   excourse  course title, switches and deletion (newest wins)
//   exitem    one file or folder: name, place, contents digest, deletion
//   exblob    file contents, shared by every item with the same digest
// Envelopes are rebuilt deterministically from the course index, so every
// device that holds the same state writes byte-identical files.

private enum ExternalSync {
    static let largeLimit: Int64 = 20 * 1024 * 1024
    static let syncLimit: Int64 = 64_000_000
    static let kinds = ["-excourse-json-", "-exitem-json-", "-exblob-bin-"]

    static func courseDoc(_ id: UUID) -> String { ExternalFiles.sha256("campus-excourse-v1|" + id.uuidString.lowercased()) }
    static func itemDoc(_ course: UUID, _ item: String) -> String { ExternalFiles.sha256("campus-exitem-v1|" + course.uuidString.lowercased() + "|" + item) }
    static func blobDoc(_ digest: String) -> String { ExternalFiles.sha256("campus-exblob-v1|" + digest) }

    static func envelope(doc: String, kind: String, ext: String, date: Date, data: Data) throws -> (name: String, blob: Data) {
        let digest = ExternalFiles.hex(SHA256.hash(data: data))
        let stamp = date.timeIntervalSinceReferenceDate
        let body: [String: Any] = [
            "documentID": doc, "title": "",
            "version": ["digest": digest, "kind": kind, "ext": ext, "date": stamp, "device": "CampusStream"] as [String: Any],
            "data": data.base64EncodedString()
        ]
        let blob = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let name = doc + "-" + kind + "-" + ext + "-" + String(format: "%016llx", stamp.bitPattern) + "-" + digest + ".json"
        return (name, blob)
    }
    static func json(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }
    static func courseData(_ course: ExternalCourse) throws -> Data {
        try json(["id": course.id.uuidString.lowercased(), "title": course.title, "sync": course.syncs,
                  "large": course.includesLarge, "deleted": course.isDeleted,
                  "date": (course.date ?? Date(timeIntervalSinceReferenceDate: 1)).timeIntervalSinceReferenceDate])
    }
    static func itemData(_ item: ExternalItem, course: UUID) throws -> Data {
        try json(["course": course.uuidString.lowercased(), "id": item.id, "parent": item.parent ?? NSNull(),
                  "name": item.name, "folder": item.folder, "digest": item.digest ?? NSNull(),
                  "size": item.size.map { NSNumber(value: $0) } ?? NSNull(), "deleted": item.deleted,
                  "date": item.date.timeIntervalSinceReferenceDate])
    }
    static func shouldSend(_ item: ExternalItem, in course: ExternalCourse) -> Bool {
        guard !item.folder, !item.deleted, item.digest != nil, let size = item.size else { return false }
        return size <= syncLimit && (course.includesLarge || size <= largeLimit)
    }

    /// Result of one publishing pass: digests computed along the way.
    struct Hashes: Sendable { var values: [UUID: [String: (String, Int64)]] = [:] }

    /// Writes the envelopes for the current state into the outbox and removes
    /// outdated ones. Runs off the main thread.
    static func publish(_ courses: [ExternalCourse], directories: [UUID: URL], outbox: URL) -> Hashes {
        let fm = FileManager.default
        var hashes = Hashes()
        var wanted: [String: () throws -> Data] = [:]
        for var course in courses {
            guard let courseData = try? courseData(course),
                  let env = try? envelope(doc: courseDoc(course.id), kind: "excourse", ext: "json",
                                          date: course.date ?? Date(timeIntervalSinceReferenceDate: 1), data: courseData) else { continue }
            wanted[env.name] = { env.blob }
            guard course.syncs, !course.isDeleted, let directory = directories[course.id] else { continue }
            var items = course.items ?? []
            for index in items.indices where !items[index].folder && !items[index].deleted && items[index].digest == nil {
                guard let local = items[index].local else { continue }
                let url = directory.appendingPathComponent(local, isDirectory: false)
                if let info = try? ExternalFiles.hashFile(url) {
                    items[index].digest = info.digest
                    items[index].size = info.size
                    hashes.values[course.id, default: [:]][items[index].id] = (info.digest, info.size)
                }
            }
            course.items = items
            for item in items {
                // A file is announced once its digest is known.
                guard item.folder || item.deleted || item.digest != nil,
                      let data = try? itemData(item, course: course.id),
                      let env = try? envelope(doc: itemDoc(course.id, item.id), kind: "exitem", ext: "json", date: item.date, data: data) else { continue }
                wanted[env.name] = { env.blob }
                guard shouldSend(item, in: course), let digest = item.digest, let local = item.local else { continue }
                let name = blobDoc(digest) + "-exblob-bin-0000000000000000-" + digest + ".json"
                if wanted[name] != nil { continue }
                let url = directory.appendingPathComponent(local, isDirectory: false)
                wanted[name] = {
                    let data = try Data(contentsOf: url)
                    guard ExternalFiles.hex(SHA256.hash(data: data)) == digest else { throw ExternalImportError.corrupt }
                    return try envelope(doc: blobDoc(digest), kind: "exblob", ext: "bin", date: Date(timeIntervalSinceReferenceDate: 0), data: data).blob
                }
            }
        }
        try? fm.createDirectory(at: outbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let existing = Set((try? fm.contentsOfDirectory(atPath: outbox.path)) ?? [])
        for name in existing where kinds.contains(where: { name.contains($0) }) && wanted[name] == nil {
            try? fm.removeItem(at: outbox.appendingPathComponent(name))
        }
        for (name, make) in wanted where !existing.contains(name) {
            guard let blob = try? make() else { continue }
            let temp = outbox.appendingPathComponent(".excourse-" + UUID().uuidString)
            do {
                try blob.write(to: temp, options: .atomic)
                try fm.moveItem(at: temp, to: outbox.appendingPathComponent(name))
            } catch { try? fm.removeItem(at: temp) }
        }
        return hashes
    }
}

// MARK: - Library

@MainActor private final class ExternalCourseLibrary: ObservableObject {
    static let shared = ExternalCourseLibrary()
    @Published private(set) var index = ExternalIndex()
    @Published private(set) var busy = false
    @Published var error: String?
    let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CampusStream/ExternalCourses", isDirectory: true)
    private var manifest: URL { root.appendingPathComponent("index.json") }
    private var publishDirty = true
    private var publishing = false
    private var lastPublish = Date.distantPast
    private init() {
        if let bytes = try? Data(contentsOf: manifest) {
            do { index = try JSONDecoder().decode(ExternalIndex.self, from: bytes) }
            catch { self.error = "The external course index could not be loaded." }
        }
        if index.courses.contains(where: { $0.items == nil }) {
            var next = index
            for i in next.courses.indices { Self.migrate(&next.courses[i]) }
            try? commit(next)
        }
    }
    /// Older courses only list ZIP paths. Turn them into items once, with
    /// IDs derived from the paths and an old date so real edits always win.
    private static func migrate(_ course: inout ExternalCourse) {
        guard course.items == nil else { return }
        let old = Date(timeIntervalSinceReferenceDate: 1)
        func id(_ path: String) -> String {
            String(ExternalFiles.sha256("campus-exitem-path|" + course.id.uuidString.lowercased() + "|" + path).prefix(32))
        }
        course.items = course.materials.map { m in
            ExternalItem(id: id(m.path), parent: m.parent.isEmpty ? nil : id(m.parent), name: m.name, folder: m.folder,
                         local: m.folder ? nil : m.path, origin: m.path, date: old)
        }
        if course.sync == nil { course.sync = true }
        if course.large == nil { course.large = false }
        if course.date == nil { course.date = old }
    }
    private func commit(_ value: ExternalIndex) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(value).write(to: manifest, options: .atomic)
        index = value
        publishDirty = true
    }
    private func update(_ id: UUID, _ change: (inout ExternalCourse) -> Void) {
        var next = index
        guard let i = next.courses.firstIndex(where: { $0.id == id }) else { return }
        change(&next.courses[i])
        do { try commit(next) } catch { self.error = error.localizedDescription }
    }
    var courses: [ExternalCourse] { index.courses.filter { !$0.isDeleted } }
    func course(_ id: UUID?) -> ExternalCourse? { index.courses.first { $0.id == id && !$0.isDeleted } }
    func directory(_ course: ExternalCourse) -> URL {
        let folder = root.appendingPathComponent(course.id.uuidString, isDirectory: true)
        return course.base.isEmpty ? folder : folder.appendingPathComponent(course.base, isDirectory: true)
    }
    func file(_ item: ExternalItem, course: ExternalCourse) -> URL? {
        guard !item.folder, let local = item.local, let parts = try? ExternalZIP.components(local),
              course.base.isEmpty || ((try? ExternalZIP.components(course.base))?.count == 1) else { return nil }
        let folder = directory(course).standardizedFileURL
        let url = parts.reduce(folder) { $0.appendingPathComponent($1) }.standardizedFileURL
        guard url.path.hasPrefix(folder.path + "/"),
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true else { return nil }
        return url
    }

    // MARK: Items

    /// Items that are shown: not deleted and not inside a deleted folder.
    func visibleItems(_ course: ExternalCourse) -> [ExternalItem] {
        let all = course.items ?? []
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return all.filter { item in
            var current: ExternalItem? = item
            var seen = Set<String>()
            while let value = current {
                if value.deleted || !seen.insert(value.id).inserted { return false }
                guard let parent = value.parent else { return true }
                guard let next = byID[parent], next.folder else { return false }
                current = next
            }
            return true
        }
    }
    func path(of item: ExternalItem, in course: ExternalCourse) -> String {
        let byID = Dictionary((course.items ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var names: [String] = []
        var current = item.parent
        while let id = current, names.count < 64, let folder = byID[id] { names.insert(folder.name, at: 0); current = folder.parent }
        return names.joined(separator: " / ")
    }
    func status(_ item: ExternalItem, in course: ExternalCourse) -> String? {
        guard !item.folder, file(item, course: course) == nil else { return nil }
        if let size = item.size, size > ExternalSync.syncLimit { return "Too large to sync (over 64 MB)" }
        if let size = item.size, size > ExternalSync.largeLimit, !course.includesLarge { return "Not synced: larger than 20 MB" }
        return item.digest == nil ? "File missing" : "Waiting for sync"
    }
    func createCourse(_ title: String, category: UUID?) -> UUID? {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let course = ExternalCourse(id: UUID(), title: String(name.prefix(200)), category: category, base: "", materials: [],
                                    items: [], sync: true, large: false, date: Date())
        var next = index
        next.courses.append(course)
        do {
            try FileManager.default.createDirectory(at: directory(course), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try commit(next)
            return course.id
        } catch { self.error = error.localizedDescription; return nil }
    }
    func addFolder(_ title: String, parent: String?, to course: ExternalCourse) {
        guard let name = ExternalFiles.cleanName(title) else { self.error = "Enter a folder name without slashes or colons."; return }
        update(course.id) { $0.items = ($0.items ?? []) + [ExternalItem(id: ExternalFiles.newID(), parent: parent, name: name, folder: true, date: Date())] }
    }
    func add(_ urls: [URL], parent: String?, to course: ExternalCourse) async {
        guard !busy, !urls.isEmpty else { return }
        busy = true; defer { busy = false }
        let directory = directory(course)
        do {
            let added = try await Task.detached(priority: .userInitiated) {
                try ExternalFiles.copy(urls, parent: parent, into: directory)
            }.value
            update(course.id) { $0.items = ($0.items ?? []) + added }
        } catch { self.error = error.localizedDescription }
    }
    /// Folders an item can be moved into: every visible folder except the
    /// item itself and anything inside it. nil stands for the course's top level.
    func moveTargets(for item: ExternalItem, in course: ExternalCourse) -> [(id: String, name: String, depth: Int)] {
        let visible = visibleItems(course)
        let folders = visible.filter(\.folder)
        var excluded: Set<String> = [item.id]
        var grew = true
        while grew {
            grew = false
            for folder in folders where !excluded.contains(folder.id) {
                if let parent = folder.parent, excluded.contains(parent) { excluded.insert(folder.id); grew = true }
            }
        }
        let children = Dictionary(grouping: folders.filter { !excluded.contains($0.id) }, by: { $0.parent ?? "" })
        var result: [(id: String, name: String, depth: Int)] = []
        func visit(_ parent: String, _ depth: Int) {
            for folder in (children[parent] ?? []).sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
                guard result.count < 5_000 else { return }
                result.append((folder.id, folder.name, depth))
                visit(folder.id, depth + 1)
            }
        }
        visit("", 0)
        return result
    }
    /// Moves a file or folder into another folder (nil = top level). The
    /// move syncs like a rename.
    func moveItem(_ item: ExternalItem, to parent: String?, in course: ExternalCourse) {
        guard parent != item.parent else { return }
        if let parent {
            guard moveTargets(for: item, in: course).contains(where: { $0.id == parent }) else {
                self.error = "A folder cannot be moved into itself."; return
            }
        }
        update(course.id) { value in
            guard let i = value.items?.firstIndex(where: { $0.id == item.id }) else { return }
            value.items?[i].parent = parent
            value.items?[i].date = Date()
        }
    }
    /// Moves by ID, with the course and item as they are now (used by Undo).
    func moveItem(id: String, to parent: String?, courseID: UUID) {
        guard let course = course(courseID), let item = visibleItems(course).first(where: { $0.id == id }) else { return }
        moveItem(item, to: parent, in: course)
    }
    func renameItem(_ item: ExternalItem, to title: String, in course: ExternalCourse) {
        guard let name = ExternalFiles.cleanName(title) else { self.error = "Enter a name without slashes or colons."; return }
        update(course.id) { value in
            guard let i = value.items?.firstIndex(where: { $0.id == item.id }) else { return }
            value.items?[i].name = name
            value.items?[i].date = Date()
        }
    }
    /// Deletes an item (and a folder's contents). The files wait in a
    /// temporary folder until `expire`; `undo` puts everything back.
    @discardableResult
    func deleteItem(_ item: ExternalItem, in course: ExternalCourse) -> (undo: () -> Void, expire: () -> Void) {
        var removed: [(id: String, local: String, url: URL)] = []
        var changedIDs: [String] = []
        update(course.id) { value in
            guard var items = value.items else { return }
            var doomed: Set<String> = [item.id]
            var grew = true
            while grew {
                grew = false
                for child in items where !doomed.contains(child.id) { if let p = child.parent, doomed.contains(p) { doomed.insert(child.id); grew = true } }
            }
            let now = Date()
            for i in items.indices where doomed.contains(items[i].id) && !items[i].deleted {
                if let url = file(items[i], course: value), let local = items[i].local { removed.append((items[i].id, local, url)) }
                changedIDs.append(items[i].id)
                items[i].deleted = true
                items[i].date = now
                items[i].local = nil
            }
            value.items = items
        }
        let stash = FileManager.default.temporaryDirectory.appendingPathComponent("CampusUndo", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: stash, withIntermediateDirectories: true)
        var stashed: [(id: String, local: String, url: URL, copy: URL)] = []
        for (index, entry) in removed.enumerated() {
            let copy = stash.appendingPathComponent(String(index))
            if (try? FileManager.default.moveItem(at: entry.url, to: copy)) != nil { stashed.append((entry.id, entry.local, entry.url, copy)) }
            else { try? FileManager.default.removeItem(at: entry.url) }
        }
        let courseID = course.id
        let hadFiles = Set(removed.map(\.id))
        let expire: () -> Void = { _ = try? FileManager.default.removeItem(at: stash) }
        let undo: () -> Void = { [weak self] in
            defer { expire() }
            guard let self, !changedIDs.isEmpty else { return }
            var back: [String: String] = [:]
            for entry in stashed {
                try? FileManager.default.createDirectory(at: entry.url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if (try? FileManager.default.moveItem(at: entry.copy, to: entry.url)) != nil { back[entry.id] = entry.local }
            }
            let ids = Set(changedIDs)
            self.update(courseID) { value in
                guard var items = value.items else { return }
                let now = Date()
                for i in items.indices where ids.contains(items[i].id) {
                    // A file whose copy could not be returned stays deleted.
                    if hadFiles.contains(items[i].id) && back[items[i].id] == nil { continue }
                    items[i].deleted = false
                    items[i].local = back[items[i].id]
                    items[i].date = now
                }
                value.items = items
            }
        }
        return (undo, expire)
    }
    /// A save function for `url` if it is a file of an external course here.
    func saver(for url: URL) -> ((Data) throws -> Void)? {
        let target = url.standardizedFileURL.path
        for course in courses {
            for item in visibleItems(course) where !item.folder && file(item, course: course)?.path == target {
                let courseID = course.id, itemID = item.id
                return { [weak self] data in try self?.saveContent(data, course: courseID, item: itemID) }
            }
        }
        return nil
    }
    /// Writes new contents for a file. The file gets its own copy, so other
    /// items that shared the old contents keep them. The change then syncs.
    func saveContent(_ data: Data, course courseID: UUID, item itemID: String) throws {
        guard let course = course(courseID), let item = course.items?.first(where: { $0.id == itemID && !$0.deleted }),
              let name = ExternalFiles.cleanName(item.name) else { throw CocoaError(.fileNoSuchFile) }
        let relative = "_added/" + itemID + "/" + name
        let target = directory(course).appendingPathComponent("_added", isDirectory: true)
            .appendingPathComponent(itemID, isDirectory: true).appendingPathComponent(name, isDirectory: false)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: target, options: .atomic)
        update(courseID) { value in
            guard let i = value.items?.firstIndex(where: { $0.id == itemID }) else { return }
            value.items?[i].local = relative
            value.items?[i].digest = nil
            value.items?[i].size = Int64(data.count)
            value.items?[i].date = Date()
        }
    }
    func setSync(_ course: ExternalCourse, _ value: Bool) {
        update(course.id) { $0.sync = value; $0.date = Date() }
        // A course featured here before its sync was on shares that mark now.
        if value { CampusCourseFlags.shared.shareLocalMarks() }
    }
    func setLarge(_ course: ExternalCourse, _ value: Bool) { update(course.id) { $0.large = value; $0.date = Date() } }

    // MARK: Courses

    func importZIP(_ url: URL, category: UUID?) async -> UUID? {
        guard !busy else { return nil }
        busy = true; defer { busy = false }
        let root = self.root, id = UUID()
        do {
            var course = try await Task.detached(priority: .userInitiated) {
                try ExternalZIP.extract(url, root: root, id: id, category: category)
            }.value
            Self.migrate(&course)
            course.date = Date()
            var next = index
            next.courses.append(course)
            do { try commit(next) }
            catch { try? FileManager.default.removeItem(at: root.appendingPathComponent(id.uuidString)); throw error }
            return id
        } catch { self.error = error.localizedDescription; return nil }
    }
    func addCategory(_ name: String) -> UUID? {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        if let existing = index.categories.first(where: { $0.name.localizedCaseInsensitiveCompare(title) == .orderedSame }) { return existing.id }
        let value = ExternalCategory(id: UUID(), name: String(title.prefix(100)))
        var next = index; next.categories.append(value)
        do { try commit(next); return value.id }
        catch { self.error = error.localizedDescription; return nil }
    }
    // Categories stay on this device, so moving does not count as a synced change.
    func move(_ course: ExternalCourse, category: UUID?) { update(course.id) { $0.category = category } }
    func rename(_ course: ExternalCourse, title: String) {
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        update(course.id) { $0.title = String(value.prefix(200)); $0.date = Date() }
    }
    /// Deletes the course here. A synced course is deleted on your other
    /// devices too; a small marker remains so the deletion can travel.
    func remove(_ course: ExternalCourse) {
        var next = index
        guard let i = next.courses.firstIndex(where: { $0.id == course.id }) else { return }
        if course.syncs {
            next.courses[i].deleted = true
            next.courses[i].items = []
            next.courses[i].date = Date()
        } else {
            next.courses.remove(at: i)
        }
        do {
            try commit(next)
            try? FileManager.default.removeItem(at: root.appendingPathComponent(course.id.uuidString))
        } catch { self.error = error.localizedDescription }
    }
    func removeCategory(_ id: UUID) {
        var next = index
        next.categories.removeAll { $0.id == id }
        for i in next.courses.indices where next.courses[i].category == id { next.courses[i].category = nil }
        do { try commit(next) } catch { self.error = error.localizedDescription }
    }
    func exportZIP(_ course: ExternalCourse) async -> URL? {
        guard !busy else { return nil }
        busy = true; defer { busy = false }
        let clean = course.title.components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)).joined(separator: "_")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CampusCourse-" + UUID().uuidString)
        let tree = folder.appendingPathComponent(clean.isEmpty ? "Course" : clean, isDirectory: true)
        let target = folder.appendingPathComponent((clean.isEmpty ? "Course" : clean) + ".zip")
        // Rebuild the visible tree with current names, then zip it.
        let entries: [(path: String, source: URL?)] = visibleItems(course).map { item in
            let parents = path(of: item, in: course).components(separatedBy: " / ").filter { !$0.isEmpty }
            return ((parents + [item.name]).joined(separator: "/"), item.folder ? nil : file(item, course: course))
        }
        do {
            return try await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                try fm.createDirectory(at: tree, withIntermediateDirectories: true)
                do {
                    for entry in entries {
                        let url = tree.appendingPathComponent(entry.path)
                        if let source = entry.source {
                            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                            if !fm.fileExists(atPath: url.path) { try fm.copyItem(at: source, to: url) }
                        } else {
                            try fm.createDirectory(at: url, withIntermediateDirectories: true)
                        }
                    }
                    try fm.zipItem(at: tree, to: target, shouldKeepParent: false, compressionMethod: .deflate)
                    return target
                } catch { try? fm.removeItem(at: folder); throw error }
            }.value
        } catch { self.error = error.localizedDescription; return nil }
    }

    // MARK: Reading progress

    private var identifying = false
    private func legacyKey(_ path: String, in course: ExternalCourse) -> String? {
        course.syncIdentity.map { CampusProgress.key("external", $0 + "|" + path) }
    }
    /// Progress follows the course and item IDs, which are the same on every synced device.
    private func progressKey(_ item: ExternalItem, in course: ExternalCourse) -> String {
        CampusProgress.key("external", "item|" + course.id.uuidString.lowercased() + "|" + item.id)
    }
    func viewed(_ item: ExternalItem, in course: ExternalCourse) -> Bool {
        CampusProgress.shared.value(progressKey(item, in: course)) ?? false
    }
    func viewedCount(_ course: ExternalCourse) -> Int {
        visibleItems(course).filter { !$0.folder && viewed($0, in: course) }.count
    }
    func fileCount(_ course: ExternalCourse) -> Int { visibleItems(course).filter { !$0.folder }.count }
    /// Carries marks made before course sync over to the new keys.
    func prepareProgress() async {
        guard !identifying else { return }
        identifying = true; defer { identifying = false }
        for course in index.courses where course.syncIdentity == nil && !course.materials.isEmpty && !course.isDeleted {
            let directory = directory(course)
            let materials = course.materials
            do {
                let identity = try await Task.detached(priority: .utility) {
                    try ExternalZIP.fingerprint(materials, directory: directory)
                }.value
                update(course.id) { $0.syncIdentity = identity }
            } catch { continue }
        }
        var seeded: [String: Bool] = [:]
        for course in index.courses where !course.isDeleted {
            for item in course.items ?? [] where !item.folder {
                guard let origin = item.origin else { continue }
                let old = legacyKey(origin, in: course).flatMap { CampusProgress.shared.value($0) } ?? course.viewed.contains(origin)
                if old { seeded[progressKey(item, in: course)] = true }
            }
        }
        CampusProgress.shared.seed(seeded, scope: "external")
    }
    func toggle(_ item: ExternalItem, in course: ExternalCourse) {
        guard CampusProgress.shared.set(progressKey(item, in: course), scope: "external", viewed: !viewed(item, in: course)) else {
            self.error = "Could not save reading progress."; return
        }
        objectWillChange.send()
    }

    // MARK: Sync

    /// Called from the sync loop (every few seconds while sync is on).
    func syncTick(inbox: URL, outbox: URL) {
        importInbox(inbox)
        guard !publishing, publishDirty || Date().timeIntervalSince(lastPublish) > 300 else { return }
        publishing = true
        publishDirty = false
        lastPublish = Date()
        let courses = index.courses
        var directories: [UUID: URL] = [:]
        for course in courses { directories[course.id] = directory(course) }
        Task.detached(priority: .utility) { [self] in
            let hashes = ExternalSync.publish(courses, directories: directories, outbox: outbox)
            await self.published(hashes)
        }
    }
    private func published(_ hashes: ExternalSync.Hashes) {
        publishing = false
        guard !hashes.values.isEmpty else { return }
        var next = index
        for (courseID, values) in hashes.values {
            guard let i = next.courses.firstIndex(where: { $0.id == courseID }), var items = next.courses[i].items else { continue }
            for j in items.indices { if let value = values[items[j].id], items[j].digest == nil { items[j].digest = value.0; items[j].size = value.1 } }
            next.courses[i].items = items
        }
        // New digests mean items and contents can now be announced.
        try? commit(next)
    }

    private func importInbox(_ inbox: URL) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: inbox.path) else { return }
        let order = ["-excourse-json-": 0, "-exitem-json-": 1, "-exblob-bin-": 2]
        let files = names.compactMap { name -> (Int, String)? in
            order.first { name.contains($0.key) }.map { ($0.value, name) }
        }.sorted { $0 < $1 }
        guard !files.isEmpty else { return }
        var next = index
        var changed = false
        for (_, name) in files {
            let url = inbox.appendingPathComponent(name)
            var keep = false
            defer { if !keep { try? fm.removeItem(at: url) } }
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  (values.fileSize ?? .max) <= CampusSyncEnvelope.maxEnvelope,
                  let blob = try? Data(contentsOf: url),
                  (try? CampusSyncEnvelope.verify(name: name, blob: blob)) != nil,
                  let body = try? JSONSerialization.jsonObject(with: blob) as? [String: Any],
                  let doc = body["documentID"] as? String, let encoded = body["data"] as? String,
                  let data = Data(base64Encoded: encoded) else { continue }
            // Envelopes that wait for their course or item are kept for up to 3 days.
            let fresh = Date().timeIntervalSince(values.contentModificationDate ?? .distantPast) < 3 * 24 * 3600
            if name.contains("-excourse-json-") {
                guard let c = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let raw = c["id"] as? String, let id = UUID(uuidString: raw), raw == id.uuidString.lowercased(),
                      ExternalSync.courseDoc(id) == doc, let title = c["title"] as? String,
                      let sync = c["sync"] as? Bool, let large = c["large"] as? Bool, let deleted = c["deleted"] as? Bool,
                      let stamp = (c["date"] as? NSNumber)?.doubleValue else { continue }
                let date = Date(timeIntervalSinceReferenceDate: stamp)
                let cleanTitle = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
                if let i = next.courses.firstIndex(where: { $0.id == id }) {
                    guard date > (next.courses[i].date ?? .distantPast) else { continue }
                    if !cleanTitle.isEmpty { next.courses[i].title = cleanTitle }
                    next.courses[i].sync = sync
                    next.courses[i].large = large
                    next.courses[i].date = date
                    if deleted && !next.courses[i].isDeleted {
                        next.courses[i].deleted = true
                        next.courses[i].items = []
                        try? fm.removeItem(at: root.appendingPathComponent(id.uuidString))
                    }
                    changed = true
                } else if sync && !deleted && !cleanTitle.isEmpty {
                    let course = ExternalCourse(id: id, title: cleanTitle, category: nil, base: "", materials: [],
                                                items: [], sync: true, large: large, date: date)
                    try? fm.createDirectory(at: directory(course), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    next.courses.append(course)
                    changed = true
                }
            } else if name.contains("-exitem-json-") {
                guard let it = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rawCourse = it["course"] as? String, let courseID = UUID(uuidString: rawCourse),
                      let id = it["id"] as? String, id.count == 32, id.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
                      ExternalSync.itemDoc(courseID, id) == doc,
                      let rawName = it["name"] as? String, let itemName = ExternalFiles.cleanName(rawName),
                      let folder = it["folder"] as? Bool, let deleted = it["deleted"] as? Bool,
                      let stamp = (it["date"] as? NSNumber)?.doubleValue else { continue }
                let parent = it["parent"] as? String
                let digest = it["digest"] as? String
                let size = (it["size"] as? NSNumber)?.int64Value
                if let parent, parent.count != 32 || parent == id { continue }
                if let digest, digest.count != 64 { continue }
                guard let c = next.courses.firstIndex(where: { $0.id == courseID }) else { keep = fresh; continue }
                guard next.courses[c].syncs, !next.courses[c].isDeleted else { continue }
                let date = Date(timeIntervalSinceReferenceDate: stamp)
                var items = next.courses[c].items ?? []
                if let j = items.firstIndex(where: { $0.id == id }) {
                    guard date > items[j].date, items[j].folder == folder else { continue }
                    if items[j].digest != digest || deleted, let url = file(items[j], course: next.courses[c]) {
                        try? fm.removeItem(at: url)
                        items[j].local = nil
                    }
                    items[j].parent = parent
                    items[j].name = itemName
                    items[j].digest = digest
                    items[j].size = size
                    items[j].deleted = deleted
                    items[j].date = date
                } else {
                    items.append(ExternalItem(id: id, parent: parent, name: itemName, folder: folder, local: nil,
                                              digest: digest, size: size, date: date, deleted: deleted))
                }
                next.courses[c].items = items
                changed = true
            } else {
                let digest = String(name.dropLast(5).suffix(64))
                guard ExternalSync.blobDoc(digest) == doc, ExternalFiles.hex(SHA256.hash(data: data)) == digest else { continue }
                var needed = false
                for c in next.courses.indices where next.courses[c].syncs && !next.courses[c].isDeleted {
                    let course = next.courses[c]
                    guard var items = course.items else { continue }
                    var stored: String?
                    for j in items.indices where !items[j].folder && !items[j].deleted && items[j].digest == digest && file(items[j], course: course) == nil {
                        if Int64(data.count) > ExternalSync.largeLimit && !course.includesLarge { continue }
                        if stored == nil {
                            let relative = "_synced/" + digest + "/" + items[j].name
                            let target = directory(course).appendingPathComponent("_synced", isDirectory: true)
                                .appendingPathComponent(digest, isDirectory: true).appendingPathComponent(items[j].name, isDirectory: false)
                            do {
                                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                                if !fm.fileExists(atPath: target.path) { try data.write(to: target, options: .atomic) }
                                stored = relative
                            } catch { continue }
                        }
                        items[j].local = stored
                        needed = true
                    }
                    next.courses[c].items = items
                }
                if needed { changed = true }
                else {
                    // Contents can arrive before the item that uses them.
                    let used = next.courses.contains { c in c.syncs && (c.items ?? []).contains { $0.digest == digest && !$0.deleted } }
                    keep = fresh && !used
                }
            }
        }
        if changed {
            do { try commit(next) } catch { self.error = error.localizedDescription }
        }
    }
}

/// Lets the text editor save changes to external course files.
@MainActor enum ExternalCourseText {
    static func saver(for url: URL) -> ((Data) throws -> Void)? { ExternalCourseLibrary.shared.saver(for: url) }
}

/// Study tools (search, highlights, storage) reach external courses here.
@MainActor enum ExternalCourseStudy {
    struct Course { let id: UUID; let title: String; let folder: URL; let syncs: Bool }
    struct File { let course: String; let title: String; let url: URL }
    static var courses: [Course] {
        let library = ExternalCourseLibrary.shared
        return library.courses.map { Course(id: $0.id, title: $0.title,
                                            folder: library.root.appendingPathComponent($0.id.uuidString, isDirectory: true),
                                            syncs: $0.syncs) }
    }
    static func files(course id: UUID? = nil) -> [File] {
        let library = ExternalCourseLibrary.shared
        return library.courses.filter { id == nil || $0.id == id }.flatMap { course in
            library.visibleItems(course).compactMap { item -> File? in
                guard let url = library.file(item, course: course) else { return nil }
                return File(course: course.title, title: item.name, url: url)
            }
        }
    }
    static func remove(_ id: UUID) {
        let library = ExternalCourseLibrary.shared
        if let course = library.course(id) { library.remove(course) }
    }
}

/// Lets the sync loop in CampusNotes.swift reach the private course library.
@MainActor enum ExternalCourseSync {
    static func tick(inbox: URL, outbox: URL) {
        ExternalCourseLibrary.shared.syncTick(inbox: inbox, outbox: outbox)
        #if os(macOS)
        CampusUSBHelperUpdater.refreshIfNeeded()
        #endif
    }
}

#if os(macOS)
/// Setup copies the USB helper script into Application Support. Keep that
/// copy in step with the app, so new kinds of sync file also cross the cable.
@MainActor enum CampusUSBHelperUpdater {
    private static var checked = false
    static func refreshIfNeeded() {
        guard !checked else { return }
        checked = true
        let fm = FileManager.default
        guard let bundled = Bundle.main.url(forResource: "campus_usb", withExtension: "py", subdirectory: "USBHelper") else { return }
        let installed = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CampusStream/USBHelper/campus_usb.py")
        guard fm.fileExists(atPath: installed.path),
              let new = try? Data(contentsOf: bundled), let old = try? Data(contentsOf: installed), new != old else { return }
        let temp = installed.deletingLastPathComponent().appendingPathComponent(".campus_usb.py.new")
        do {
            try new.write(to: temp, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
            _ = try fm.replaceItemAt(installed, withItemAt: temp)
        } catch { try? fm.removeItem(at: temp) }
    }
}
#endif

@MainActor struct ExternalCoursesView: View {
    var onOpen: (MoodleFile) -> Void
    var onClose: () -> Void
    /// A course to show straight away (from the Featured section).
    var initialCourse: UUID? = nil
    @StateObject private var library = ExternalCourseLibrary.shared
    @ObservedObject private var readingProgress = CampusProgress.shared
    @State private var selection: UUID?
    @State private var category: UUID?
    @State private var uncategorized = false
    @State private var search = ""
    @State private var expanded = Set<String>()
    @State private var picking: Picking?
    @State private var addCategory = false
    @State private var categoryName = ""
    @State private var removing: ExternalCourse?
    @State private var renameCourse: ExternalCourse?
    @State private var newTitle = ""
    @State private var creatingCourse = false
    @State private var deleteCategory: UUID?
    @State private var exported: URL?
    @State private var newFolderParent: String??      // .some(nil) = course root
    @State private var folderName = ""
    @State private var renamingItem: ExternalItem?
    @State private var itemName = ""
    @State private var deletingItem: ExternalItem?
    @State private var movingItem: ExternalItem?
    @State private var showingMarks = false
    @State private var markGroups: [CampusMarkGroup]?
    @State private var markFiles: [String: MoodleFile] = [:]
    @ObservedObject private var courseFlags = CampusCourseFlags.shared

    /// What the file picker is open for.
    private enum Picking: Identifiable, Equatable {
        case zip
        case files(parent: String?)
        case folder(parent: String?)
        var id: String {
            switch self {
            case .zip: return "zip"
            case .files(let p): return "files-" + (p ?? "")
            case .folder(let p): return "folder-" + (p ?? "")
            }
        }
        var types: [UTType] {
            switch self {
            case .zip: return [.zip]
            case .files: return [.item]
            case .folder: return [.folder]
            }
        }
        var multiple: Bool { if case .zip = self { return false }; return true }
    }

    private var selected: ExternalCourse? { library.course(selection) }
    private func offerMoveUndo(_ item: ExternalItem, from old: String?, to new: String?, course: ExternalCourse) {
        guard old != new else { return }
        let id = item.id, courseID = course.id
        CampusUndo.shared.offer("Moved \u{201C}" + item.name + "\u{201D}") {
            ExternalCourseLibrary.shared.moveItem(id: id, to: old, courseID: courseID)
        }
    }
    private var categoryTitle: String {
        if uncategorized { return "Uncategorized" }
        return library.index.categories.first { $0.id == category }?.name ?? "All categories"
    }
    private var courses: [ExternalCourse] {
        library.courses.filter { course in
            (uncategorized ? course.category == nil : category == nil || course.category == category) &&
            (search.isEmpty || course.title.localizedCaseInsensitiveContains(search))
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    @ViewBuilder private func courseRow(_ course: ExternalCourse) -> some View {
        Button {
            selection = course.id; search = ""; expanded = []; exported = nil
        } label: {
            HStack {
                Image(systemName: "folder.fill").foregroundStyle(Color.orange)
                VStack(alignment: .leading) {
                    Text(course.title).font(.headline).foregroundStyle(.primary)
                    Text((library.index.categories.first { $0.id == course.category }?.name ?? "Uncategorized") + (course.syncs ? " · Synced" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
        .contextMenu {
            let featured = courseFlags.isFeatured(CampusCourseFlags.key(external: course.id))
            Button(featured ? "Remove from Featured" : "Feature course") {
                courseFlags.setFeatured(CampusCourseFlags.key(external: course.id), !featured)
            }
            Button("Rename") { newTitle = course.title; renameCourse = course }
            Menu("Move to category") {
                Button("Uncategorized") { library.move(course, category: nil) }
                ForEach(library.index.categories) { value in Button(value.name) { library.move(course, category: value.id) } }
            }
            Button("Delete course", role: .destructive) { removing = course }
        }
    }
    /// Featured courses in the order they were featured.
    private var featuredCourses: [ExternalCourse] {
        courseFlags.featuredKeys(among: courses.map { CampusCourseFlags.key(external: $0.id) })
            .compactMap { key in courses.first { CampusCourseFlags.key(external: $0.id) == key } }
    }
    private struct Row: Identifiable {
        let item: ExternalItem
        let depth: Int
        var id: String { item.id }
    }
    private func rows(_ course: ExternalCourse) -> [Row] {
        let items = library.visibleItems(course)
        if !search.isEmpty {
            return items.filter { $0.name.localizedCaseInsensitiveContains(search) }.map { Row(item: $0, depth: 0) }
        }
        let grouped = Dictionary(grouping: items, by: { $0.parent ?? "" })
        var result: [Row] = []
        var seen = Set<String>()
        func visit(_ parent: String, _ depth: Int) {
            for item in (grouped[parent] ?? []).sorted(by: {
                if $0.folder != $1.folder { return !$0.folder }   // files first, then folders
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }) where seen.insert(item.id).inserted {
                result.append(Row(item: item, depth: depth))
                if item.folder && expanded.contains(item.id) { visit(item.id, depth + 1) }
            }
        }
        visit("", 0)
        return result
    }
    private func reveal(_ item: ExternalItem, in course: ExternalCourse) {
        let byID = Dictionary(library.visibleItems(course).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var current: String? = item.id
        var steps = 0
        while let id = current, steps < 64, let value = byID[id] {
            expanded.insert(id)
            current = value.parent
            steps += 1
        }
    }

    @ViewBuilder private func addMenu(parent: String?) -> some View {
        Button { folderName = ""; newFolderParent = .some(parent) } label: { Label("New folder", systemImage: "folder.badge.plus") }
        Button { picking = .files(parent: parent) } label: { Label("Add files", systemImage: "doc.badge.plus") }
        Button { picking = .folder(parent: parent) } label: { Label("Import folder", systemImage: "folder.badge.gearshape") }
        sampleMenu(parent: parent)
    }
    /// Blank PDF, checkered PDF or an empty "thoughts.txt", as in Moodle courses.
    @ViewBuilder private func sampleMenu(parent: String?) -> some View {
        Menu {
            ForEach(CampusSampleKind.allCases) { kind in
                Button { insertSample(kind, parent: parent) } label: { Label(kind.title, systemImage: kind.symbol) }
            }
        } label: { Label("Insert sample", systemImage: "doc.badge.plus") }
    }
    private func insertSample(_ kind: CampusSampleKind, parent: String?) {
        guard let course = selected else { return }
        do {
            let file = try kind.make()
            if let parent { expanded.insert(parent) }
            Task {
                await library.add([file], parent: parent, to: course)
                try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
            }
        } catch { library.error = "Could not add the sample: " + error.localizedDescription }
    }
    /// Files and folders dropped on the Mac: onto a folder, or the course's top level.
    private func dropped(_ urls: [URL], parent: String?) -> Bool {
        guard let course = selected, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
        if let parent { expanded.insert(parent) }
        Task { await library.add(urls, parent: parent, to: course) }
        return true
    }

    var body: some View {
        List {
            Section {
                HStack {
                    Button {
                        if selection != nil { selection = nil; search = ""; expanded = []; exported = nil }
                        else { onClose() }
                    } label: { Label(selection == nil ? "My courses" : "External courses", systemImage: "chevron.left") }
                    .buttonStyle(.borderless)
                    Spacer()
                    if library.busy { ProgressView().controlSize(.small) }
                }
                Text(selected?.title ?? "External courses").font(.title2.bold())
                if let course = selected {
                    Text("\(library.viewedCount(course)) of \(library.fileCount(course)) viewed" + (course.syncs ? " · Syncs to your devices" : " · This device only"))
                        .font(.caption).foregroundStyle(.secondary)
                    // The same buttons as on a Moodle course page.
                    Group {
                        Button { folderName = ""; newFolderParent = .some(nil) } label: { Label("New folder", systemImage: "folder.badge.plus") }
                        Button { picking = .files(parent: nil) } label: { Label("Add files", systemImage: "doc.badge.plus") }
                        Button { picking = .folder(parent: nil) } label: { Label("Import folder", systemImage: "folder.badge.gearshape") }
                        sampleMenu(parent: nil)
                    }
                    #if os(macOS)
                    .buttonStyle(.borderless)
                    #endif
                    .disabled(library.busy)
                    Button {
                        markGroups = nil
                        showingMarks = true
                        let files = ExternalCourseStudy.files(course: course.id)
                            .filter { $0.url.pathExtension.lowercased() == "pdf" }
                            .map { (title: $0.title, file: CampusStudyPDF.preferred(MoodleFile(url: $0.url))) }
                        markFiles = Dictionary(files.map { ($0.file.url.path, $0.file) }, uniquingKeysWith: { a, _ in a })
                        Task { markGroups = await CampusStudyScan.scan(files.map { (title: $0.title, url: $0.file.url) }) }
                    } label: { Label("Highlights & bookmarks", systemImage: "highlighter") }
                    Menu {
                        Toggle("Sync this course", isOn: Binding(get: { course.syncs }, set: { library.setSync(course, $0) }))
                        Toggle("Include files larger than 20 MB", isOn: Binding(get: { course.includesLarge }, set: { library.setLarge(course, $0) }))
                            .disabled(!course.syncs)
                        Divider()
                        Button(courseFlags.isFeatured(CampusCourseFlags.key(external: course.id)) ? "Remove from Featured" : "Feature course") {
                            courseFlags.setFeatured(CampusCourseFlags.key(external: course.id), !courseFlags.isFeatured(CampusCourseFlags.key(external: course.id)))
                        }
                        Button("Rename course") { newTitle = course.title; renameCourse = course }
                        Menu("Move to category") {
                            Button("Uncategorized") { library.move(course, category: nil) }
                            ForEach(library.index.categories) { value in Button(value.name) { library.move(course, category: value.id) } }
                        }
                        Button("Export course ZIP") { Task { exported = await library.exportZIP(course) } }.disabled(library.busy)
                        Divider()
                        Button("Delete course", role: .destructive) { removing = course }
                    } label: { Label("Course settings", systemImage: "gearshape") }
                    if let exported { ShareLink(item: exported) { Label("Share exported ZIP", systemImage: "square.and.arrow.up") } }
                    Text(course.syncs
                         ? "Syncs over USB and Wi-Fi with your other devices, together with your folders, added files, names and deletions." + (course.includesLarge ? " Files up to 64 MB are included." : " Files larger than 20 MB stay on this device.")
                         : "Sync is off: this course and your changes stay on this device.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Menu {
                        Button("All categories") { category = nil; uncategorized = false }
                        Button("Uncategorized") { category = nil; uncategorized = true }
                        ForEach(library.index.categories) { value in
                            Button(value.name) { category = value.id; uncategorized = false }
                        }
                    } label: {
                        HStack { Label("Category", systemImage: "folder"); Spacer(); Text(categoryTitle).foregroundStyle(.secondary) }
                    }
                    Button { categoryName = ""; addCategory = true } label: { Label("Create category", systemImage: "folder.badge.plus") }
                    if let category {
                        Button("Remove category", role: .destructive) { deleteCategory = category }
                    }
                    Button { newTitle = ""; creatingCourse = true } label: { Label("New empty course", systemImage: "plus.rectangle.on.folder") }
                    Button { picking = .zip } label: { Label("Import course ZIP", systemImage: "square.and.arrow.down") }
                        .disabled(library.busy)
                }
                TextField(selected == nil ? "Search courses" : "Search materials and folders", text: $search)
            }
            if let course = selected {
                Section("Course materials") {
                    let list = rows(course)
                    if list.isEmpty {
                        Text(search.isEmpty ? "This course is empty. Use New folder, Add files, Import folder or Insert sample above." : "No matching files or folders.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(list) { row in itemRow(row, course: course) }
                }
                #if os(macOS)
                .dropDestination(for: URL.self) { urls, _ in dropped(urls, parent: nil) }
                #endif
            } else {
                let featured = featuredCourses
                if !featured.isEmpty {
                    Section(CampusCourseFlags.featuredSection) {
                        ForEach(featured) { course in courseRow(course) }
                    }
                }
                Section("\(courses.count - featured.count) courses") {
                    ForEach(courses.filter { !courseFlags.isFeatured(CampusCourseFlags.key(external: $0.id)) }) { course in courseRow(course) }
                    if courses.isEmpty { Text("Create an empty course or import a ZIP archive.").foregroundStyle(.secondary) }
                }
            }
        }
        .task { await library.prepareProgress() }
        .onAppear { if let initialCourse, library.course(initialCourse) != nil { selection = initialCourse } }
        #if os(iOS)
        // A UIKit picker avoids competing with the Moodle view's own fileImporter.
        .sheet(item: $picking) { request in
            ExternalDocumentPicker(types: request.types, multiple: request.multiple) { urls in
                picking = nil
                handle(urls, for: request)
            }
        }
        #else
        .fileImporter(isPresented: Binding(get: { picking != nil }, set: { if !$0 { picking = nil } }),
                      allowedContentTypes: picking?.types ?? [.item], allowsMultipleSelection: picking?.multiple ?? false) { result in
            let request = picking
            picking = nil
            switch result {
            case .success(let urls): if let request { handle(urls, for: request) }
            case .failure(let error): library.error = error.localizedDescription
            }
        }
        #endif
        .sheet(isPresented: $showingMarks) {
            CampusMarksView(title: selected?.title ?? "External course", groups: markGroups) { group, entry in
                showingMarks = false
                CampusPageRequest.request(group.url, page: entry.page)
                let file = markFiles[group.url.path] ?? MoodleFile(url: group.url)
                #if os(iOS)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { onOpen(file) }
                #else
                onOpen(file)
                #endif
            } close: { showingMarks = false }
        }
        .alert("Create category", isPresented: $addCategory) {
            TextField("Category name", text: $categoryName)
            Button("Create") { if let id = library.addCategory(categoryName) { category = id; uncategorized = false } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("New empty course", isPresented: $creatingCourse) {
            TextField("Course name", text: $newTitle)
            Button("Create") {
                if let id = library.createCourse(newTitle, category: uncategorized ? nil : category) {
                    selection = id; search = ""; expanded = []; exported = nil
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Add files and folders to it one by one afterwards.") }
        .alert("Rename course", isPresented: Binding(get: { renameCourse != nil }, set: { if !$0 { renameCourse = nil } })) {
            TextField("Course name", text: $newTitle)
            Button("Save") { if let course = renameCourse { library.rename(course, title: newTitle) }; renameCourse = nil }
            Button("Cancel", role: .cancel) { renameCourse = nil }
        }
        .alert("New folder", isPresented: Binding(get: { newFolderParent != nil }, set: { if !$0 { newFolderParent = nil } })) {
            TextField("Folder name", text: $folderName)
            Button("Create") {
                if let course = selected, let parent = newFolderParent {
                    library.addFolder(folderName, parent: parent, to: course)
                    if let parent { expanded.insert(parent) }
                }
                newFolderParent = nil
            }
            Button("Cancel", role: .cancel) { newFolderParent = nil }
        }
        .sheet(item: $movingItem) { item in
            if let course = selected {
                let folders = library.moveTargets(for: item, in: course).map {
                    CampusMoveTarget(id: $0.id, name: $0.name, depth: $0.depth, symbol: "folder.fill", current: $0.id == item.parent)
                }
                CampusMoveSheet(itemName: item.name,
                                footer: item.folder ? "The folder moves with everything inside it." : "Choose where the file should go.",
                                targets: [CampusMoveTarget(id: "", name: "Course top level", depth: 0, symbol: "tray.full", current: item.parent == nil)] + folders) { target in
                    let parent: String? = target.id.isEmpty ? nil : target.id
                    library.moveItem(item, to: parent, in: course)
                    offerMoveUndo(item, from: item.parent, to: parent, course: course)
                    if let parent { expanded.insert(parent) }
                    movingItem = nil
                } cancel: { movingItem = nil }
            }
        }
        .alert("Rename", isPresented: Binding(get: { renamingItem != nil }, set: { if !$0 { renamingItem = nil } })) {
            TextField("Name", text: $itemName)
            Button("Save") {
                if let item = renamingItem, let course = selected { library.renameItem(item, to: itemName, in: course) }
                renamingItem = nil
            }
            Button("Cancel", role: .cancel) { renamingItem = nil }
        }
        // Alerts, not confirmation dialogs: on iPad a dialog attached to the
        // whole screen shows as an empty popover under the title.
        .alert(deletingItem?.folder == true ? "Delete this folder and everything in it?" : "Delete this file?",
               isPresented: Binding(get: { deletingItem != nil }, set: { if !$0 { deletingItem = nil } })) {
            Button("Delete", role: .destructive) {
                if let item = deletingItem, let course = selected {
                    let result = library.deleteItem(item, in: course)
                    CampusUndo.shared.offer("Deleted \u{201C}" + item.name + "\u{201D}", expire: result.expire, undo: result.undo)
                }
                deletingItem = nil
            }
            Button("Cancel", role: .cancel) { deletingItem = nil }
        } message: {
            Text(selected?.syncs == true ? "It is also deleted on your other devices. You can undo for a few seconds." : "You can undo for a few seconds.")
        }
        .alert("Delete \u{201C}\(removing?.title ?? "this course")\u{201D} and its files?",
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Delete", role: .destructive) {
                if let course = removing { library.remove(course); if selection == course.id { selection = nil } }
                removing = nil
            }
            Button("Cancel", role: .cancel) { removing = nil }
        } message: {
            Text(removing?.syncs == true ? "The course is synced, so it is also deleted on your other devices." : "It is deleted on this device only.")
        }
        .alert("Remove category?", isPresented: Binding(get: { deleteCategory != nil }, set: { if !$0 { deleteCategory = nil } })) {
            Button("Remove category", role: .destructive) {
                if let id = deleteCategory { library.removeCategory(id); if category == id { category = nil } }
                deleteCategory = nil
            }
            Button("Cancel", role: .cancel) { deleteCategory = nil }
        } message: { Text("Its courses become uncategorized; nothing is deleted.") }
        .alert("External courses", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button("OK") { library.error = nil }
        } message: { Text(library.error ?? "") }
    }

    @ViewBuilder private func itemRow(_ row: Row, course: ExternalCourse) -> some View {
        let item = row.item
        HStack(spacing: 8) {
            Button {
                if item.folder {
                    if !search.isEmpty { search = ""; reveal(item, in: course) }
                    else if expanded.contains(item.id) { expanded.remove(item.id) }
                    else { expanded.insert(item.id) }
                } else if let url = library.file(item, course: course) {
                    onOpen(CampusStudyPDF.preferred(MoodleFile(url: url)))
                } else {
                    library.error = library.status(item, in: course) ?? "The local file is missing."
                }
            } label: {
                HStack(spacing: 9) {
                    if item.folder {
                        Image(systemName: expanded.contains(item.id) ? "chevron.down" : "chevron.right").font(.caption)
                    }
                    Image(systemName: item.folder ? "folder.fill" : "doc")
                        .foregroundStyle(item.folder ? Color.orange : Color.accentColor)
                    VStack(alignment: .leading) {
                        Text(item.name).foregroundStyle(.primary)
                        if !search.isEmpty {
                            let place = library.path(of: item, in: course)
                            if !place.isEmpty { Text(place).font(.caption).foregroundStyle(.secondary) }
                        }
                        if let status = library.status(item, in: course) {
                            Text(status).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if !item.folder {
                let viewed = library.viewed(item, in: course)
                Button { library.toggle(item, in: course) } label: {
                    Image(systemName: viewed ? "checkmark.circle.fill" : "circle")
                        .font(.title3).foregroundStyle(viewed ? Color.green : Color.secondary)
                        .frame(minWidth: 32, minHeight: 36)
                }.buttonStyle(.borderless).accessibilityLabel(viewed ? "Mark as not viewed" : "Mark as viewed")
            }
        }
        .padding(.leading, CGFloat(min(row.depth, 8)) * 16)
        #if os(macOS)
        .dropDestination(for: URL.self) { urls, _ in dropped(urls, parent: item.folder ? item.id : item.parent) }
        #endif
        .contextMenu {
            if item.folder {
                addMenu(parent: item.id)
                Divider()
            }
            Button { movingItem = item } label: { Label("Move to…", systemImage: "folder") }
            if let parent = item.parent {
                let outside = library.visibleItems(course).first { $0.id == parent }?.parent
                Button {
                    library.moveItem(item, to: outside, in: course)
                    offerMoveUndo(item, from: item.parent, to: outside, course: course)
                } label: {
                    Label("Move out of folder", systemImage: "arrow.up.left")
                }
            }
            Button { itemName = item.name; renamingItem = item } label: { Label("Rename", systemImage: "pencil") }
            Button(role: .destructive) { deletingItem = item } label: { Label("Delete", systemImage: "trash") }
        }
    }

    private func handle(_ urls: [URL], for request: Picking) {
        guard !urls.isEmpty else { return }
        switch request {
        case .zip:
            let targetCategory = uncategorized ? nil : category
            Task {
                if let id = await library.importZIP(urls[0], category: targetCategory) {
                    selection = id; expanded = []; search = ""; exported = nil
                }
            }
        case .files(let parent), .folder(let parent):
            guard let course = selected else { return }
            if let parent { expanded.insert(parent) }
            Task { await library.add(urls, parent: parent, to: course) }
        }
    }
}

#if os(iOS)
// Use a dedicated UIKit document picker rather than competing with the
// enclosing Moodle view's SwiftUI fileImporter.
private struct ExternalDocumentPicker: UIViewControllerRepresentable {
    let types: [UTType]
    let multiple: Bool
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: false)
        picker.allowsMultipleSelection = multiple
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {
        context.coordinator.onPick = onPick
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { onPick(urls) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onPick([]) }
    }
}
#endif
