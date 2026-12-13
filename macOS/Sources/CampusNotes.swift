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
    var label: String { kind == "original" ? "Original PDF" : ext == "goodnotes" ? "Editable GoodNotes file" : "Annotated PDF" }
}
private struct CampusNoteRecord: Codable, Identifiable, Equatable {
    let id: String
    var title: String
    var versions: [CampusNoteVersion]
}
private struct CampusNotePayload: Codable {
    let documentID: String
    let title: String
    let version: CampusNoteVersion
    let data: Data
}
private struct CampusNoteArchive: Codable {
    let format: Int
    let files: [CampusNotePayload]
}
private enum CampusNotesError: LocalizedError {
    case unsupported, invalid, tooLarge, missing
    var errorDescription: String? {
        switch self {
        case .unsupported: return "Choose an exported PDF or .goodnotes document, not a backup ZIP."
        case .invalid: return "This document or transfer archive is invalid."
        case .tooLarge: return "This transfer exceeds the size limit. Export one document at a time (up to 64 MB of files)."
        case .missing: return "A saved version could not be found."
        }
    }
}
@MainActor private final class CampusNoteLibrary: ObservableObject {
    static let shared = CampusNoteLibrary()
    @Published private(set) var records: [CampusNoteRecord] = []
    @Published private(set) var usbEnabled = UserDefaults.standard.bool(forKey: "CampusNotes.usbEnabled")
    @Published private(set) var usbStatus = "Automatic USB sync is off."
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
        }
    }
    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private static func isDigest(_ s: String) -> Bool {
        s.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private static func validVersion(_ v: CampusNoteVersion) -> Bool {
        isDigest(v.digest) && ["original", "annotated"].contains(v.kind) &&
        ["pdf", "goodnotes"].contains(v.ext) && (v.kind != "original" || v.ext == "pdf")
    }
    // Same resource ID on Mac and iPad; strip all session parameters and hosts.
    // Unknown origins use the actual PDF fingerprint instead of a filename.
    private static func identity(source: URL?, data: Data) -> String {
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
        return hash(data)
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
    private func read(_ url: URL, maximum: Int) throws -> Data {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard info.isRegularFile == true, let size = info.fileSize, size > 0 else { throw CampusNotesError.invalid }
        guard size <= maximum else { throw CampusNotesError.tooLarge }
        let data = try Data(contentsOf: url)
        guard data.count <= maximum else { throw CampusNotesError.tooLarge }
        return data
    }
    private func validate(_ data: Data, version: CampusNoteVersion) throws {
        guard Self.validVersion(version), !data.isEmpty, data.count <= maxBytes,
              Self.hash(data) == version.digest else { throw CampusNotesError.invalid }
        if version.ext == "pdf" {
            guard data.prefix(1024).range(of: Data("%PDF-".utf8)) != nil else { throw CampusNotesError.invalid }
        }
    }
    private func saveIndex(_ next: [CampusNoteRecord]) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(next).write(to: indexURL, options: .atomic)
        records = next
    }
    func url(_ version: CampusNoteVersion, in record: CampusNoteRecord) -> URL? {
        guard Self.isDigest(record.id), Self.validVersion(version) else { return nil }
        let file = root.appendingPathComponent(record.id, isDirectory: true)
            .appendingPathComponent(version.id, isDirectory: true)
            .appendingPathComponent(Self.safeTitle(record.title) + "." + version.ext)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }
    private func add(_ payload: CampusNotePayload) throws -> Bool {
        guard Self.isDigest(payload.documentID) else { throw CampusNotesError.invalid }
        try validate(payload.data, version: payload.version)
        var next = records
        var item = record(payload.documentID) ?? CampusNoteRecord(id: payload.documentID, title: Self.safeTitle(payload.title), versions: [])
        let previous = item
        let slot = Self.slot(payload.version)
        if let latest = item.versions.filter({ Self.slot($0) == slot }).sorted(by: Self.newer).first,
           url(latest, in: item) != nil {
            if latest.id == payload.version.id {
                // A re-export of identical bytes need not duplicate the file.
                // Converge metadata so the USB helper does not resend it forever.
                if Self.newer(payload.version, latest) {
                    item.versions.removeAll { Self.slot($0) == slot }
                    item.versions.append(payload.version)
                    item.versions.sort(by: Self.newer)
                    if let i = next.firstIndex(where: { $0.id == item.id }) { next[i] = item }
                    try saveIndex(next)
                    if usbEnabled { do { try publishUSB(item, version: payload.version) } catch { usbStatus = "USB staging failed: " + error.localizedDescription } }
                }
                return false
            }
            // Archive timestamps describe the original export/import, not the USB copy date.
            guard Self.newer(payload.version, latest) else { return false }
        }
        let directory = root.appendingPathComponent(item.id, isDirectory: true)
            .appendingPathComponent(payload.version.id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = directory.appendingPathComponent(Self.safeTitle(item.title) + "." + payload.version.ext)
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
    func register(_ file: MoodleFile) throws -> String {
        guard file.url.pathExtension.lowercased() == "pdf" else { throw CampusNotesError.unsupported }
        let data = try read(file.url, maximum: maxBytes)
        let id = Self.identity(source: file.source, data: data)
        let version = CampusNoteVersion(digest: Self.hash(data), kind: "original", ext: "pdf", date: Date(), device: Self.device)
        _ = try add(CampusNotePayload(documentID: id, title: file.url.deletingPathExtension().lastPathComponent, version: version, data: data))
        return id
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
        return try add(CampusNotePayload(documentID: item.id, title: item.title, version: v, data: data))
    }
    func archive(documentID: String?) throws -> Data {
        var payloads: [CampusNotePayload] = []
        var total = 0
        for item in records where documentID == nil || item.id == documentID {
            for version in item.versions {
                guard let url = url(version, in: item) else { throw CampusNotesError.missing }
                let data = try read(url, maximum: maxBytes)
                total += data.count
                guard total <= maxBytes else { throw CampusNotesError.tooLarge }
                try validate(data, version: version)
                payloads.append(CampusNotePayload(documentID: item.id, title: item.title, version: version, data: data))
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
            let bytes = try read(source, maximum: maxBytes)
            try validate(bytes, version: version)
            let payload = CampusNotePayload(documentID: record.id, title: record.title, version: version, data: bytes)
            try JSONEncoder().encode(payload).write(to: target, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        }
        let prefix = record.id + "-" + version.kind + "-" + version.ext + "-"
        for file in try fm.contentsOfDirectory(at: outgoing, includingPropertiesForKeys: nil)
            where file.lastPathComponent.hasPrefix(prefix) && file.pathExtension == "json" && file != target {
            try? fm.removeItem(at: file)
        }
    }
    func usbTick() {
        guard usbEnabled else { return }
        do {
            if !usbPrepared { try prepareUSB() }
            let fm = FileManager.default
            var applied = 0
            let files = try fm.contentsOfDirectory(at: incoming, includingPropertiesForKeys: [.isRegularFileKey])
                .filter { $0.pathExtension == "json" }
            for file in files.prefix(100) {
                guard !usbFailures.contains(file.lastPathComponent) else { continue }
                do {
                    let bytes = try read(file, maximum: 96_000_000)
                    let payload = try JSONDecoder().decode(CampusNotePayload.self, from: bytes)
                    guard Self.isDigest(payload.documentID), Self.validVersion(payload.version),
                          payload.version.date.timeIntervalSinceReferenceDate.isFinite,
                          usbName(payload.documentID, payload.version) == file.lastPathComponent else { throw CampusNotesError.invalid }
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
            if Date().timeIntervalSince(lastUSBPublish) > 60 {
                for item in records {
                    for version in item.versions { try publishUSB(item, version: version) }
                }
                lastUSBPublish = Date()
            }
            if applied > 0 { usbStatus = "Imported \(applied) updated note files over USB." }
            else if usbFailures.isEmpty { usbStatus = "Notes ready for automatic USB exchange." }
        } catch { usbStatus = "USB staging: " + error.localizedDescription }
    }
    func remove(_ item: CampusNoteRecord) throws {
        try saveIndex(records.filter { $0.id != item.id })
        try? FileManager.default.removeItem(at: root.appendingPathComponent(item.id, isDirectory: true))
        // Deletions are local only; a still-present copy on the peer can return.
        if let files = try? FileManager.default.contentsOfDirectory(at: outgoing, includingPropertiesForKeys: nil) {
            for file in files where file.lastPathComponent.hasPrefix(item.id + "-") && file.pathExtension == "json" {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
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
    func body(content: Content) -> some View {
        content.task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                CampusNoteLibrary.shared.usbTick()
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { break }
            }
        }
    }
}

@MainActor struct CampusNotesPanel: View {
    let file: MoodleFile?
    @Environment(\.dismiss) private var dismiss
    @StateObject private var library = CampusNoteLibrary.shared
    @State private var selection: String?
    @State private var preview: URL?
    @State private var importing = false
    @State private var importTransfer = false
    @State private var importingID: String?
    @State private var exporting = false
    @State private var exportDocument: CampusNoteTransfer?
    @State private var message = ""
    @State private var removing: CampusNoteRecord?
    private var item: CampusNoteRecord? { library.record(selection) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let preview {
                    HStack {
                        Button { self.preview = nil } label: { Label("Back to documents", systemImage: "chevron.left") }
                        Spacer()
                        ShareLink(item: preview)
                    }.padding()
                    CampusNotesPDFView(url: preview).id(preview)
                } else {
                    List {
                        Section {
                            Text("Open a copy in GoodNotes 5. When finished, export it as PDF or .goodnotes to Files, then import that export here. The current Moodle original is kept separately from your notes. Only the newest PDF and editable GoodNotes export are retained.")
                                .font(.callout).foregroundStyle(.secondary)
                            if !message.isEmpty { Text(message).font(.callout) }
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
                                   let url = library.url(original, in: item) {
                                    goodNotesButton(url, title: "Open original in GoodNotes")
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
                                                if version.ext == "pdf" { Button("View PDF") { preview = url }.buttonStyle(.borderless) }
                                                goodNotesButton(url, title: "Open in GoodNotes")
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
                        Section("Automatic USB synchronization") {
                            Toggle("Automatically sync study notes over USB", isOn: Binding(
                                get: { library.usbEnabled }, set: { library.setUSB($0) }))
                            Text(library.usbStatus).font(.caption).foregroundStyle(.secondary)
                            #if os(macOS)
                            CampusUSBSetupView()
                            #else
                            Text("Enable once, then connect to your trusted Mac after importing a GoodNotes export. The Mac helper transfers files even while CampusStream is closed. Received files appear automatically when the app is next active.").font(.caption).foregroundStyle(.secondary)
                            #endif
                            Text("Only the chosen trusted device and CampusStream's shared sync folder are used. No network service. Latest export wins; deletions are not propagated.").font(.caption).foregroundStyle(.secondary)
                        }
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
                }
            }
            .navigationTitle("GoodNotes & study notes")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .task {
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
            Text("One-time setup: enable USB sync in both apps, connect and unlock only your intended iPad, and trust this Mac. The installer uses a local Python 3 virtual environment, installs pymobiledevice3, and registers a per-user login agent. Python 3.11+ and internet are needed once.")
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
