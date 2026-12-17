import SwiftUI
import Foundation
import CryptoKit
import PDFKit
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// Explicit export/import only. Never read or modify another app's private library.
// One current copy per representation; newer transfers replace older copies only after a successful index write.
private struct CampusNoteVersion: Codable, Identifiable, Equatable {
    let digest: String
    let kind: String
    let ext: String
    let date: Date
    let device: String
    var id: String { kind + "-" + digest + "-" + ext }
    var label: String { kind == "file" ? "Imported file" : kind == "original" ? "Original PDF" : ext == "goodnotes" ? "Editable GoodNotes file" : "Annotated PDF" }
}
// Immutable placement, keyed by Moodle course ID and folder activity ID.
extension Notification.Name {
    /// userInfo: "old" and "new" campus-local URLs of a personal file.
    static let campusPersonalFileMoved = Notification.Name("CampusStream.personalFileMoved")
}
/// Mutable holder for an ID captured by a closure.
private final class CampusIDBox {
    var id: String
    init(_ id: String) { self.id = id }
}

private struct CampusPDFPlacement: Codable, Equatable {
    let courseID: String
    let folderKey: String
    let folderTitle: String
    let originalDigest: String
    var importID: String? = nil
    static func moodleKey(_ url: URL, paths: Set<String>) -> String? {
        guard url.scheme == "https",
              ["moodle.tum.de", "www.moodle.tum.de"].contains(url.host?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              paths.contains(url.path),
              let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value,
              let id = Int(raw), id > 0 else { return nil }
        return url.path + "?id=" + String(id)
    }
    static func course(_ url: URL) -> String? { moodleKey(url, paths: ["/course/view.php"]) }
    static func folder(_ url: URL) -> String? {
        if url.scheme == "campus-local", url.host == "folder",
           let id = UUID(uuidString: url.lastPathComponent),
           url.absoluteString == "campus-local://folder/" + id.uuidString.lowercased() { return url.absoluteString }
        if let course = Self.course(url),
           let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "section" })?.value,
           let section = Int(value), section >= 0 {
            return course + "&section=" + String(section)
        }
        return moodleKey(url, paths: ["/course/section.php", "/mod/folder/view.php"])
    }
    static func validFolderKey(_ key: String) -> Bool {
        guard let url = URL(string: key.hasPrefix("campus-local:") ? key : "https://moodle.tum.de" + key) else { return false }
        return folder(url) == key
    }
    var documentID: String {
        SHA256.hash(data: Data(("campus-import-v1|" + courseID + "|" + folderKey + "|" + originalDigest + (importID.map { "|" + $0 } ?? "")).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
    var valid: Bool {
        guard let c = URL(string: "https://moodle.tum.de" + courseID),
              Self.course(c) == courseID, Self.validFolderKey(folderKey),
              originalDigest.count == 64,
              originalDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              folderTitle.count <= 200, importID == nil || UUID(uuidString: importID!)?.uuidString.lowercased() == importID else { return false }
        return true
    }
}
private struct CampusNoteRecord: Codable, Identifiable, Equatable {
    let id: String
    var title: String
    var versions: [CampusNoteVersion]
    var placement: CampusPDFPlacement? = nil
}
private struct CampusNotePayload: Codable {
    let documentID: String
    let title: String
    let version: CampusNoteVersion
    let data: Data
    var placement: CampusPDFPlacement? = nil
}
private struct CampusNoteArchive: Codable {
    let format: Int
    let files: [CampusNotePayload]
}
private enum CampusNotesError: LocalizedError {
    case unsupported, invalid, tooLarge, missing, annotationConflict
    var errorDescription: String? {
        switch self {
        case .unsupported: return "Choose an exported PDF or .goodnotes document, not a backup ZIP."
        case .invalid: return "This document or transfer archive is invalid."
        case .tooLarge: return "This transfer exceeds the size limit. Export one document at a time (up to 64 MB of files)."
        case .missing: return "A saved version could not be found."
        case .annotationConflict: return "A newer annotated PDF arrived during editing. Your edited copy was kept in the return queue; review it before importing."
        }
    }
}
/// Lets the Wi-Fi transport (CampusWiFiSync.swift) use the sync spool
/// without exposing the private note library.
@MainActor enum CampusSyncHooks {
    static var spoolEnabled: Bool { CampusNoteLibrary.shared.usbEnabled }
    static func enableSpool() { if !CampusNoteLibrary.shared.usbEnabled { CampusNoteLibrary.shared.setUSB(true) } }
    static func tick() { CampusNoteLibrary.shared.usbTick() }
}

@MainActor private final class CampusNoteLibrary: ObservableObject {
    static let shared = CampusNoteLibrary()
    @Published private(set) var records: [CampusNoteRecord] = []
    @Published private(set) var usbEnabled = UserDefaults.standard.bool(forKey: "CampusNotes.usbEnabled")
    @Published private(set) var usbStatus = "Automatic USB sync is off."
    @Published private(set) var usbExchangeStatus = ""
    private struct USBExchangeReceipt: Decodable {
        let timestamp: Double
        let received: Int
        let sent: Int
    }
    private func updateUSBExchangeStatus() {
        #if os(iOS)
        let receiptURL = usbRoot.appendingPathComponent("last-exchange.json")
        guard let data = try? Data(contentsOf: receiptURL), data.count < 4096,
              let receipt = try? JSONDecoder().decode(USBExchangeReceipt.self, from: data),
              receipt.timestamp.isFinite, receipt.received >= 0, receipt.sent >= 0 else {
            usbExchangeStatus = "Waiting for the Mac USB helper. Authorize this device using setup on the Mac."
            return
        }
        let date = Date(timeIntervalSince1970: receipt.timestamp)
        let age = Date().timeIntervalSince(date)
        let last = date.formatted(date: .abbreviated, time: .standard)
        usbExchangeStatus = age >= -60 && age < 45
            ? "Mac helper connected. Last exchange: " + last
            : "No recent Mac exchange. Last contact: " + last
        #endif
    }
    @Published private(set) var returnNotice = ""
    @Published private(set) var pendingReturns: [URL] = []
    private var returnSamples: [URL: ReturnSample] = [:]
    private struct ReturnSample: Equatable {
        let size: Int
        let date: Date
    }
    private var pendingDirectory: URL { root.appendingPathComponent("PendingReturns", isDirectory: true) }
    private var handoffDirectory: URL { root.appendingPathComponent("GoodNotesHandoff", isDirectory: true) }
    private var returnDirectory: URL {
        #if os(iOS)
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GoodNotes Return", isDirectory: true)
        #else
        return root.deletingLastPathComponent().appendingPathComponent("GoodNotes Return", isDirectory: true)
        #endif
    }
    // Durable deletion markers prevent a disconnected peer from restoring deleted personal files.
    private var deletedIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "CampusNotes.deletedPersonalIDs") ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: "CampusNotes.deletedPersonalIDs") }
    }
    private var usbPrepared = false
    private var usbFailures = Set<String>()
    private var lastUSBPublish = Date.distantPast
    private var usbRoot: URL {
        #if os(iOS)
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CampusStreamUSB", isDirectory: true)
        #else
        return root.deletingLastPathComponent().appendingPathComponent("CampusStreamUSB", isDirectory: true)
        #endif
    }
    private var outgoing: URL { usbRoot.appendingPathComponent("outbox", isDirectory: true) }
    private var incoming: URL { usbRoot.appendingPathComponent("inbox", isDirectory: true) }
    private var marker: URL { usbRoot.appendingPathComponent("enabled", isDirectory: false) }
    private let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CampusStream/StudyNotes", isDirectory: true)
    private let maxBytes = 64_000_000
    private var indexURL: URL { root.appendingPathComponent("index.json") }
    private init() {
        if let data = try? Data(contentsOf: indexURL),
           let saved = try? JSONDecoder().decode([CampusNoteRecord].self, from: data) {
            records = saved.filter { Self.isDigest($0.id) && $0.versions.allSatisfy(Self.validVersion) }
            // Migrate old history on launch. Prefer an existing readable copy, and
            // never delete any prior data until the compacted index is durable.
            let previous = records
            let compact = previous.map { record -> CampusNoteRecord in
                var item = record
                var kept: [CampusNoteVersion] = []
                for group in Dictionary(grouping: record.versions, by: Self.slot).values {
                    let sorted = group.sorted(by: Self.newer)
                    if let best = sorted.first(where: { url($0, in: record) != nil }) ?? sorted.first {
                        kept.append(best)
                    }
                }
                item.versions = kept.sorted(by: Self.newer)
                return item
            }
            if compact != previous {
                do {
                    try saveIndex(compact)
                    for old in previous {
                        if let current = record(old.id) { prune(old, keeping: current) }
                    }
                } catch { records = previous }
            }
        }
    }
    private static func slot(_ v: CampusNoteVersion) -> String { v.kind + ":" + v.ext }
    private static func newer(_ a: CampusNoteVersion, _ b: CampusNoteVersion) -> Bool {
        if a.date != b.date { return a.date > b.date }
        // Stable ordering on both devices for equal timestamps.
        return a.id > b.id
    }
    private func prune(_ old: CampusNoteRecord, keeping current: CampusNoteRecord) {
        let retained = Set(current.versions.map(\.id))
        for v in old.versions where !retained.contains(v.id) {
            guard Self.validVersion(v), Self.isDigest(old.id) else { continue }
            let directory = root.appendingPathComponent(old.id, isDirectory: true)
                .appendingPathComponent(v.id, isDirectory: true)
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: handoffDirectory.appendingPathComponent(old.id, isDirectory: true).appendingPathComponent(v.id, isDirectory: true))
        }
    }
    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private static func isDigest(_ s: String) -> Bool {
        s.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private static func validVersion(_ v: CampusNoteVersion) -> Bool {
        isDigest(v.digest) && ((v.kind == "file" && v.ext == "bin") ||
            (["original", "annotated"].contains(v.kind) && ["pdf", "goodnotes"].contains(v.ext) && (v.kind != "original" || v.ext == "pdf")))
    }
    // Same resource ID on Mac and iPad; strip all session parameters and hosts.
    // Unknown origins use the actual PDF fingerprint instead of a filename.
    private static func sourceIdentity(_ source: URL?) -> String? {
        if let u = source, u.scheme == "https",
           ["moodle.tum.de", "www.moodle.tum.de"].contains(u.host?.lowercased() ?? ""),
           u.user == nil, u.password == nil {
            if u.path == "/mod/resource/view.php",
               let raw = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value,
               let id = Int(raw), id > 0 {
                return hash(Data("moodle-resource:\(id)".utf8))
            }
            if u.path.hasPrefix("/pluginfile.php/") {
                return hash(Data(("moodle-file:" + u.path).utf8))
            }
        }
        return nil
    }
    private static func identity(source: URL?, data: Data) -> String {
        sourceIdentity(source) ?? hash(data)
    }
    // A normal Moodle tap can resolve an existing annotation before fetching
    // the original. Match only stable resource identity, never filenames.
    func savedPDF(source: URL) -> MoodleFile? {
        guard let id = Self.sourceIdentity(source) else { return nil }
        return pdf(id: id, annotated: true, source: source)
    }
    private func pdf(id: String, annotated: Bool, source: URL?) -> MoodleFile? {
        guard let item = record(id),
              let version = item.versions.first(where: { $0.kind == (annotated ? "annotated" : "original") && $0.ext == "pdf" }),
              let local = url(version, in: item) else { return nil }
        return MoodleFile(url: local, source: source, studyID: id, isAnnotation: annotated)
    }
    private func existingID(for file: MoodleFile, allowHash: Bool) -> String? {
        if let id = file.studyID, record(id) != nil { return id }
        if let id = Self.sourceIdentity(file.source), record(id) != nil { return id }
        guard allowHash, !file.isAnnotation, file.url.pathExtension.lowercased() == "pdf",
              let bytes = try? read(file.url, maximum: maxBytes) else { return nil }
        let id = Self.hash(bytes)
        return record(id) != nil ? id : nil
    }
    func fileForStoredPath(_ url: URL) -> MoodleFile? {
        let base = root.standardizedFileURL.path + "/"
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(base) else { return nil }
        let parts = path.dropFirst(base.count).split(separator: "/").map(String.init)
        guard parts.count == 3, Self.isDigest(parts[0]), let item = record(parts[0]) else { return nil }
        let annotated = item.versions.first { $0.id == parts[1] }?.kind == "annotated"
        return preferredPDF(MoodleFile(url: url, studyID: item.id, isAnnotation: annotated))
    }
    func preferredPDF(_ file: MoodleFile) -> MoodleFile {
        guard file.url.pathExtension.lowercased() == "pdf",
              let id = existingID(for: file, allowHash: true) else { return file }
        if let annotated = pdf(id: id, annotated: true, source: file.source) { return annotated }
        // The last-opened entry may refer to a removed/replaced annotation.
        if file.isAnnotation, let original = pdf(id: id, annotated: false, source: file.source) { return original }
        return file
    }
    func alternatePDF(_ file: MoodleFile) -> MoodleFile? {
        guard file.url.pathExtension.lowercased() == "pdf",
              let id = existingID(for: file, allowHash: true) else { return nil }
        return pdf(id: id, annotated: !file.isAnnotation, source: file.source)
    }
    private static var device: String {
        #if os(macOS)
        return "Mac"
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #endif
    }
    private static func safeTitle(_ s: String) -> String {
        let clean = s.components(separatedBy: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))).joined(separator: "_")
        let name = String(clean.prefix(120)).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name == "." || name == ".." ? "Document" : name
    }
    func record(_ id: String?) -> CampusNoteRecord? { records.first { $0.id == id } }
    // A readable title plus a stable full document identifier. Preserve the
    // prefix in GoodNotes; the title can be edited without losing association.
    private func taggedName(_ record: CampusNoteRecord, ext: String) -> String {
        let scalars = Self.safeTitle(record.title).unicodeScalars.prefix(32)
        let short = String(String.UnicodeScalarView(scalars))
        return "CS-" + record.id + " - " + short + "." + ext
    }
    func returnID(_ filename: String) -> String? {
        guard filename.count >= 67, filename.prefix(3).lowercased() == "cs-" else { return nil }
        let id = String(filename.dropFirst(3).prefix(64)).lowercased()
        return Self.isDigest(id) && record(id) != nil ? id : nil
    }
    func handoff(_ version: CampusNoteVersion, in record: CampusNoteRecord) -> URL? {
        guard let source = url(version, in: record) else { return nil }
        do {
            // Share a separate tagged copy, not the current library file.
            let folder = handoffDirectory.appendingPathComponent(record.id, isDirectory: true)
                .appendingPathComponent(version.id, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let target = folder.appendingPathComponent(taggedName(record, ext: version.ext))
            if !FileManager.default.fileExists(atPath: target.path) {
                let data = try read(source, maximum: maxBytes)
                try validate(data, version: version)
                try data.write(to: target, options: .atomic)
            }
            return target
        } catch { returnNotice = "Could not prepare GoodNotes copy: " + error.localizedDescription; return nil }
    }
    func dismissReturnNotice() { returnNotice = "" }
    private func ensureReturnFolders() throws {
        for folder in [returnDirectory, pendingDirectory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }
    private func refreshPendingReturns() {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: pendingDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: [])) ?? []
        let files = folders.flatMap { folder -> [URL] in
            guard UUID(uuidString: folder.lastPathComponent) != nil,
                  (try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory) == true else { return [] }
            return (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? []
        }.filter { ["pdf", "goodnotes"].contains($0.pathExtension.lowercased()) }
        if pendingReturns != files { pendingReturns = files.sorted { $0.path < $1.path } }
    }
    private func stageReturn(_ source: URL) throws -> URL {
        guard source.isFileURL, ["pdf", "goodnotes"].contains(source.pathExtension.lowercased()) else { throw CampusNotesError.unsupported }
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let info = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw CampusNotesError.invalid }
        let bytes = try read(source, maximum: maxBytes)
        let ext = source.pathExtension.lowercased()
        if ext == "pdf", bytes.prefix(1024).range(of: Data("%PDF-".utf8)) == nil { throw CampusNotesError.invalid }
        try ensureReturnFolders()
        let folder = pendingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let target = folder.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try bytes.write(to: target, options: .atomic)
            if let date = info.contentModificationDate {
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: target.path)
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        refreshPendingReturns()
        return target
    }
    func acceptReturn(_ source: URL) {
        do {
            let staged = try stageReturn(source)
            if let id = returnID(staged.lastPathComponent) { try assignReturn(staged, to: id) }
            else { returnNotice = "Export received. Open GoodNotes & study notes and assign the file to its lecture." }
        } catch { returnNotice = "GoodNotes return: " + error.localizedDescription }
    }
    func assignReturn(_ file: URL, to id: String) throws {
        guard pendingReturns.contains(file), let item = record(id) else { throw CampusNotesError.missing }
        let changed = try importAnnotation(file, documentID: id)
        try FileManager.default.removeItem(at: file.deletingLastPathComponent())
        refreshPendingReturns()
        returnNotice = changed ? "Saved latest notes for \(item.title)." : "Identical or older notes ignored for \(item.title)."
        if usbEnabled { returnNotice += " Ready for USB sync." }
    }
    func discardReturn(_ file: URL) throws {
        guard pendingReturns.contains(file) else { throw CampusNotesError.missing }
        try FileManager.default.removeItem(at: file.deletingLastPathComponent())
        refreshPendingReturns()
    }
    func returnTick() {
        do {
            try ensureReturnFolders()
            refreshPendingReturns()
            // Retry matched files from an interrupted import; keep unknown
            // filenames for explicit assignment instead of guessing.
            for file in pendingReturns.prefix(20) {
                if let id = returnID(file.lastPathComponent) {
                    do { try assignReturn(file, to: id) }
                    catch { returnNotice = "A return could not be saved: " + error.localizedDescription }
                }
            }
            let fm = FileManager.default
            let files = try fm.contentsOfDirectory(at: returnDirectory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
            var next: [URL: ReturnSample] = [:]
            for file in files.prefix(100) where ["pdf", "goodnotes"].contains(file.pathExtension.lowercased()) {
                let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      let size = values.fileSize, size > 0, let date = values.contentModificationDate else { continue }
                let sample = ReturnSample(size: size, date: date)
                next[file] = sample
                // Wait for two matching foreground samples. Never consume a
                // partially written export or delete it before staging succeeds.
                guard returnSamples[file] == sample else { continue }
                do {
                    let staged = try stageReturn(file)
                    let after = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    guard after.fileSize == size, after.contentModificationDate == date else {
                        try discardReturn(staged)
                        next.removeValue(forKey: file)
                        continue
                    }
                    try fm.removeItem(at: file)
                    next.removeValue(forKey: file)
                    if let id = returnID(staged.lastPathComponent) { try assignReturn(staged, to: id) }
                    else { returnNotice = "Export received. Choose its lecture in GoodNotes & study notes." }
                } catch { returnNotice = "GoodNotes return: " + error.localizedDescription }
            }
            returnSamples = next
        } catch { returnNotice = "GoodNotes return folder: " + error.localizedDescription }
    }
    private func read(_ url: URL, maximum: Int, allowEmpty: Bool = false) throws -> Data {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size > 0 || allowEmpty else { throw CampusNotesError.invalid }
        guard size <= maximum else { throw CampusNotesError.tooLarge }
        let data = try Data(contentsOf: url)
        guard data.count <= maximum else { throw CampusNotesError.tooLarge }
        return data
    }
    private func validate(_ data: Data, version: CampusNoteVersion) throws {
        guard Self.validVersion(version), (!data.isEmpty || version.kind == "file"), data.count <= maxBytes,
              Self.hash(data) == version.digest else { throw CampusNotesError.invalid }
        if version.ext == "pdf" {
            guard data.prefix(1024).range(of: Data("%PDF-".utf8)) != nil else { throw CampusNotesError.invalid }
        }
    }
    private func saveIndex(_ next: [CampusNoteRecord]) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(next).write(to: indexURL, options: .atomic)
        records = next
        CampusImportedPDFs.shared.changed()
    }
    private func storageName(_ version: CampusNoteVersion, title: String) -> String {
        if version.kind == "file" { return title }
        return Self.safeTitle(title) + "." + version.ext
    }
    func url(_ version: CampusNoteVersion, in record: CampusNoteRecord) -> URL? {
        guard Self.isDigest(record.id), Self.validVersion(version) else { return nil }
        let file = root.appendingPathComponent(record.id, isDirectory: true)
            .appendingPathComponent(version.id, isDirectory: true)
            .appendingPathComponent(storageName(version, title: record.title))
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }
    private func add(_ payload: CampusNotePayload) throws -> Bool {
        guard Self.isDigest(payload.documentID) else { throw CampusNotesError.invalid }
        try validate(payload.data, version: payload.version)
        if payload.version.kind == "file" {
            guard let p = payload.placement, p.originalDigest == payload.version.digest,
                  !payload.title.isEmpty, payload.title != ".", payload.title != "..",
                  !payload.title.contains("/"), payload.title.utf8.count <= 255,
                  !payload.title.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw CampusNotesError.invalid }
        }
        if deletedIDs.contains(payload.documentID) { return false }
        if let placement = payload.placement, CampusPersonalFolders.shared.isDeletedKey(placement.folderKey) { return false }
        var next = records
        if let placement = payload.placement {
            guard placement.valid, placement.documentID == payload.documentID,
                  payload.version.kind != "original" || payload.version.digest == placement.originalDigest else { throw CampusNotesError.invalid }
        }
        var item = record(payload.documentID) ?? CampusNoteRecord(id: payload.documentID, title: payload.version.kind == "file" ? payload.title : Self.safeTitle(payload.title), versions: [], placement: payload.placement)
        if let placement = payload.placement, let existing = item.placement, existing != placement {
            // Folder title may change on Moodle, but placement identity must not.
            guard existing.documentID == placement.documentID else { throw CampusNotesError.invalid }
        }
        let previous = item
        let recoveredPlacement = item.placement == nil && payload.placement != nil
        if recoveredPlacement { item.placement = payload.placement }
        let slot = Self.slot(payload.version)
        if let latest = item.versions.filter({ Self.slot($0) == slot }).sorted(by: Self.newer).first,
           url(latest, in: item) != nil {
            if latest.id == payload.version.id {
                // A re-export of identical bytes need not duplicate the file.
                // Converge metadata so the USB helper does not resend it forever.
                if Self.newer(payload.version, latest) || recoveredPlacement {
                    item.versions.removeAll { Self.slot($0) == slot }
                    item.versions.append(Self.newer(payload.version, latest) ? payload.version : latest)
                    item.versions.sort(by: Self.newer)
                    if let i = next.firstIndex(where: { $0.id == item.id }) { next[i] = item }
                    try saveIndex(next)
                    if usbEnabled, let chosen = item.versions.first(where: { Self.slot($0) == slot }) {
                        do { try publishUSB(item, version: chosen) } catch { usbStatus = "USB staging failed: " + error.localizedDescription }
                    }
                }
                return false
            }
            // Archive timestamps describe the original export/import, not the USB copy date.
            guard Self.newer(payload.version, latest) else { return false }
        }
        let directory = root.appendingPathComponent(item.id, isDirectory: true)
            .appendingPathComponent(payload.version.id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = directory.appendingPathComponent(storageName(payload.version, title: item.title))
        try payload.data.write(to: target, options: .atomic)
        item.versions.removeAll { Self.slot($0) == slot }
        item.versions.append(payload.version)
        item.versions.sort(by: Self.newer)
        if let i = next.firstIndex(where: { $0.id == item.id }) { next[i] = item } else { next.append(item) }
        next.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        try saveIndex(next)
        prune(previous, keeping: item)
        if usbEnabled { do { try publishUSB(item, version: payload.version) } catch { usbStatus = "USB staging failed: " + error.localizedDescription } }
        return true
    }
    func importIntoFolder(_ files: [URL], course: URL, folder: MoodleLink) throws {
        for file in files { try importFile(file, course: course, folder: folder, unique: false) }
    }
    private func importFile(_ file: URL, course: URL, folder: MoodleLink, unique: Bool) throws {
        guard let courseID = CampusPDFPlacement.course(course),
              let folderKey = CampusPDFPlacement.folder(folder.url),
              folder.url.scheme != "campus-local" || CampusPersonalFolders.shared.contains(folder.url, course: course) else { throw CampusNotesError.invalid }
        let isPDF = file.pathExtension.lowercased() == "pdf"
        let bytes = try read(file, maximum: maxBytes, allowEmpty: !isPDF)
        if isPDF {
            guard let document = PDFDocument(data: bytes), document.pageCount > 0 else { throw CampusNotesError.invalid }
        }
        let digest = Self.hash(bytes)
        var placement = CampusPDFPlacement(courseID: courseID, folderKey: folderKey,
            folderTitle: String(folder.title.prefix(200)), originalDigest: digest)
        if unique || !isPDF || deletedIDs.contains(placement.documentID) { placement.importID = UUID().uuidString.lowercased() }
        let version = CampusNoteVersion(digest: digest, kind: isPDF ? "original" : "file", ext: isPDF ? "pdf" : "bin", date: Date(), device: Self.device)
        _ = try add(CampusNotePayload(documentID: placement.documentID,
            title: isPDF ? file.deletingPathExtension().lastPathComponent : file.lastPathComponent,
            version: version, data: bytes, placement: placement))
    }
    // Copy an entire selected directory, including empty subdirectories.
    // Do not follow symbolic links or import anything outside the selected tree.
    func importDirectories(_ directories: [URL], course: URL, parent: URL?) throws {
        var count = 0
        let fm = FileManager.default
        func visit(_ source: URL, parent: URL?, depth: Int) throws {
            guard depth <= 16, count < 5000 else { throw CampusNotesError.tooLarge }
            let info = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard info.isDirectory == true, info.isSymbolicLink != true else { throw CampusNotesError.invalid }
            count += 1
            let folder = try CampusPersonalFolders.shared.create(source.lastPathComponent, course: course, parent: parent, reuseExisting: false)
            let children = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            for child in children {
                guard count < 5000 else { throw CampusNotesError.tooLarge }
                let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
                if values.isSymbolicLink == true { continue }
                if values.isDirectory == true { try visit(child, parent: folder.url, depth: depth + 1) }
                else if values.isRegularFile == true {
                    count += 1
                    try importFile(child, course: course, folder: folder, unique: true)
                }
            }
        }
        for directory in directories {
            let access = directory.startAccessingSecurityScopedResource()
            defer { if access { directory.stopAccessingSecurityScopedResource() } }
            try visit(directory, parent: parent, depth: 0)
        }
    }
    /// Your own files in every course (for searching all materials).
    func allImportedLinks() -> [MoodleLink] { importedLinks(courseID: nil, key: nil) }
    func importedLinks(course: URL, folder: URL?) -> [MoodleLink] {
        guard let courseID = CampusPDFPlacement.course(course) else { return [] }
        let key = folder.flatMap(CampusPDFPlacement.folder)
        if folder != nil && key == nil { return [] }
        return importedLinks(courseID: courseID, key: key)
    }
    private func importedLinks(courseID: String?, key: String?) -> [MoodleLink] {
        records.compactMap { record in
            guard let p = record.placement, p.valid, courseID == nil || p.courseID == courseID, p.documentID == record.id,
                  key == nil || p.folderKey == key,
                  !deletedIDs.contains(record.id), !CampusPersonalFolders.shared.isDeletedKey(p.folderKey) else { return nil }
            if let version = record.versions.first(where: { $0.kind == "file" }),
               url(version, in: record) != nil, let link = URL(string: "campus-local://file/" + record.id) {
                return MoodleLink(title: record.title, url: link, section: p.folderTitle)
            }
            guard pdf(id: record.id, annotated: true, source: nil) != nil || pdf(id: record.id, annotated: false, source: nil) != nil,
                  let link = URL(string: "campus-local://pdf/" + record.id + ".pdf") else { return nil }
            return MoodleLink(title: record.title + ".pdf", url: link, section: p.folderTitle)
        }
    }
    func importedFile(_ url: URL) -> MoodleFile? {
        guard url.scheme == "campus-local", ["pdf", "file"].contains(url.host ?? ""),
              let item = record(url.deletingPathExtension().lastPathComponent),
              !deletedIDs.contains(item.id),
              item.placement?.valid == true, item.placement?.documentID == item.id else { return nil }
        if let version = item.versions.first(where: { $0.kind == "file" }), let local = self.url(version, in: item) {
            return MoodleFile(url: local, studyID: item.id)
        }
        return pdf(id: item.id, annotated: true, source: nil) ?? pdf(id: item.id, annotated: false, source: nil)
    }
    func register(_ file: MoodleFile) throws -> String {
        // A selected annotated PDF is a library view, never a new original.
        if let id = file.studyID, record(id) != nil { return id }
        guard !file.isAnnotation, file.url.pathExtension.lowercased() == "pdf" else { throw CampusNotesError.unsupported }
        let data = try read(file.url, maximum: maxBytes)
        let id = Self.identity(source: file.source, data: data)
        let version = CampusNoteVersion(digest: Self.hash(data), kind: "original", ext: "pdf", date: Date(), device: Self.device)
        _ = try add(CampusNotePayload(documentID: id, title: file.url.deletingPathExtension().lastPathComponent, version: version, data: data))
        return id
    }
    func prepareMarkup(_ file: MoodleFile) throws -> CampusMarkupSession {
        let id = try register(file)
        guard let item = record(id) else { throw CampusNotesError.missing }
        let annotated = item.versions.first { $0.kind == "annotated" && $0.ext == "pdf" }
        guard let version = annotated ?? item.versions.first(where: { $0.kind == "original" && $0.ext == "pdf" }),
              let source = url(version, in: item) else { throw CampusNotesError.missing }
        let data = try read(source, maximum: maxBytes)
        try validate(data, version: version)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CampusMarkup-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let working = folder.appendingPathComponent(Self.safeTitle(item.title) + ".pdf")
        do { try data.write(to: working, options: .atomic) }
        catch { try? FileManager.default.removeItem(at: folder); throw error }
        return CampusMarkupSession(documentID: id, url: working, baseline: annotated?.digest)
    }
    func saveMarkup(_ edited: URL, session: CampusMarkupSession) throws -> MoodleFile {
        guard let item = record(session.documentID) else { throw CampusNotesError.missing }
        let bytes = try read(edited, maximum: maxBytes)
        guard let pdf = PDFDocument(data: bytes), pdf.pageCount > 0 else { throw CampusNotesError.invalid }
        let current = item.versions.first { $0.kind == "annotated" && $0.ext == "pdf" }
        if current?.digest != session.baseline {
            // Preserve a conflicting edit for explicit manual assignment,
            // using an untagged name so the return scanner cannot auto-apply it.
            try ensureReturnFolders()
            let folder = pendingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try bytes.write(to: folder.appendingPathComponent("Markup conflict - " + Self.safeTitle(item.title) + ".pdf"), options: .atomic)
            refreshPendingReturns()
            throw CampusNotesError.annotationConflict
        }
        let stamp = max(Date(), (current?.date ?? .distantPast).addingTimeInterval(0.001))
        let version = CampusNoteVersion(digest: Self.hash(bytes), kind: "annotated", ext: "pdf", date: stamp, device: Self.device)
        _ = try add(CampusNotePayload(documentID: item.id, title: item.title, version: version, data: bytes, placement: item.placement))
        guard let updated = record(item.id), let chosen = updated.versions.first(where: { $0.kind == "annotated" && $0.ext == "pdf" }),
              let saved = url(chosen, in: updated) else { throw CampusNotesError.missing }
        return MoodleFile(url: saved, studyID: item.id, isAnnotation: true)
    }
    func importAnnotation(_ file: URL, documentID: String) throws -> Bool {
        guard let item = record(documentID) else { throw CampusNotesError.missing }
        let ext = file.pathExtension.lowercased()
        guard ["pdf", "goodnotes"].contains(ext) else { throw CampusNotesError.unsupported }
        let data = try read(file, maximum: maxBytes)
        // Use the export file's modification time where available, so manually
        // importing an older export doesn't normally supersede a newer one.
        let access = file.startAccessingSecurityScopedResource()
        defer { if access { file.stopAccessingSecurityScopedResource() } }
        let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let stamp = min(modified ?? Date(), Date())
        let v = CampusNoteVersion(digest: Self.hash(data), kind: "annotated", ext: ext, date: stamp, device: Self.device)
        return try add(CampusNotePayload(documentID: item.id, title: item.title, version: v, data: data, placement: item.placement))
    }
    func archive(documentID: String?) throws -> Data {
        var payloads: [CampusNotePayload] = []
        var total = 0
        for item in records where documentID == nil || item.id == documentID {
            for version in item.versions {
                guard let url = url(version, in: item) else { throw CampusNotesError.missing }
                let data = try read(url, maximum: maxBytes, allowEmpty: version.kind == "file")
                total += data.count
                guard total <= maxBytes else { throw CampusNotesError.tooLarge }
                try validate(data, version: version)
                payloads.append(CampusNotePayload(documentID: item.id, title: item.title, version: version, data: data, placement: item.placement))
            }
        }
        guard !payloads.isEmpty else { throw CampusNotesError.missing }
        return try JSONEncoder().encode(CampusNoteArchive(format: 1, files: payloads))
    }
    func importArchive(_ url: URL) throws -> Int {
        let data = try read(url, maximum: 96_000_000)
        let archive = try JSONDecoder().decode(CampusNoteArchive.self, from: data)
        guard archive.format == 1, !archive.files.isEmpty, archive.files.count <= 2000 else { throw CampusNotesError.invalid }
        var total = 0
        for payload in archive.files {
            total += payload.data.count
            guard total <= maxBytes, Self.isDigest(payload.documentID) else { throw CampusNotesError.tooLarge }
            try validate(payload.data, version: payload.version)
        }
        var count = 0
        // Old archives can contain multiple revisions. Process newest first.
        for payload in archive.files.sorted(by: { Self.newer($0.version, $1.version) }) {
            if try add(payload) { count += 1 }
        }
        return count
    }
    // The app owns outbox; the USB helper owns inbox. Both use immutable,
    // individually verified envelopes and atomic rename, never a shared live index.
    private func usbName(_ id: String, _ v: CampusNoteVersion) -> String {
        let stamp = String(format: "%016llx", v.date.timeIntervalSinceReferenceDate.bitPattern)
        return id + "-" + v.kind + "-" + v.ext + "-" + stamp + "-" + v.digest + ".json"
    }
    private func prepareUSB() throws {
        let fm = FileManager.default
        for directory in [usbRoot, outgoing, incoming] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try Data("CampusStreamUSB/1\n".utf8).write(to: marker, options: .atomic)
        usbPrepared = true
    }
    func setUSB(_ enabled: Bool) {
        if enabled {
            do {
                try prepareUSB()
                usbEnabled = true
                lastUSBPublish = .distantPast
                usbFailures.removeAll()
                UserDefaults.standard.set(true, forKey: "CampusNotes.usbEnabled")
                usbTick()
            } catch { usbStatus = error.localizedDescription }
        } else {
            do {
                if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
                usbEnabled = false; usbPrepared = false
                UserDefaults.standard.set(false, forKey: "CampusNotes.usbEnabled")
                usbStatus = "Automatic USB sync is off."
            } catch { usbStatus = "Could not disable USB sharing: " + error.localizedDescription }
        }
    }
    private func publishUSB(_ record: CampusNoteRecord, version: CampusNoteVersion) throws {
        if !usbPrepared { try prepareUSB() }
        guard let source = url(version, in: record) else { throw CampusNotesError.missing }
        let name = usbName(record.id, version)
        let target = outgoing.appendingPathComponent(name)
        let fm = FileManager.default
        if !fm.fileExists(atPath: target.path) {
            let bytes = try read(source, maximum: maxBytes, allowEmpty: version.kind == "file")
            try validate(bytes, version: version)
            let payload = CampusNotePayload(documentID: record.id, title: record.title, version: version, data: bytes, placement: record.placement)
            try JSONEncoder().encode(payload).write(to: target, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        }
        let prefix = record.id + "-" + version.kind + "-" + version.ext + "-"
        for file in try fm.contentsOfDirectory(at: outgoing, includingPropertiesForKeys: nil)
            where file.lastPathComponent.hasPrefix(prefix) && file.pathExtension == "json" && file.lastPathComponent != name {
            try? fm.removeItem(at: file)
        }
        // Directory enumeration can return a relative file URL with a base URL.
        // Compare filenames, never URL object identity, and verify the winner survives.
        guard fm.fileExists(atPath: target.path) else { throw CampusNotesError.missing }
    }
    func syncNow() {
        lastUSBPublish = .distantPast
        usbFailures.removeAll()
        usbTick()
        #if os(iOS)
        if !usbStatus.contains("failed") && !usbStatus.contains("could not") && !usbStatus.hasPrefix("USB staging:") {
            usbStatus += " Local preparation complete; the Mac helper transfers staged files."
        }
        #endif
    }
    func usbTick() {
        guard usbEnabled else { return }
        updateUSBExchangeStatus()
        do {
            if !usbPrepared { try prepareUSB() }
            CampusProgress.shared.usbTick()
            CampusPersonalFolders.shared.usbTick()
            try CampusMaterialNames.shared.usbTick(inbox: incoming, outbox: outgoing)
            CampusLectureTextStore.shared.usbTick(inbox: incoming, outbox: outgoing)
            CampusBookmarkStore.shared.usbTick(inbox: incoming, outbox: outgoing)
            ExternalCourseSync.tick(inbox: incoming, outbox: outgoing)
            let fm = FileManager.default
            for id in deletedIDs { try publishDeletion(id) }
            let deletions = try fm.contentsOfDirectory(at: incoming, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.contains("-deleted-json-") }
            for file in deletions {
                do {
                    let payload = try JSONDecoder().decode(CampusNotePayload.self, from: read(file, maximum: 4096))
                    guard Self.isDigest(payload.documentID), payload.version.kind == "deleted", payload.version.ext == "json",
                          payload.version.date.timeIntervalSinceReferenceDate == 0,
                          payload.data == Data("deleted-personal-v1".utf8), Self.hash(payload.data) == payload.version.digest,
                          usbName(payload.documentID, payload.version) == file.lastPathComponent else { throw CampusNotesError.invalid }
                    if let item = record(payload.documentID) {
                        guard item.placement != nil else { throw CampusNotesError.invalid }
                        try remove(item)
                    } else { deletedIDs.insert(payload.documentID) }
                    try publishDeletion(payload.documentID)
                    try fm.removeItem(at: file)
                } catch { usbStatus = "Personal deletion import failed: " + error.localizedDescription }
            }
            var applied = 0
            let files = try fm.contentsOfDirectory(at: incoming, includingPropertiesForKeys: [.isRegularFileKey])
                .filter { $0.pathExtension == "json" && !$0.lastPathComponent.contains("-progress-json-") && !$0.lastPathComponent.contains("-folder-json-") && !$0.lastPathComponent.contains("-deleted-json-") && !$0.lastPathComponent.contains("-rename-json-") && !$0.lastPathComponent.contains("-lecturenote-json-") && !$0.lastPathComponent.contains("-bookmark-json-") && !$0.lastPathComponent.contains("-excourse-json-") && !$0.lastPathComponent.contains("-exitem-json-") && !$0.lastPathComponent.contains("-exblob-bin-") }
            for file in files.filter({ !usbFailures.contains($0.lastPathComponent) }).prefix(100) {
                do {
                    let bytes = try read(file, maximum: 96_000_000)
                    let payload = try JSONDecoder().decode(CampusNotePayload.self, from: bytes)
                    guard Self.isDigest(payload.documentID), Self.validVersion(payload.version),
                          payload.version.date.timeIntervalSinceReferenceDate.isFinite,
                          usbName(payload.documentID, payload.version) == file.lastPathComponent else { throw CampusNotesError.invalid }
                    if deletedIDs.contains(payload.documentID) || payload.placement.map({ CampusPersonalFolders.shared.isDeletedKey($0.folderKey) }) == true {
                        deletedIDs.insert(payload.documentID)
                        try publishDeletion(payload.documentID)
                        try fm.removeItem(at: file)
                        continue
                    }
                    if try add(payload) { applied += 1 }
                    // Receipt stays staged until the local current copy is safely published.
                    if let item = record(payload.documentID),
                       let current = item.versions.first(where: { Self.slot($0) == Self.slot(payload.version) }) {
                        try publishUSB(item, version: current)
                        try fm.removeItem(at: file)
                    }
                } catch {
                    // A corrupt envelope is not allowed to replace a valid original.
                    // Retry transient I/O errors on the next foreground pass.
                    if error is CampusNotesError || error is DecodingError { usbFailures.insert(file.lastPathComponent) }
                    usbStatus = "A USB file could not be imported: " + error.localizedDescription
                }
            }
            // Also publishes notes created before upgrading or enabling the feature.
            var stagingFailures: [String] = []
            let expected = records.flatMap { item in item.versions.map { usbName(item.id, $0) } }
            let missing = expected.contains { !fm.fileExists(atPath: outgoing.appendingPathComponent($0).path) }
            if Date().timeIntervalSince(lastUSBPublish) > 60 || missing {
                for item in records {
                    for version in item.versions {
                        do { try publishUSB(item, version: version) }
                        catch { stagingFailures.append(item.title + ": " + error.localizedDescription) }
                    }
                }
                lastUSBPublish = Date()
            }
            if !stagingFailures.isEmpty {
                usbStatus = "USB staging failed (\(stagingFailures.count)): " + stagingFailures[0]
            } else if !usbFailures.isEmpty {
                usbStatus = "USB: \(usbFailures.count) received files could not be imported."
            } else if applied > 0 { usbStatus = "Imported \(applied) updated note files over USB." }
            else if files.isEmpty {
                let staged = expected.filter { fm.fileExists(atPath: outgoing.appendingPathComponent($0).path) }.count
                usbStatus = "USB: \(staged) of \(expected.count) study files staged for exchange."
            }
        } catch { usbStatus = "USB staging: " + error.localizedDescription }
    }
    /// Moves one of your own files into another folder of the same course.
    /// A file's folder is part of its identity, so the file is added again
    /// in the new place with all of its versions, and the old copy is
    /// deleted; both changes sync. Returns the file's new address.
    func movePersonal(_ url: URL, course: URL, to folder: MoodleLink) throws -> URL {
        guard url.scheme == "campus-local", ["pdf", "file"].contains(url.host ?? ""),
              let item = record(url.deletingPathExtension().lastPathComponent), let old = item.placement,
              !deletedIDs.contains(item.id),
              let courseID = CampusPDFPlacement.course(course), old.courseID == courseID,
              let folderKey = CampusPDFPlacement.folder(folder.url),
              folder.url.scheme != "campus-local" || CampusPersonalFolders.shared.contains(folder.url, course: course) else { throw CampusNotesError.invalid }
        guard folderKey != old.folderKey else { return url }
        var placement = CampusPDFPlacement(courseID: courseID, folderKey: folderKey,
            folderTitle: String(folder.title.prefix(200)), originalDigest: old.originalDigest)
        placement.importID = UUID().uuidString.lowercased()
        // Originals first, then later versions, so annotated copies stay newest.
        let versions = item.versions.sorted { a, b in
            let firstA = a.kind == "original" || a.kind == "file", firstB = b.kind == "original" || b.kind == "file"
            return firstA != firstB ? firstA : a.date < b.date
        }
        var copied = 0
        for version in versions {
            guard let local = self.url(version, in: item) else { continue }
            let data = try read(local, maximum: maxBytes, allowEmpty: version.kind == "file")
            _ = try add(CampusNotePayload(documentID: placement.documentID, title: item.title, version: version, data: data, placement: placement))
            copied += 1
        }
        guard copied > 0 else { throw CampusNotesError.invalid }
        try remove(item)
        let isFile = item.versions.contains { $0.kind == "file" }
        guard let moved = URL(string: isFile ? "campus-local://file/" + placement.documentID : "campus-local://pdf/" + placement.documentID + ".pdf") else { throw CampusNotesError.invalid }
        Self.announceMove(from: url.absoluteString, to: moved.absoluteString)
        return moved
    }
    /// Saves new contents for one of your own text (or other non-PDF) files.
    /// The contents are part of the file's identity, so the new contents are
    /// added as a file in the same folder and the old copy is deleted; both
    /// changes sync. Returns the file's new ID.
    func replacePersonalFile(id: String, data: Data) throws -> String {
        guard let item = record(id), let old = item.placement, !deletedIDs.contains(id),
              item.versions.contains(where: { $0.kind == "file" }) else { throw CampusNotesError.invalid }
        let digest = Self.hash(data)
        var placement = CampusPDFPlacement(courseID: old.courseID, folderKey: old.folderKey,
            folderTitle: old.folderTitle, originalDigest: digest)
        placement.importID = UUID().uuidString.lowercased()
        let version = CampusNoteVersion(digest: digest, kind: "file", ext: "bin", date: Date(), device: Self.device)
        guard try add(CampusNotePayload(documentID: placement.documentID, title: item.title, version: version, data: data, placement: placement)) else {
            throw CampusNotesError.invalid
        }
        try remove(item)
        Self.announceMove(from: "campus-local://file/" + id, to: "campus-local://file/" + placement.documentID)
        return placement.documentID
    }
    /// A save function for the text editor if `url` is the stored copy of one
    /// of your own non-PDF files. Each save moves the file to a new ID, so the
    /// closure keeps track of the current one.
    func personalTextSaver(for url: URL) -> ((Data) throws -> Void)? {
        let target = url.standardizedFileURL.path
        guard let item = records.first(where: { record in
            record.placement != nil && !deletedIDs.contains(record.id) && record.versions.contains { version in
                version.kind == "file" && self.url(version, in: record)?.standardizedFileURL.path == target
            }
        }) else { return nil }
        let current = CampusIDBox(item.id)
        return { [weak self] data in
            guard let self else { return }
            current.id = try self.replacePersonalFile(id: current.id, data: data)
        }
    }
    /// Tells open views that a personal file now has a new address, so marks
    /// such as "viewed" can follow it.
    static func announceMove(from old: String, to new: String) {
        guard let oldURL = URL(string: old), let newURL = URL(string: new) else { return }
        NotificationCenter.default.post(name: .campusPersonalFileMoved, object: nil, userInfo: ["old": oldURL, "new": newURL])
    }
    func removePersonal(_ url: URL) throws {
        guard url.scheme == "campus-local", ["pdf", "file"].contains(url.host ?? ""),
              let item = record(url.deletingPathExtension().lastPathComponent), item.placement != nil else { throw CampusNotesError.invalid }
        try remove(item)
    }
    /// Deletes one of your own files and returns a way to bring it back for a
    /// short while. Copies of its versions wait in a temporary folder; undoing
    /// adds them again in the same folder (under a new ID, since the deletion
    /// of the old ID may already have synced).
    func removePersonalUndoable(_ url: URL) throws -> (undo: () -> Void, expire: () -> Void) {
        guard url.scheme == "campus-local", ["pdf", "file"].contains(url.host ?? ""),
              let item = record(url.deletingPathExtension().lastPathComponent), let old = item.placement else { throw CampusNotesError.invalid }
        let stash = FileManager.default.temporaryDirectory.appendingPathComponent("CampusUndo", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stash, withIntermediateDirectories: true)
        let versions = item.versions.sorted { a, b in
            let firstA = a.kind == "original" || a.kind == "file", firstB = b.kind == "original" || b.kind == "file"
            return firstA != firstB ? firstA : a.date < b.date
        }
        var saved: [(CampusNoteVersion, URL)] = []
        for (index, version) in versions.enumerated() {
            guard let local = self.url(version, in: item) else { continue }
            let copy = stash.appendingPathComponent(String(index))
            if (try? FileManager.default.copyItem(at: local, to: copy)) != nil { saved.append((version, copy)) }
        }
        try remove(item)
        CampusImportedPDFs.shared.changed()
        let title = item.title
        let expire: () -> Void = { _ = try? FileManager.default.removeItem(at: stash) }
        let undo: () -> Void = { [weak self] in
            defer { expire() }
            guard let self, !saved.isEmpty else { return }
            var placement = CampusPDFPlacement(courseID: old.courseID, folderKey: old.folderKey,
                                               folderTitle: old.folderTitle, originalDigest: old.originalDigest)
            placement.importID = UUID().uuidString.lowercased()
            var restored = 0
            for (version, file) in saved {
                guard let data = try? self.read(file, maximum: self.maxBytes, allowEmpty: version.kind == "file") else { continue }
                if (try? self.add(CampusNotePayload(documentID: placement.documentID, title: title, version: version, data: data, placement: placement))) != nil { restored += 1 }
            }
            guard restored > 0 else { return }
            CampusImportedPDFs.shared.changed()
            let isFile = saved.contains { $0.0.kind == "file" }
            if let back = URL(string: isFile ? "campus-local://file/" + placement.documentID : "campus-local://pdf/" + placement.documentID + ".pdf") {
                Self.announceMove(from: url.absoluteString, to: back.absoluteString)
            }
        }
        return (undo, expire)
    }
    func removePersonalContents(keys: Set<String>) throws {
        for item in records where item.placement.map({ keys.contains($0.folderKey) }) == true {
            try remove(item)
        }
    }
    private func publishDeletion(_ id: String) throws {
        guard Self.isDigest(id) else { throw CampusNotesError.invalid }
        let data = Data("deleted-personal-v1".utf8)
        let version = CampusNoteVersion(digest: Self.hash(data), kind: "deleted", ext: "json", date: Date(timeIntervalSinceReferenceDate: 0), device: "CampusStream")
        let target = outgoing.appendingPathComponent(usbName(id, version))
        if !FileManager.default.fileExists(atPath: target.path) {
            try JSONEncoder().encode(CampusNotePayload(documentID: id, title: "Deleted personal PDF", version: version, data: data)).write(to: target, options: .atomic)
        }
    }
    func remove(_ item: CampusNoteRecord) throws {
        if item.placement != nil { deletedIDs.insert(item.id) }
        try saveIndex(records.filter { $0.id != item.id })
        try? FileManager.default.removeItem(at: root.appendingPathComponent(item.id, isDirectory: true))
        try? FileManager.default.removeItem(at: handoffDirectory.appendingPathComponent(item.id, isDirectory: true))
        // Deletions are local only; a still-present copy on the peer can return.
        if let files = try? FileManager.default.contentsOfDirectory(at: outgoing, includingPropertiesForKeys: nil) {
            for file in files where file.lastPathComponent.hasPrefix(item.id + "-") && file.pathExtension == "json" && !file.lastPathComponent.contains("-deleted-json-") {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}
// Explicit library selections are passed directly to the reader. Only
// ordinary Moodle material opens call preferred(), never View original.
// Observable bridge: the notes store remains private, and both course views
// update when an incoming USB envelope changes the local library.
@MainActor final class CampusImportedPDFs: ObservableObject {
    static let shared = CampusImportedPDFs()
    @Published private(set) var revision = 0
    fileprivate func changed() { revision &+= 1 }
    func add(_ files: [URL], course: URL, folder: MoodleLink) throws {
        try CampusNoteLibrary.shared.importIntoFolder(files, course: course, folder: folder)
    }
    /// The course's top level for your own files: Moodle's section 0, which
    /// older builds and the USB helper already accept as a folder.
    func topLevel(course: URL) -> MoodleLink? {
        guard CampusPDFPlacement.course(course) != nil,
              var parts = URLComponents(url: course, resolvingAgainstBaseURL: false) else { return nil }
        parts.queryItems = (parts.queryItems ?? []).filter { $0.name == "id" } + [URLQueryItem(name: "section", value: "0")]
        guard let url = parts.url, CampusPDFPlacement.folder(url) != nil else { return nil }
        return MoodleLink(title: "Your files", url: url, section: "Your files")
    }
    /// Files and folders dropped or picked for a place in a course: folders
    /// are copied with their contents, files are added; `folder` nil means
    /// the course's top level.
    func importDropped(_ urls: [URL], course: URL, folder: MoodleLink?) throws {
        var directories: [URL] = [], files: [URL] = []
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { directories.append(url) } else { files.append(url) }
        }
        if !directories.isEmpty { try importDirectories(directories, course: course, parent: folder?.url) }
        guard !files.isEmpty else { return }
        guard let target = folder ?? topLevel(course: course) else { throw CampusNotesError.invalid }
        for file in files {
            let access = file.startAccessingSecurityScopedResource()
            defer { if access { file.stopAccessingSecurityScopedResource() } }
            try add([file], course: course, folder: target)
        }
    }
    /// Adds a sample (blank PDF, checkered PDF or "thoughts" text file) at
    /// the course's top level.
    func insertSample(_ kind: CampusSampleKind, course: URL) throws {
        guard let target = topLevel(course: course) else { throw CampusNotesError.invalid }
        let file = try kind.make()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try add([file], course: course, folder: target)
    }
    func importDirectories(_ directories: [URL], course: URL, parent: URL?) throws {
        try CampusNoteLibrary.shared.importDirectories(directories, course: course, parent: parent)
    }
    func links(course: URL, folder: URL? = nil) -> [MoodleLink] {
        CampusNoteLibrary.shared.importedLinks(course: course, folder: folder)
    }
    func file(_ url: URL) -> MoodleFile? { CampusNoteLibrary.shared.importedFile(url) }
    func allLinks() -> [MoodleLink] { CampusNoteLibrary.shared.allImportedLinks() }
    func delete(_ url: URL) throws {
        if url.host == "folder" { try CampusPersonalFolders.shared.delete(url) }
        else { try CampusNoteLibrary.shared.removePersonal(url) }
    }
    /// Deletes and offers Undo for a few seconds (files only; folders are deleted at once).
    func deleteOfferingUndo(_ url: URL, title: String) throws {
        if url.host == "folder" { try delete(url); return }
        let result = try CampusNoteLibrary.shared.removePersonalUndoable(url)
        CampusUndo.shared.offer("Deleted \u{201C}" + title + "\u{201D}", expire: result.expire, undo: result.undo)
    }
    /// Moves one of your own files or folders into another folder of the
    /// same course. Returns the item's address after the move.
    /// `folder` nil moves a personal folder to the course's top level.
    func move(_ item: MoodleLink, to folder: MoodleLink?, course: URL) throws -> URL {
        defer { changed() }
        if item.url.scheme == "campus-local", item.url.host == "folder" {
            try CampusPersonalFolders.shared.move(item.url, to: folder?.url, course: course)
            return item.url
        }
        guard let folder else { throw CampusNotesError.invalid }
        return try CampusNoteLibrary.shared.movePersonal(item.url, course: course, to: folder)
    }
    /// A save function for the text editor if `url` is one of your own files.
    func textSaver(for url: URL) -> ((Data) throws -> Void)? {
        guard let save = CampusNoteLibrary.shared.personalTextSaver(for: url) else { return nil }
        return { [weak self] data in
            try save(data)
            self?.changed()
        }
    }
    /// Whether files can be placed in this folder (Moodle section or folder, or a personal folder).
    func canHold(_ folder: MoodleLink, course: URL) -> Bool {
        guard folder.isFolder, CampusPDFPlacement.folder(folder.url) != nil else { return false }
        return folder.url.scheme != "campus-local" || CampusPersonalFolders.shared.contains(folder.url, course: course)
    }
    func createFolder(_ name: String, course: URL, parent: URL?) throws -> MoodleLink {
        try CampusPersonalFolders.shared.create(name, course: course, parent: parent)
    }
    func folders(course: URL, parent: URL? = nil, all: Bool = false) -> [MoodleLink] {
        CampusPersonalFolders.shared.links(course: course, parent: parent, all: all)
    }
    func ancestors(of url: URL, course: URL) -> [URL] { CampusPersonalFolders.shared.ancestors(of: url, course: course) }
    /// The folder an item is in now ("" for a personal folder at the top
    /// level), as a move target ID. Used to undo a move.
    func containerID(of item: URL, course: URL, among targets: [String]) -> String? {
        if item.scheme == "campus-local", item.host == "folder" {
            return ancestors(of: item, course: course).first?.absoluteString ?? ""
        }
        guard let record = CampusNoteLibrary.shared.record(item.deletingPathExtension().lastPathComponent),
              let key = record.placement?.folderKey else { return nil }
        return targets.first { URL(string: $0).flatMap(CampusPDFPlacement.folder) == key }
    }
}
@MainActor enum CampusStudyPDF {
    static func savedAnnotation(for source: URL) -> MoodleFile? {
        CampusNoteLibrary.shared.savedPDF(source: source)
    }
    static func preferred(_ file: MoodleFile) -> MoodleFile {
        CampusNoteLibrary.shared.preferredPDF(file)
    }
    static func alternate(_ file: MoodleFile) -> MoodleFile? {
        CampusNoteLibrary.shared.alternatePDF(file)
    }
    /// Turns a path that a reader showed back into a file to open, keeping
    /// the link to its study record when the path is a saved annotation.
    static func file(at url: URL) -> MoodleFile {
        CampusNoteLibrary.shared.fileForStoredPath(url) ?? preferred(MoodleFile(url: url))
    }
}
struct CampusMarkupSession: Identifiable {
    let documentID: String
    let url: URL
    let baseline: String?
    var id: URL { url }
    @MainActor static func begin(_ file: MoodleFile) throws -> Self { try CampusNoteLibrary.shared.prepareMarkup(file) }
    @MainActor func save(_ edited: URL) throws -> MoodleFile { try CampusNoteLibrary.shared.saveMarkup(edited, session: self) }
    func cleanUp() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}
private struct CampusNoteTransfer: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CampusNotesError.invalid }
        data = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

// Attach this modifier to the campus root, not just the notes panel.
// iPadOS suspends the app in the background; incoming files are imported
// automatically when it becomes active again.
@MainActor struct CampusUSBObserver: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @StateObject private var library = CampusNoteLibrary.shared
    func body(content: Content) -> some View {
        content.modifier(CampusWiFiObserver()).task(id: phase) {
            // A minimized main window must still exchange notes while the app runs.
            while !Task.isCancelled {
                library.returnTick()
                library.usbTick()
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { break }
            }
        }
        .onOpenURL { url in
            guard url.isFileURL else { return }
            library.acceptReturn(url)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !library.returnNotice.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "square.and.arrow.down")
                    Text(library.returnNotice).font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                    Button { library.dismissReturnNotice() } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Dismiss import message")
                }.padding(10).background(.regularMaterial)
            }
        }
    }
}

@MainActor struct CampusNotesPanel: View {
    let file: MoodleFile?
    var onViewPDF: ((MoodleFile) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @StateObject private var library = CampusNoteLibrary.shared
    @State private var selection: String?
    @State private var importing = false
    @State private var importTransfer = false
    @State private var importingID: String?
    @State private var exporting = false
    @State private var exportDocument: CampusNoteTransfer?
    @State private var message = ""
    @State private var removing: CampusNoteRecord?
    @State private var assigningReturn: URL?
    @State private var deletingReturn: URL?
    private var item: CampusNoteRecord? { library.record(selection) }

    var body: some View {
        NavigationStack {
            List {
                        Section {
                            Text("Open a tagged copy in GoodNotes 5 and keep its CS- identifier at the start of the notebook name. Export all pages as PDF or .goodnotes. CampusStream matches the identifier, keeps only the newest export, and prepares it for USB sync.")
                                .font(.callout).foregroundStyle(.secondary)
                            if !message.isEmpty { Text(message).font(.callout) }
                            if !library.returnNotice.isEmpty { Text(library.returnNotice).font(.callout) }
                        }
                        Section("Quick return from GoodNotes") {
                            #if os(iOS)
                            Text("In GoodNotes, export all pages, select PDF, then choose CampusStream in the share menu if offered. Otherwise use Save to Files → On My iPad → CampusStream → GoodNotes Return. The folder is created automatically. For editable .goodnotes exports, use the same folder if direct sharing is unavailable.")
                            #else
                            Text("Export the tagged notebook to the GoodNotes Return folder, or import it manually below. Use the same tagged filename.")
                            #endif
                            Text("Files saved to this dedicated folder are consumed after safe staging. Matching and import run while CampusStream is active; unmatched exports stay in the assignment queue. The original Moodle PDF is never replaced by annotations.").font(.caption).foregroundStyle(.secondary)
                            Button("Check return folder now") { library.returnTick() }
                            ForEach(library.pendingReturns, id: \.self) { pending in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(pending.lastPathComponent).font(.callout).lineLimit(2)
                                    HStack {
                                        Button("Assign to lecture…") { assigningReturn = pending }
                                            .disabled(library.records.isEmpty)
                                        Button("Discard", role: .destructive) { deletingReturn = pending }
                                    }.buttonStyle(.borderless)
                                }
                            }
                        }
                        Section("Study documents") {
                            ForEach(library.records) { record in
                                Button {
                                    selection = record.id
                                } label: {
                                    HStack {
                                        Label(record.title, systemImage: "doc.richtext")
                                        Spacer()
                                        Text(record.versions.contains(where: { $0.kind == "annotated" }) ? "Annotated" : "Original").font(.caption).foregroundStyle(.secondary)
                                        if selection == record.id { Image(systemName: "checkmark") }
                                    }
                                }.buttonStyle(.plain)
                            }
                            if library.records.isEmpty { Text("Open a Moodle PDF and tap GoodNotes to add it.").foregroundStyle(.secondary) }
                        }
                        if let item {
                            Section(item.title) {
                                if let original = item.versions.first(where: { $0.kind == "original" }),
                                   let url = library.handoff(original, in: item) {
                                    goodNotesButton(url, title: "Import original into GoodNotes")
                                }
                                Button {
                                    importingID = item.id; importTransfer = false; importing = true
                                } label: { Label("Import annotated file", systemImage: "square.and.arrow.down") }
                                Text("Export the complete notebook from GoodNotes, then select that file. Choose the correct study document above.").font(.caption).foregroundStyle(.secondary)
                                ForEach(item.versions) { version in
                                    if let url = library.url(version, in: item) {
                                        VStack(alignment: .leading, spacing: 8) {
                                            HStack {
                                                Text(version.label).font(.headline)
                                                Spacer()
                                                Text(version.device).font(.caption).foregroundStyle(.secondary)
                                            }
                                            Text(version.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                                            HStack {
                                                if version.ext == "pdf", let onViewPDF {
                                                    Button("View PDF") {
                                                        onViewPDF(MoodleFile(url: url, studyID: item.id, isAnnotation: version.kind == "annotated"))
                                                    }.buttonStyle(.borderless)
                                                }
                                                if version.kind != "file", let tagged = library.handoff(version, in: item) {
                                                    goodNotesButton(tagged, title: "Import copy into GoodNotes")
                                                }
                                                Spacer()
                                                ShareLink(item: url)
                                            }
                                        }.padding(.vertical, 4)
                                    }
                                }
                                Button("Export selected document") { export(item.id) }
                                Button("Remove local document and versions", role: .destructive) { removing = item }
                            }
                        }
                        Section("Automatic synchronization") {
                            Toggle("Automatically sync study notes and reading progress (USB and Wi-Fi)", isOn: Binding(
                                get: { library.usbEnabled }, set: { library.setUSB($0) }))
                            Text(library.usbStatus).font(.caption).foregroundStyle(.secondary)
                            if library.usbEnabled && !library.usbExchangeStatus.isEmpty {
                                Text(library.usbExchangeStatus).font(.caption).foregroundStyle(.secondary)
                            }
                            Button("Sync now") { library.syncNow() }.disabled(!library.usbEnabled)
                            #if os(macOS)
                            CampusUSBSetupView()
                            #else
                            Text("Authorize each iPhone or iPad once using USB setup on your trusted Mac. Keep the helper running. Sync now prepares local files; the Mac helper transfers them. Received files appear when CampusStream is active.").font(.caption).foregroundStyle(.secondary)
                            #endif
                            Text("USB sync only uses explicitly authorized trusted devices and CampusStream's shared sync folder. Wi-Fi sync is set up separately below. Latest export wins; personal file and folder deletions are propagated to updated devices.").font(.caption).foregroundStyle(.secondary)
                        }
                        CampusWiFiSyncSection()
                        Section("Manual USB / file transfer") {
                            Button { export(nil) } label: { Label("Export all study documents", systemImage: "arrow.up.document") }
                                .disabled(library.records.isEmpty)
                            Button {
                                importingID = nil; importTransfer = true; importing = true
                            } label: { Label("Import transfer archive", systemImage: "arrow.down.document") }
                            #if os(iOS)
                            Text("Connect the iPad by USB, trust the Mac, then in Finder select iPad → Files → CampusStream. Drag the CampusStream-Notes JSON file to your Mac. To transfer back, drag the Mac archive into CampusStream, then import it here from On My iPad → CampusStream.").font(.caption).foregroundStyle(.secondary)
                            #else
                            Text("Use Finder → connected iPad → Files → CampusStream to copy the archive in either direction. Import the received archive here. No internet is required.").font(.caption).foregroundStyle(.secondary)
                            #endif
                            Text("Only the newest original, annotated PDF and editable GoodNotes file are kept per document. Older transfers are ignored. Edits on both devices are not merged; the newer export wins for that file type. Keep device clocks correct and transfer before editing on another device. Archives contain private PDFs and notes; store them securely. The local library persists independently of Moodle sign-out.").font(.caption).foregroundStyle(.secondary)
                        }
            }
            .navigationTitle("GoodNotes & study notes")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .task {
            library.returnTick()
            if let file {
                do { selection = try library.register(file) }
                catch { message = error.localizedDescription }
            } else if selection == nil { selection = library.records.first?.id }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.pdf, .json, UTType(filenameExtension: "goodnotes") ?? .data, .data], allowsMultipleSelection: false) { result in
            do {
                guard let url = try result.get().first else { return }
                if importTransfer {
                    let count = try library.importArchive(url)
                    selection = selection ?? library.records.first?.id
                    message = "Applied \(count) new or newer files. Older and identical copies ignored."
                } else if let id = importingID {
                    let added = try library.importAnnotation(url, documentID: id)
                    message = added ? "Latest annotated file saved. Previous copy replaced." : "This file is identical to or older than the saved copy."
                }
            } catch { message = error.localizedDescription }
        }
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: .json, defaultFilename: "CampusStream-Notes") { result in
            switch result {
            case .success: message = "Transfer saved. Copy it through Finder or Files."
            case .failure(let error): message = error.localizedDescription
            }
        }
        .confirmationDialog("Choose the original lecture", isPresented: Binding(get: { assigningReturn != nil }, set: { if !$0 { assigningReturn = nil } })) {
            ForEach(library.records) { record in
                Button(record.title) {
                    if let file = assigningReturn {
                        do { try library.assignReturn(file, to: record.id); selection = record.id }
                        catch { message = error.localizedDescription }
                    }
                    assigningReturn = nil
                }
            }
            Button("Cancel", role: .cancel) { assigningReturn = nil }
        }
        .confirmationDialog("Discard this unassigned export?", isPresented: Binding(get: { deletingReturn != nil }, set: { if !$0 { deletingReturn = nil } })) {
            Button("Discard", role: .destructive) {
                if let file = deletingReturn {
                    do { try library.discardReturn(file) }
                    catch { message = error.localizedDescription }
                }
                deletingReturn = nil
            }
        }
        .confirmationDialog("Remove this local study document and all its versions?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) {
                if let removing {
                    do { try library.remove(removing); selection = library.records.first?.id }
                    catch { message = error.localizedDescription }
                }
                removing = nil
            }
        }
    }
    @ViewBuilder private func goodNotesButton(_ url: URL, title: String) -> some View {
        #if os(iOS)
        ShareLink(item: url) { Label(title, systemImage: "square.and.pencil") }
            .buttonStyle(.borderless)
            .accessibilityHint("Select GoodNotes in the system share sheet")
        #else
        Button { openGoodNotes(url) } label: { Label(title, systemImage: "square.and.pencil") }
            .buttonStyle(.borderless)
        #endif
    }
    #if os(macOS)
    private func openGoodNotes(_ url: URL) {
        let apps = NSWorkspace.shared.urlsForApplications(toOpen: url)
        guard let app = apps.first(where: { $0.deletingPathExtension().lastPathComponent.localizedCaseInsensitiveContains("goodnotes") }) else {
            message = "GoodNotes is not registered for this file. Use Share or import the saved PDF from within GoodNotes 5."
            return
        }
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if error != nil { DispatchQueue.main.async { message = "GoodNotes could not import this file. Use its Import command instead." } }
        }
    }
    #endif
    private func export(_ id: String?) {
        do {
            let data = try library.archive(documentID: id)
            #if os(iOS)
            let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let name = "CampusStream-Notes-" + String(UUID().uuidString.prefix(8)) + ".json"
            try data.write(to: directory.appendingPathComponent(name), options: .atomic)
            message = "Saved \(name) in CampusStream's Files / Finder folder."
            #else
            exportDocument = CampusNoteTransfer(data: data); exporting = true
            #endif
        } catch { message = error.localizedDescription }
    }
}

#if os(iOS)
private struct CampusNotesPDFView: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> PDFView { makePDF() }
    func updateUIView(_ view: PDFView, context: Context) {}
    private func makePDF() -> PDFView {
        let view = PDFView()
        view.document = PDFDocument(url: url); view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical; view.autoScales = true
        return view
    }
}
#else
private struct CampusNotesPDFView: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.document = PDFDocument(url: url); view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical; view.autoScales = true
        return view
    }
    func updateNSView(_ view: PDFView, context: Context) {}
}
#endif


#if os(macOS)
@MainActor private struct CampusUSBSetupView: View {
    @State private var status = "Helper not configured"
    private var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CampusStream/USBHelper", isDirectory: true)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("One-time setup: enable USB sync in both apps, connect and unlock only the intended iPhone or iPad, and trust this Mac. The installer uses a local Python 3 virtual environment, installs pymobiledevice3, and registers a per-user login agent. Python 3.11+ and internet are needed once.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Set up automatic USB sync…") {
                    if let script = Bundle.main.url(forResource: "setup-usb-sync", withExtension: "command", subdirectory: "USBHelper") {
                        NSWorkspace.shared.open(script)
                    } else { status = "Setup script not in this Xcode build. Run macOS/USBHelper/setup-usb-sync.command from the source archive." }
                }
                Button("Stop background helper") {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                    proc.arguments = ["bootout", "gui/\(getuid())/de.lecturestream.usbsync"]
                    try? proc.run()
                    status = "Stop requested. Disable USB synchronization on both devices to prevent further exchange."
                }
                Spacer()
            }
            Text(status).font(.caption).foregroundStyle(.secondary)
        }.task {
            while !Task.isCancelled {
                if let data = try? Data(contentsOf: directory.appendingPathComponent("status.txt")),
                   let text = String(data: data, encoding: .utf8) { status = text.trimmingCharacters(in: .whitespacesAndNewlines) }
                do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { break }
            }
        }
    }
}
#endif


// Small independent, last-write-wins progress records use the same verified
// USB transport as notes, but never enter the PDF/GoodNotes library.
private struct CampusProgressMark: Codable, Equatable {
    let scope: String
    let viewed: Bool
    let date: Date
    var bytes: Data { Data((scope + (viewed ? ":1" : ":0")).utf8) }
    var digest: String { CampusProgress.hash(bytes) }
    var valid: Bool { ["moodle", "external"].contains(scope) && date.timeIntervalSinceReferenceDate.isFinite }
}
private struct CampusProgressEnvelope: Codable {
    struct Version: Codable {
        let digest: String
        let kind: String
        let ext: String
        let date: Date
        let device: String
    }
    let documentID: String
    let title: String
    let version: Version
    let data: Data
}

@MainActor final class CampusProgress: ObservableObject {
    static let shared = CampusProgress()
    @Published private var records: [String: CampusProgressMark] = [:]
    @Published private(set) var warning: String?
    private var lastPublish = Date.distantPast
    private var badFiles = Set<String>()
    private let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CampusStream/ReadingProgress", isDirectory: true)
    private var file: URL { root.appendingPathComponent("index.json") }
    private var usbRoot: URL {
        #if os(iOS)
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("CampusStreamUSB", isDirectory: true)
        #else
        return root.deletingLastPathComponent().appendingPathComponent("CampusStreamUSB", isDirectory: true)
        #endif
    }
    private var outgoing: URL { usbRoot.appendingPathComponent("outbox", isDirectory: true) }
    private var incoming: URL { usbRoot.appendingPathComponent("inbox", isDirectory: true) }
    private init() {
        if let bytes = try? Data(contentsOf: file) {
            do {
                let saved = try JSONDecoder().decode([String: CampusProgressMark].self, from: bytes)
                records = saved.filter { Self.isID($0.key) && $0.value.valid }
            } catch { warning = "Reading progress could not be loaded." }
        }
    }
    nonisolated static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private static func isID(_ id: String) -> Bool {
        id.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    nonisolated static func key(_ scope: String, _ raw: String) -> String {
        hash(Data(("campus-progress-v1|" + scope + "|" + raw).utf8))
    }
    func value(_ id: String) -> Bool? { records[id]?.viewed }
    private func commit(_ next: [String: CampusProgressMark]) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        records = next
    }
    // Existing local marks have no timestamps. Seed only absent keys at an
    // old fixed timestamp, so a real action on either device always wins.
    func seed(_ values: [String: Bool], scope: String) {
        var next = records
        for (id, value) in values where Self.isID(id) && next[id] == nil {
            next[id] = CampusProgressMark(scope: scope, viewed: value, date: Date(timeIntervalSinceReferenceDate: 0))
        }
        guard next != records else { return }
        do { try commit(next); lastPublish = .distantPast }
        catch { warning = "Could not migrate reading progress." }
    }
    @discardableResult func set(_ id: String, scope: String, viewed: Bool) -> Bool {
        guard Self.isID(id), ["moodle", "external"].contains(scope) else { return false }
        let date = max(Date(), (records[id]?.date ?? .distantPast).addingTimeInterval(0.001))
        let mark = CampusProgressMark(scope: scope, viewed: viewed, date: date)
        var next = records; next[id] = mark
        do {
            try commit(next)
            if UserDefaults.standard.bool(forKey: "CampusNotes.usbEnabled") {
                do { try publish(id, mark) }
                catch { warning = "Reading progress is saved; USB staging will retry."; lastPublish = .distantPast }
            }
            return true
        } catch { warning = "Could not save reading progress."; return false }
    }
    private func name(_ id: String, _ mark: CampusProgressMark) -> String {
        let stamp = String(format: "%016llx", mark.date.timeIntervalSinceReferenceDate.bitPattern)
        return id + "-progress-json-" + stamp + "-" + mark.digest + ".json"
    }
    private func publish(_ id: String, _ mark: CampusProgressMark) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: outgoing, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = outgoing.appendingPathComponent(name(id, mark))
        if !fm.fileExists(atPath: target.path) {
            let envelope = CampusProgressEnvelope(documentID: id, title: "Reading progress",
                version: .init(digest: mark.digest, kind: "progress", ext: "json", date: mark.date, device: "CampusStream"),
                data: mark.bytes)
            try JSONEncoder().encode(envelope).write(to: target, options: .atomic)
        }
    }
    private func newer(_ a: CampusProgressMark, _ b: CampusProgressMark) -> Bool {
        a.date == b.date ? a.digest > b.digest : a.date > b.date
    }
    func usbTick() {
        guard UserDefaults.standard.bool(forKey: "CampusNotes.usbEnabled") else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: incoming, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: outgoing, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var next = records
            var received: [(URL, String)] = []
            let files = try fm.contentsOfDirectory(at: incoming, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                .filter { $0.lastPathComponent.contains("-progress-json-") && !badFiles.contains($0.lastPathComponent) }
            for url in files.prefix(1000) {
                do {
                    let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                    guard info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? Int.max) <= 4096 else {
                        badFiles.insert(url.lastPathComponent); continue
                    }
                    let envelope = try JSONDecoder().decode(CampusProgressEnvelope.self, from: Data(contentsOf: url))
                    guard let text = String(data: envelope.data, encoding: .utf8),
                          ["moodle:0", "moodle:1", "external:0", "external:1"].contains(text),
                          Self.isID(envelope.documentID), envelope.version.kind == "progress", envelope.version.ext == "json" else {
                        badFiles.insert(url.lastPathComponent); continue
                    }
                    let mark = CampusProgressMark(scope: text.hasPrefix("moodle:") ? "moodle" : "external",
                        viewed: text.hasSuffix(":1"), date: envelope.version.date)
                    guard mark.valid, envelope.version.digest == mark.digest, name(envelope.documentID, mark) == url.lastPathComponent else {
                        badFiles.insert(url.lastPathComponent); continue
                    }
                    if next[envelope.documentID].map({ newer(mark, $0) }) ?? true {
                        next[envelope.documentID] = mark
                    }
                    received.append((url, envelope.documentID))
                } catch is DecodingError { badFiles.insert(url.lastPathComponent) }
                catch { warning = "Reading progress import will retry." }
            }
            if next != records { try commit(next) }
            // Publish the winning state before acknowledging an incoming file.
            for (url, id) in received {
                if let mark = records[id] { try publish(id, mark); try fm.removeItem(at: url) }
            }
            if Date().timeIntervalSince(lastPublish) > 60 || !received.isEmpty {
                for (id, mark) in records { try publish(id, mark) }
                // Remove obsolete outbox envelopes only after winners exist.
                for url in try fm.contentsOfDirectory(at: outgoing, includingPropertiesForKeys: nil) where url.lastPathComponent.contains("-progress-json-") {
                    let id = String(url.lastPathComponent.prefix(64))
                    if let mark = records[id], url.lastPathComponent != name(id, mark) { try? fm.removeItem(at: url) }
                }
                lastPublish = Date()
            }
            if !badFiles.isEmpty { warning = "An invalid USB progress record was ignored." }
            else { warning = nil }
        } catch { warning = "Reading progress USB exchange will retry." }
    }
}

private struct CampusPersonalFolder: Codable, Equatable {
    let id: String
    let courseID: String
    let parent: String?
    let title: String
    let date: Date
    var deleted: Bool? = nil
    var key: String { "campus-local://folder/" + id }
    var documentID: String { CampusProgress.hash(Data(("campus-folder-v1|" + id).utf8)) }
    var valid: Bool {
        guard UUID(uuidString: id)?.uuidString.lowercased() == id,
              let course = URL(string: "https://moodle.tum.de" + courseID),
              CampusPDFPlacement.course(course) == courseID,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.count <= 120, !title.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              date.timeIntervalSinceReferenceDate.isFinite else { return false }
        if let parent {
            guard parent != key, CampusPDFPlacement.validFolderKey(parent) else { return false }
        }
        return true
    }
    var link: MoodleLink {
        MoodleLink(title: title, url: URL(string: key)!, section: "Personal folders")
    }
}
@MainActor private final class CampusPersonalFolders {
    static let shared = CampusPersonalFolders()
    private var records: [String: CampusPersonalFolder] = [:]
    private var lastPublish = Date.distantPast
    private var badFiles = Set<String>()
    private let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CampusStream/PersonalFolders", isDirectory: true)
    private var index: URL { root.appendingPathComponent("index.json") }
    private var spool: URL {
        #if os(iOS)
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("CampusStreamUSB", isDirectory: true)
        #else
        return root.deletingLastPathComponent().appendingPathComponent("CampusStreamUSB", isDirectory: true)
        #endif
    }
    private init() {
        if let bytes = try? Data(contentsOf: index),
           let saved = try? JSONDecoder().decode([String: CampusPersonalFolder].self, from: bytes) {
            records = saved.filter { $0.key == $0.value.id && $0.value.valid }
        }
    }
    private func commit(_ next: [String: CampusPersonalFolder]) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(next).write(to: index, options: .atomic)
        records = next
        CampusImportedPDFs.shared.changed()
    }
    func isDeletedKey(_ key: String) -> Bool {
        var current: String? = key
        var seen = Set<String>()
        while let k = current, seen.insert(k).inserted, let folder = records.values.first(where: { $0.key == k }) {
            if folder.deleted == true { return true }
            current = folder.parent
        }
        return false
    }
    func delete(_ url: URL) throws {
        guard let key = CampusPDFPlacement.folder(url), let target = records.values.first(where: { $0.key == key }) else { throw CampusNotesError.invalid }
        var keys: Set<String> = [target.key]
        var changed = true
        while changed {
            let count = keys.count
            for folder in records.values where folder.parent.map({ keys.contains($0) }) == true { keys.insert(folder.key) }
            changed = count != keys.count
        }
        var next = records
        for folder in records.values where keys.contains(folder.key) {
            next[folder.id] = CampusPersonalFolder(id: folder.id, courseID: folder.courseID, parent: folder.parent, title: folder.title, date: max(Date(), folder.date.addingTimeInterval(0.001)), deleted: true)
        }
        try commit(next)
        try CampusNoteLibrary.shared.removePersonalContents(keys: keys)
        lastPublish = .distantPast
    }
    func contains(_ url: URL, course: URL) -> Bool {
        guard let id = CampusPDFPlacement.course(course), let key = CampusPDFPlacement.folder(url) else { return false }
        return records.values.contains { $0.courseID == id && $0.key == key } && !isDeletedKey(key)
    }
    /// Moves a personal folder, with everything in it, into another folder
    /// of the same course: a Moodle section or folder, or a personal folder.
    func move(_ url: URL, to parent: URL?, course: URL) throws {
        let parentKey = parent.flatMap(CampusPDFPlacement.folder)
        guard let courseID = CampusPDFPlacement.course(course), let key = CampusPDFPlacement.folder(url),
              let folder = records.values.first(where: { $0.key == key && $0.courseID == courseID && $0.deleted != true }),
              parent == nil || parentKey != nil else { throw CampusNotesError.invalid }
        if let parent, parent.scheme == "campus-local", !contains(parent, course: course) { throw CampusNotesError.invalid }
        // A folder cannot go inside itself or one of its own subfolders.
        var current: String? = parentKey
        var seen = Set<String>()
        while let k = current, seen.insert(k).inserted {
            if k == key { throw CampusNotesError.invalid }
            current = records.values.first(where: { $0.key == k })?.parent
        }
        guard folder.parent != parentKey else { return }
        let value = CampusPersonalFolder(id: folder.id, courseID: folder.courseID, parent: parentKey, title: folder.title, date: Date(), deleted: folder.deleted)
        guard value.valid else { throw CampusNotesError.invalid }
        var next = records; next[value.id] = value
        try commit(next)
        lastPublish = .distantPast
        if UserDefaults.standard.bool(forKey: "CampusNotes.usbEnabled") { try? publish(value) }
    }
    func create(_ title: String, course: URL, parent: URL?, reuseExisting: Bool = true) throws -> MoodleLink {
        guard let courseID = CampusPDFPlacement.course(course) else { throw CampusNotesError.invalid }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let parentKey = parent.flatMap(CampusPDFPlacement.folder)
        guard parent == nil || parentKey != nil else { throw CampusNotesError.invalid }
        if let parent, parent.scheme == "campus-local", !contains(parent, course: course) { throw CampusNotesError.invalid }
        if reuseExisting, let existing = records.values.first(where: { $0.courseID == courseID && !isDeletedKey($0.key) && $0.parent == parentKey && $0.title.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
            return existing.link
        }
        let value = CampusPersonalFolder(id: UUID().uuidString.lowercased(), courseID: courseID, parent: parentKey, title: name, date: Date())
        guard value.valid else { throw CampusNotesError.invalid }
        var next = records; next[value.id] = value
        try commit(next)
        lastPublish = .distantPast
        if UserDefaults.standard.bool(forKey: "CampusNotes.usbEnabled") { try? publish(value) }
        return value.link
    }
    func links(course: URL, parent: URL?, all: Bool) -> [MoodleLink] {
        guard let courseID = CampusPDFPlacement.course(course) else { return [] }
        let key = parent.flatMap(CampusPDFPlacement.folder)
        guard parent == nil || key != nil else { return [] }
        return records.values.filter { $0.courseID == courseID && !isDeletedKey($0.key) && (all || $0.parent == key) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }.map(\.link)
    }
    func ancestors(of url: URL, course: URL) -> [URL] {
        guard let courseID = CampusPDFPlacement.course(course) else { return [] }
        var result: [URL] = []
        var key = CampusPDFPlacement.folder(url)
        var seen = Set<String>()
        while let current = key, seen.insert(current).inserted, result.count < 16,
              let folder = records.values.first(where: { $0.courseID == courseID && $0.key == current }),
              let parent = folder.parent {
            if let parentURL = URL(string: parent.hasPrefix("campus-local:") ? parent : "https://www.moodle.tum.de" + parent) { result.append(parentURL) }
            key = parent
        }
        return result
    }
    private func bytes(_ value: CampusPersonalFolder) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
    private func name(_ value: CampusPersonalFolder, data: Data) -> String {
        let stamp = String(format: "%016llx", value.date.timeIntervalSinceReferenceDate.bitPattern)
        return value.documentID + "-folder-json-" + stamp + "-" + CampusProgress.hash(data) + ".json"
    }
    private func publish(_ value: CampusPersonalFolder) throws {
        let data = try bytes(value)
        let folder = spool.appendingPathComponent("outbox", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = folder.appendingPathComponent(name(value, data: data))
        if !FileManager.default.fileExists(atPath: target.path) {
            let envelope = CampusProgressEnvelope(documentID: value.documentID, title: "Personal folder",
                version: .init(digest: CampusProgress.hash(data), kind: "folder", ext: "json", date: value.date, device: "CampusStream"), data: data)
            try JSONEncoder().encode(envelope).write(to: target, options: .atomic)
        }
    }
    func usbTick() {
        guard UserDefaults.standard.bool(forKey: "CampusNotes.usbEnabled") else { return }
        let fm = FileManager.default
        do {
            let inbox = spool.appendingPathComponent("inbox", isDirectory: true)
            try fm.createDirectory(at: inbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var next = records
            var accepted: [(URL, String)] = []
            let files = try fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                .filter { $0.lastPathComponent.contains("-folder-json-") && !badFiles.contains($0.lastPathComponent) }
            for file in files.prefix(1000) {
                do {
                    let info = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                    guard info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? Int.max) <= 8192 else { throw CampusNotesError.invalid }
                    let envelope = try JSONDecoder().decode(CampusProgressEnvelope.self, from: Data(contentsOf: file))
                    let value = try JSONDecoder().decode(CampusPersonalFolder.self, from: envelope.data)
                    guard value.valid, value.documentID == envelope.documentID,
                          envelope.version.kind == "folder", envelope.version.ext == "json",
                          envelope.version.date == value.date, envelope.version.digest == CampusProgress.hash(envelope.data),
                          name(value, data: envelope.data) == file.lastPathComponent else { throw CampusNotesError.invalid }
                    if let old = next[value.id], old != value {
                        guard old.courseID == value.courseID, old.title == value.title else { throw CampusNotesError.invalid }
                        if old.deleted == true {
                            // Deleted stays deleted.
                        } else if value.deleted == true {
                            next[value.id] = value
                        } else if value.date > old.date, value.parent != old.parent {
                            // Moved on another device; the newest move wins.
                            next[value.id] = value
                        }
                    } else { next[value.id] = value }
                    accepted.append((file, value.id))
                } catch is DecodingError { badFiles.insert(file.lastPathComponent) }
                catch is CampusNotesError { badFiles.insert(file.lastPathComponent) }
                catch { continue }
            }
            if next != records { try commit(next) }
            let removedKeys = Set(records.values.filter { isDeletedKey($0.key) }.map(\.key))
            try CampusNoteLibrary.shared.removePersonalContents(keys: removedKeys)
            for (file, id) in accepted {
                if let value = records[id] { try publish(value); try fm.removeItem(at: file) }
            }
            if Date().timeIntervalSince(lastPublish) > 60 {
                for value in records.values { try publish(value) }
                lastPublish = Date()
            }
        } catch { lastPublish = .distantPast }
    }
}

 
// Display names are separate from physical storage and source Moodle identities.
// A nil name is a synchronized reset, not deletion of the rename record.
private struct CampusMaterialName: Codable, Equatable {
    let id: String
    let name: String?
    let date: Date
}
@MainActor final class CampusMaterialNames {
    static let shared = CampusMaterialNames()
    private let defaultsKey = "CampusStream.materialNames.v1"
    private var entries: [String: CampusMaterialName] = [:]
    private init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let saved = try? JSONDecoder().decode([String: CampusMaterialName].self, from: data) {
            entries = saved.filter { $0.key == $0.value.id && valid($0.value) }
        }
    }
    private func key(_ material: String, course: URL) -> String? {
        guard let courseID = CampusPDFPlacement.course(course) else { return nil }
        return CampusProgress.hash(Data(("campus-name-v1|" + courseID + "|" + material).utf8))
    }
    private func valid(_ entry: CampusMaterialName) -> Bool {
        entry.id.count == 64 && entry.id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
        entry.date.timeIntervalSinceReferenceDate.isFinite &&
        (entry.name.map { !$0.isEmpty && $0.count <= 200 && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) } ?? true)
    }
    private func commit(_ next: [String: CampusMaterialName]) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(next), forKey: defaultsKey)
        entries = next
        CampusImportedPDFs.shared.changed()
    }
    func name(_ material: String, course: URL) -> String? {
        guard let id = key(material, course: course) else { return nil }
        return entries[id]?.name
    }
    func rename(_ material: String, course: URL, name: String?) throws {
        guard let id = key(material, course: course) else { throw CampusNotesError.invalid }
        let title = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let date = max(Date(), (entries[id]?.date ?? .distantPast).addingTimeInterval(0.001))
        let entry = CampusMaterialName(id: id, name: title, date: date)
        guard valid(entry) else { throw CampusNotesError.invalid }
        var next = entries; next[id] = entry
        try commit(next)
    }
    private func bytes(_ entry: CampusMaterialName) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(entry)
    }
    private func filename(_ entry: CampusMaterialName, data: Data) -> String {
        entry.id + "-rename-json-" + String(format: "%016llx", entry.date.timeIntervalSinceReferenceDate.bitPattern) + "-" + CampusProgress.hash(data) + ".json"
    }
    private func publish(_ entry: CampusMaterialName, to outbox: URL) throws {
        let data = try bytes(entry)
        let name = filename(entry, data: data)
        let target = outbox.appendingPathComponent(name)
        let fm = FileManager.default
        if !fm.fileExists(atPath: target.path) {
            let envelope = CampusProgressEnvelope(documentID: entry.id, title: "Material name",
                version: .init(digest: CampusProgress.hash(data), kind: "rename", ext: "json", date: entry.date, device: "CampusStream"), data: data)
            try JSONEncoder().encode(envelope).write(to: target, options: .atomic)
        }
        for file in try fm.contentsOfDirectory(at: outbox, includingPropertiesForKeys: nil)
            where file.lastPathComponent.hasPrefix(entry.id + "-rename-json-") && file.lastPathComponent != name {
            try? fm.removeItem(at: file)
        }
    }
    func usbTick(inbox: URL, outbox: URL) throws {
        let fm = FileManager.default
        var next = entries
        var accepted: [URL] = []
        for file in try fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            where file.lastPathComponent.contains("-rename-json-") {
            do {
                let info = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? Int.max) <= 8192 else { continue }
                let envelope = try JSONDecoder().decode(CampusProgressEnvelope.self, from: Data(contentsOf: file))
                let value = try JSONDecoder().decode(CampusMaterialName.self, from: envelope.data)
                guard valid(value), value.id == envelope.documentID, envelope.version.kind == "rename",
                      envelope.version.ext == "json", envelope.version.date == value.date,
                      envelope.version.digest == CampusProgress.hash(envelope.data),
                      filename(value, data: envelope.data) == file.lastPathComponent else { continue }
                if let old = next[value.id] {
                    let oldDigest = CampusProgress.hash(try bytes(old))
                    if value.date > old.date || (value.date == old.date && envelope.version.digest > oldDigest) {
                        next[value.id] = value
                    }
                } else { next[value.id] = value }
                accepted.append(file)
            } catch { continue }
        }
        if next != entries { try commit(next) }
        for value in entries.values { try publish(value, to: outbox) }
        for file in accepted { try fm.removeItem(at: file) }
    }
}


// Shared text-note store, scoped to the same account and lecture IDs on both
// platforms. USB records contain an opaque key, text, and revision, never credentials.
// Optional metadata preserves compatibility with older note envelopes.
// The account is still identified by the existing opaque document hash.
private struct CampusLectureNoteMetadata: Codable, Equatable {
    let lectureID: Int
    let title: String
    let courseName: String
    /// Lets the notes list open the recording. Optional: older notes lack it.
    var courseSlug: String? = nil
    init(_ video: Video) {
        lectureID = video.id
        title = String(video.lecture.title.prefix(500))
        courseName = String(video.courseName.prefix(500))
        courseSlug = Self.safeSlug(video.courseSlug) ? video.courseSlug : nil
    }
    static func safeSlug(_ slug: String) -> Bool {
        !slug.isEmpty && slug.count <= 200 && slug.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0)
        } && slug.unicodeScalars.allSatisfy(\.isASCII) && !slug.hasPrefix(".")
    }
    var valid: Bool {
        lectureID > 0 && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        title.count <= 500 && courseName.count <= 500 &&
        title.utf8.count <= 4000 && courseName.utf8.count <= 4000 &&
        (courseSlug.map(Self.safeSlug) ?? true)
    }
}
private struct CampusLectureTextRecord: Codable, Equatable {
    let id: String
    let text: String
    let date: Date
    var metadata: CampusLectureNoteMetadata? = nil
    // A metadata-only upgrade advances the wire revision but not the user's edit time.
    var modified: Date? = nil
    var modificationDate: Date { modified ?? date }
}
struct CampusLectureNoteSummary: Identifiable, Hashable {
    let id: Int
    let title: String
    let courseName: String
    var courseSlug: String? = nil
    let modified: Date
    let preview: String
}
@MainActor final class CampusLectureTextStore: ObservableObject {
    static let shared = CampusLectureTextStore()
    private struct Saved: Codable {
        var records: [String: CampusLectureTextRecord] = [:]
        var recovered: [String: [CampusLectureTextRecord]] = [:]
    }
    private let maxTextBytes = 1_048_576
    private let maxEnvelopeBytes = 8_000_000
    private let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CampusStream/LectureTextNotes", isDirectory: true)
    private var file: URL { root.appendingPathComponent("index.json") }
    @Published private var saved = Saved()
    @Published private(set) var warning: String?
    private var readable = true
    private var badFiles = Set<String>()
    private init() {
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                saved = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: file))
                guard saved.records.allSatisfy({ $0.key == $0.value.id && valid($0.value) }),
                      saved.recovered.allSatisfy({ pair in pair.value.allSatisfy { $0.id == pair.key && valid($0) } }) else {
                    throw CampusNotesError.invalid
                }
            } catch {
                readable = false
                warning = "Lecture notes could not be loaded. The original file has been retained."
            }
        }
    }
    private func key(_ lectureID: Int, scope: String) -> String {
        CampusProgress.hash(Data(("campus-lecture-note-v1|" + scope + "|" + String(lectureID)).utf8))
    }
    private func valid(_ record: CampusLectureTextRecord) -> Bool {
        record.id.count == 64 && record.id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
        record.date.timeIntervalSinceReferenceDate.isFinite && record.date.timeIntervalSinceReferenceDate >= 0 &&
        record.text.utf8.count <= maxTextBytes &&
        (record.metadata?.valid ?? true) &&
        (record.modified.map { $0.timeIntervalSinceReferenceDate.isFinite && $0.timeIntervalSinceReferenceDate >= 0 && $0 <= record.date } ?? true)
    }
    private func bytes(_ record: CampusLectureTextRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(record)
    }
    private func filename(_ record: CampusLectureTextRecord, data: Data) -> String {
        record.id + "-lecturenote-json-" + String(format: "%016llx", record.date.timeIntervalSinceReferenceDate.bitPattern) + "-" + CampusProgress.hash(data) + ".json"
    }
    private func commit(_ next: Saved) throws {
        guard readable else { throw CampusNotesError.invalid }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        saved = next
    }
    func text(_ lectureID: Int, scope: String) -> String {
        saved.records[key(lectureID, scope: scope)]?.text ?? ""
    }
    func binding(_ lectureID: Int, scope: String) -> Binding<String> {
        Binding(get: { self.text(lectureID, scope: scope) }, set: { self.set($0, lectureID: lectureID, scope: scope) })
    }
    func binding(_ video: Video, scope: String) -> Binding<String> {
        Binding(get: { self.text(video.id, scope: scope) },
                set: { self.set($0, lectureID: video.id, scope: scope, video: video) })
    }
    // Existing anonymous records can be identified from the current account's
    // course catalogue, history, saved lectures and offline downloads.
    func register(_ videos: [Video], scope: String) {
        guard readable else { return }
        var next = saved
        var changed = false
        for video in videos {
            let id = key(video.id, scope: scope)
            guard let old = next.records[id] else { continue }
            let metadata = CampusLectureNoteMetadata(video)
            // Fill in missing details once: older notes lack the course address.
            guard metadata.valid, old.metadata == nil || (old.metadata?.courseSlug == nil && metadata.courseSlug != nil) else { continue }
            next.records[id] = CampusLectureTextRecord(id: old.id, text: old.text,
                date: old.date.addingTimeInterval(0.001), metadata: metadata, modified: old.modificationDate)
            changed = true
        }
        guard changed else { return }
        do { try commit(next) }
        catch { warning = "Could not save lecture note details: " + error.localizedDescription }
    }
    func summaries(scope: String, knownVideos: [Video]) -> [CampusLectureNoteSummary] {
        var known: [String: CampusLectureNoteMetadata] = [:]
        for video in knownVideos {
            let metadata = CampusLectureNoteMetadata(video)
            if metadata.valid { known[key(video.id, scope: scope)] = metadata }
        }
        return saved.records.values.compactMap { record -> CampusLectureNoteSummary? in
            guard !record.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let metadata = known[record.id] ?? record.metadata,
                  key(metadata.lectureID, scope: scope) == record.id else { return nil }
            return CampusLectureNoteSummary(id: metadata.lectureID, title: metadata.title,
                courseName: metadata.courseName, courseSlug: metadata.courseSlug ?? record.metadata?.courseSlug,
                modified: record.modificationDate,
                preview: String(record.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180)))
        }.sorted { a, b in
            if a.modified != b.modified { return a.modified > b.modified }
            return a.id < b.id
        }
    }
    func recoveredTexts(_ lectureID: Int, scope: String) -> [String] {
        (saved.recovered[key(lectureID, scope: scope)] ?? []).map(\.text)
    }
    // Migrate old Mac notes only if there is no newer synchronized record.
    func seed(_ text: String, lectureID: Int, scope: String) {
        let id = key(lectureID, scope: scope)
        guard !text.isEmpty, saved.records[id] == nil else { return }
        let record = CampusLectureTextRecord(id: id, text: text, date: Date(timeIntervalSinceReferenceDate: 0))
        guard valid(record) else { warning = "An old lecture note exceeds the migration limit; the original is retained."; return }
        var next = saved
        next.records[id] = record
        do { try commit(next) }
        catch { warning = "Could not migrate lecture note: " + error.localizedDescription }
    }
    func set(_ text: String, lectureID: Int, scope: String, video: Video? = nil) {
        let id = key(lectureID, scope: scope)
        guard readable else { return }
        guard text.utf8.count <= maxTextBytes else { warning = "Lecture notes are limited to 1 MB per lecture."; return }
        if saved.records[id]?.text == text {
            if let video, video.id == lectureID { register([video], scope: scope) }
            return
        }
        let supplied = video.flatMap { $0.id == lectureID ? CampusLectureNoteMetadata($0) : nil }
        let metadata = supplied.flatMap { $0.valid ? $0 : nil } ?? saved.records[id]?.metadata
        let previous = saved.records[id]?.date ?? .distantPast
        let date = max(Date(), previous.addingTimeInterval(0.001))
        var next = saved
        next.records[id] = CampusLectureTextRecord(id: id, text: text, date: date, metadata: metadata)
        do {
            try commit(next)
            warning = nil
        } catch { warning = "Could not save lecture note: " + error.localizedDescription }
    }
    private func publish(_ record: CampusLectureTextRecord, outbox: URL) throws {
        let data = try bytes(record)
        let name = filename(record, data: data)
        let target = outbox.appendingPathComponent(name)
        let fm = FileManager.default
        if !fm.fileExists(atPath: target.path) {
            let envelope = CampusProgressEnvelope(documentID: record.id, title: "Lecture text note",
                version: .init(digest: CampusProgress.hash(data), kind: "lecturenote", ext: "json", date: record.date, device: "CampusStream"), data: data)
            let encoded = try JSONEncoder().encode(envelope)
            guard encoded.count <= maxEnvelopeBytes else { throw CampusNotesError.tooLarge }
            try encoded.write(to: target, options: .atomic)
        }
        // Compare filenames, not Foundation URL identity.
        for item in try fm.contentsOfDirectory(at: outbox, includingPropertiesForKeys: nil)
            where item.lastPathComponent.hasPrefix(record.id + "-lecturenote-json-") && item.lastPathComponent != name {
            try? fm.removeItem(at: item)
        }
        guard fm.fileExists(atPath: target.path) else { throw CampusNotesError.missing }
    }
    private func preserve(_ record: CampusLectureTextRecord, in next: inout Saved) {
        guard !record.text.isEmpty else { return }
        var history = next.recovered[record.id] ?? []
        guard !history.contains(where: { $0.text == record.text }) else { return }
        history.insert(record, at: 0)
        // Keep recent displaced versions for manual recovery.
        next.recovered[record.id] = Array(history.prefix(10))
    }
    func usbTick(inbox: URL, outbox: URL) {
        guard readable else { return }
        do {
            let fm = FileManager.default
            var next = saved
            var accepted: [URL] = []
            for item in try fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                where item.lastPathComponent.contains("-lecturenote-json-") && !badFiles.contains(item.lastPathComponent) {
                do {
                    let info = try item.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                    guard info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? Int.max) <= maxEnvelopeBytes else { throw CampusNotesError.invalid }
                    let envelope = try JSONDecoder().decode(CampusProgressEnvelope.self, from: Data(contentsOf: item))
                    let value = try JSONDecoder().decode(CampusLectureTextRecord.self, from: envelope.data)
                    guard valid(value), value.id == envelope.documentID, envelope.version.kind == "lecturenote",
                          envelope.version.ext == "json", envelope.version.date == value.date,
                          envelope.version.digest == CampusProgress.hash(envelope.data),
                          filename(value, data: envelope.data) == item.lastPathComponent,
                          try bytes(value) == envelope.data else { throw CampusNotesError.invalid }
                    if let old = next.records[value.id] {
                        let oldDigest = CampusProgress.hash(try bytes(old))
                        let newer = value.date > old.date || (value.date == old.date && envelope.version.digest > oldDigest)
                        if newer {
                            if old.text != value.text { preserve(old, in: &next) }
                            next.records[value.id] = value
                        } else if old.text != value.text { preserve(value, in: &next) }
                    } else { next.records[value.id] = value }
                    accepted.append(item)
                } catch {
                    badFiles.insert(item.lastPathComponent)
                    warning = "A lecture note transfer was invalid. Existing notes were kept."
                }
            }
            if next.records != saved.records || next.recovered != saved.recovered { try commit(next) }
            for record in saved.records.values { try publish(record, outbox: outbox) }
            for item in accepted { try fm.removeItem(at: item) }
        } catch { warning = "Lecture note USB sync failed: " + error.localizedDescription }
    }
}

@MainActor struct CampusLectureNoteHistory: View {
    let lectureID: Int
    let scope: String
    @ObservedObject private var notes = CampusLectureTextStore.shared
    @State private var selected: String?
    var body: some View {
        let recovered = notes.recoveredTexts(lectureID, scope: scope)
        if !recovered.isEmpty {
            Menu {
                ForEach(Array(recovered.enumerated()), id: \.offset) { i, text in
                    Button("Previous version \(i + 1)") { selected = text }
                }
            } label: { Label("Previous versions", systemImage: "clock.arrow.circlepath") }
            .sheet(isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Previous lecture note").font(.headline)
                    ScrollView { Text(selected ?? "").frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                    if let selected {
                        ShareLink(item: selected) { Label("Share or copy", systemImage: "square.and.arrow.up") }
                    }
                    Button("Done") { selected = nil }.buttonStyle(.borderedProminent)
                }.padding(20).frame(minWidth: 280, minHeight: 240)
            }
        }
    }
}


// A separate revision for every bookmark allows independent additions to merge.
// Unbookmarking publishes a durable tombstone; older devices cannot resurrect it.
private struct CampusBookmarkRecord: Codable, Equatable {
    let id: String
    let account: String
    let category: String
    let itemID: Int
    let date: Date
    let active: Bool
    var video: Video? = nil
    var course: Course? = nil
}
@MainActor final class CampusBookmarkStore: ObservableObject {
    static let shared = CampusBookmarkStore()
    @Published private var records: [String: CampusBookmarkRecord] = [:]
    @Published private(set) var warning: String?
    static let didChange = Notification.Name("CampusBookmarkStore.didChange")
    private let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CampusStream/Bookmarks", isDirectory: true)
    private var file: URL { root.appendingPathComponent("index.json") }
    private let limit = 2_000_000
    private var readable = true
    private var badFiles = Set<String>()
    private init() {
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                let loaded = try JSONDecoder().decode([String: CampusBookmarkRecord].self, from: Data(contentsOf: file))
                guard loaded.allSatisfy({ $0.key == $0.value.id && valid($0.value) }) else { throw CampusNotesError.invalid }
                records = loaded
            } catch {
                readable = false
                warning = "Bookmark storage could not be read; the original file was retained."
            }
        }
    }
    private func account(_ scope: String) -> String {
        CampusProgress.hash(Data(("campus-bookmark-account-v1|" + scope).utf8))
    }
    private func key(_ account: String, _ category: String, _ itemID: Int) -> String {
        CampusProgress.hash(Data(("campus-bookmark-v1|" + account + "|" + category + "|" + String(itemID)).utf8))
    }
    private func digest(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private func safeSlug(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 512 && !value.contains("/") && !value.contains("?") &&
        !value.contains("#") && value != "." && value != ".." &&
        !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }
    private func safeCourse(_ course: Course) -> Course {
        let streams = course.recordings.prefix(250).map { Video(lecture: $0, courseName: course.name, courseSlug: course.slug).localCopy.lecture }
        return Course(id: course.id, name: course.name, slug: course.slug, semester: course.semester,
            streams: streams, lastRecording: nil, visibility: course.visibility)
    }
    private func valid(_ r: CampusBookmarkRecord) -> Bool {
        guard digest(r.account), r.id == key(r.account, r.category, r.itemID), r.itemID > 0,
              ["watch", "lecture", "course"].contains(r.category),
              r.date.timeIntervalSinceReferenceDate.isFinite, r.date.timeIntervalSinceReferenceDate >= 0 else { return false }
        if !r.active { return r.video == nil && r.course == nil }
        if r.category == "course" {
            guard let c = r.course, r.video == nil, c.id == r.itemID, safeSlug(c.slug),
                  c.name.utf8.count <= 4000, c.lastRecording == nil, (c.streams?.count ?? 0) <= 250 else { return false }
            return (c.streams ?? []).allSatisfy { $0.id > 0 && $0.hlsUrl == nil && $0.playlistUrl == nil }
        }
        guard let v = r.video, r.course == nil, v.id == r.itemID, safeSlug(v.courseSlug),
              v.courseName.utf8.count <= 4000, v.lecture.title.utf8.count <= 4000 else { return false }
        return v == v.localCopy
    }
    private func bytes(_ record: CampusBookmarkRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(record)
    }
    private func commit(_ next: [String: CampusBookmarkRecord]) throws {
        guard readable else { throw CampusNotesError.invalid }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        records = next
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
    private func matching(_ category: String, scope: String) -> [CampusBookmarkRecord] {
        let owner = account(scope)
        return records.values.filter { $0.account == owner && $0.category == category && $0.active }
            .sorted { a, b in a.date == b.date ? a.itemID < b.itemID : a.date > b.date }
    }
    func videos(_ category: String = "watch", scope: String) -> [Video] {
        matching(category, scope: scope).compactMap(\.video)
    }
    func courses(_ scope: String) -> [Course] { matching("course", scope: scope).compactMap(\.course) }
    func contains(_ category: String, id: Int, scope: String) -> Bool {
        records[key(account(scope), category, id)]?.active == true
    }
    private func put(_ category: String, itemID: Int, scope: String, video: Video?, course: Course?, seed: Bool = false) {
        guard readable else { return }
        let owner = account(scope)
        let id = key(owner, category, itemID)
        if seed && records[id] != nil { return }
        let active = seed || records[id]?.active != true
        let date = seed ? Date(timeIntervalSinceReferenceDate: 0) :
            max(Date(), (records[id]?.date ?? .distantPast).addingTimeInterval(0.001))
        let r = CampusBookmarkRecord(id: id, account: owner, category: category, itemID: itemID,
            date: date, active: active, video: active ? video?.localCopy : nil,
            course: active ? course.map(safeCourse) : nil)
        do {
            guard valid(r), try bytes(r).count <= limit / 2 else { throw CampusNotesError.invalid }
            var next = records; next[id] = r
            try commit(next)
            warning = nil
        } catch { warning = "Could not save bookmark: " + error.localizedDescription }
    }
    func toggle(_ video: Video, category: String = "watch", scope: String) {
        put(category, itemID: video.id, scope: scope, video: video, course: nil)
    }
    func toggle(_ course: Course, scope: String) {
        put("course", itemID: course.id, scope: scope, video: nil, course: course)
    }
    func migrate(_ videos: [Video], category: String = "watch", scope: String) {
        for video in videos { put(category, itemID: video.id, scope: scope, video: video, course: nil, seed: true) }
    }
    func migrate(_ courses: [Course], scope: String) {
        for course in courses { put("course", itemID: course.id, scope: scope, video: nil, course: course, seed: true) }
    }
    private func filename(_ r: CampusBookmarkRecord, _ data: Data) -> String {
        r.id + "-bookmark-json-" + String(format: "%016llx", r.date.timeIntervalSinceReferenceDate.bitPattern) + "-" + CampusProgress.hash(data) + ".json"
    }
    func usbTick(inbox: URL, outbox: URL) {
        guard readable else { return }
        do {
            let fm = FileManager.default
            var next = records
            var accepted: [URL] = []
            for item in try fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                where item.lastPathComponent.contains("-bookmark-json-") && !badFiles.contains(item.lastPathComponent) {
                do {
                    let info = try item.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                    guard info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? Int.max) <= limit else { throw CampusNotesError.invalid }
                    let e = try JSONDecoder().decode(CampusProgressEnvelope.self, from: Data(contentsOf: item))
                    let r = try JSONDecoder().decode(CampusBookmarkRecord.self, from: e.data)
                    guard valid(r), e.documentID == r.id, e.version.kind == "bookmark", e.version.ext == "json",
                          e.version.date == r.date, e.version.digest == CampusProgress.hash(e.data),
                          filename(r, e.data) == item.lastPathComponent, try bytes(r) == e.data else { throw CampusNotesError.invalid }
                    if let old = next[r.id] {
                        let oldDigest = CampusProgress.hash(try bytes(old))
                        if r.date > old.date || (r.date == old.date && e.version.digest > oldDigest) { next[r.id] = r }
                    } else { next[r.id] = r }
                    accepted.append(item)
                } catch {
                    badFiles.insert(item.lastPathComponent)
                    warning = "An invalid bookmark transfer was ignored."
                }
            }
            if next != records { try commit(next) }
            let existing = try fm.contentsOfDirectory(at: outbox, includingPropertiesForKeys: nil)
            for r in records.values {
                let data = try bytes(r)
                let name = filename(r, data)
                let url = outbox.appendingPathComponent(name)
                if !fm.fileExists(atPath: url.path) {
                    let envelope = CampusProgressEnvelope(documentID: r.id, title: "Lecture bookmark",
                        version: .init(digest: CampusProgress.hash(data), kind: "bookmark", ext: "json", date: r.date, device: "CampusStream"), data: data)
                    let encoded = try JSONEncoder().encode(envelope)
                    guard encoded.count <= limit else { throw CampusNotesError.tooLarge }
                    try encoded.write(to: url, options: .atomic)
                }
                for old in existing where old.lastPathComponent.hasPrefix(r.id + "-bookmark-json-") && old.lastPathComponent != name {
                    try? fm.removeItem(at: old)
                }
            }
            for item in accepted { try fm.removeItem(at: item) }
        } catch { warning = "Bookmark USB sync failed: " + error.localizedDescription }
    }
}
