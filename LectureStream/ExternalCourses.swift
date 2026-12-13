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
private struct ExternalCourse: Codable, Identifiable {
    let id: UUID
    var title: String
    var category: UUID?
    let base: String
    let materials: [ExternalMaterial]
    var viewed: Set<String> = []
    var syncIdentity: String? = nil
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
@MainActor private final class ExternalCourseLibrary: ObservableObject {
    static let shared = ExternalCourseLibrary()
    @Published private(set) var index = ExternalIndex()
    @Published private(set) var busy = false
    @Published var error: String?
    private let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CampusStream/ExternalCourses", isDirectory: true)
    private var manifest: URL { root.appendingPathComponent("index.json") }
    private init() {
        if let bytes = try? Data(contentsOf: manifest) {
            do { index = try JSONDecoder().decode(ExternalIndex.self, from: bytes) }
            catch { self.error = "The external course index could not be loaded." }
        }
    }
    private func commit(_ value: ExternalIndex) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(value).write(to: manifest, options: .atomic)
        index = value
    }
    func course(_ id: UUID?) -> ExternalCourse? { index.courses.first { $0.id == id } }
    func directory(_ course: ExternalCourse) -> URL {
        let folder = root.appendingPathComponent(course.id.uuidString, isDirectory: true)
        return course.base.isEmpty ? folder : folder.appendingPathComponent(course.base, isDirectory: true)
    }
    func file(_ item: ExternalMaterial, course: ExternalCourse) -> URL? {
        guard !item.folder, let parts = try? ExternalZIP.components(item.path),
              course.base.isEmpty || ((try? ExternalZIP.components(course.base))?.count == 1) else { return nil }
        let folder = directory(course).standardizedFileURL
        let url = parts.reduce(folder) { $0.appendingPathComponent($1) }.standardizedFileURL
        guard url.path.hasPrefix(folder.path + "/"),
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true else { return nil }
        return url
    }
    func importZIP(_ url: URL, category: UUID?) async -> UUID? {
        guard !busy else { return nil }
        busy = true; defer { busy = false }
        let root = self.root, id = UUID()
        do {
            let course = try await Task.detached(priority: .userInitiated) {
                try ExternalZIP.extract(url, root: root, id: id, category: category)
            }.value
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
    func move(_ course: ExternalCourse, category: UUID?) {
        var next = index
        guard let i = next.courses.firstIndex(where: { $0.id == course.id }) else { return }
        next.courses[i].category = category
        do { try commit(next) } catch { self.error = error.localizedDescription }
    }
    func rename(_ course: ExternalCourse, title: String) {
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        var next = index
        guard let i = next.courses.firstIndex(where: { $0.id == course.id }) else { return }
        next.courses[i].title = String(value.prefix(200))
        do { try commit(next) } catch { self.error = error.localizedDescription }
    }
    private var identifying = false
    private func progressKey(_ path: String, in course: ExternalCourse) -> String? {
        course.syncIdentity.map { CampusProgress.key("external", $0 + "|" + path) }
    }
    func viewed(_ item: ExternalMaterial, in course: ExternalCourse) -> Bool {
        if let key = progressKey(item.path, in: course), let value = CampusProgress.shared.value(key) { return value }
        return course.viewed.contains(item.path)
    }
    func viewedCount(_ course: ExternalCourse) -> Int {
        course.materials.filter { !$0.folder && viewed($0, in: course) }.count
    }
    func prepareProgress() async {
        guard !identifying else { return }
        identifying = true; defer { identifying = false }
        for course in index.courses where course.syncIdentity == nil {
            let directory = directory(course)
            let materials = course.materials
            do {
                let identity = try await Task.detached(priority: .utility) {
                    try ExternalZIP.fingerprint(materials, directory: directory)
                }.value
                var next = index
                guard let i = next.courses.firstIndex(where: { $0.id == course.id }) else { continue }
                next.courses[i].syncIdentity = identity
                try commit(next)
            } catch { continue } // missing files leave legacy marks local
        }
        var legacy: [String: Bool] = [:]
        for course in index.courses {
            for path in course.viewed {
                if let key = progressKey(path, in: course) { legacy[key] = true }
            }
        }
        CampusProgress.shared.seed(legacy, scope: "external")
    }
    func toggle(_ item: ExternalMaterial, in course: ExternalCourse) {
        var next = index
        guard let i = next.courses.firstIndex(where: { $0.id == course.id }) else { return }
        let value = !viewed(item, in: next.courses[i])
        if let key = progressKey(item.path, in: next.courses[i]) {
            guard CampusProgress.shared.set(key, scope: "external", viewed: value) else {
                self.error = "Could not save reading progress."; return
            }
        }
        if value { next.courses[i].viewed.insert(item.path) }
        else { next.courses[i].viewed.remove(item.path) }
        do { try commit(next) } catch { self.error = error.localizedDescription }
    }
    func remove(_ course: ExternalCourse) {
        var next = index; next.courses.removeAll { $0.id == course.id }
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
        let source = directory(course)
        let clean = course.title.components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)).joined(separator: "_")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CampusCourse-" + UUID().uuidString)
        let target = folder.appendingPathComponent(clean + ".zip")
        do {
            return try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                do {
                    try FileManager.default.zipItem(at: source, to: target, shouldKeepParent: false, compressionMethod: .deflate)
                    return target
                } catch { try? FileManager.default.removeItem(at: folder); throw error }
            }.value
        } catch { self.error = error.localizedDescription; return nil }
    }
}

@MainActor struct ExternalCoursesView: View {
    var onOpen: (MoodleFile) -> Void
    var onClose: () -> Void
    @StateObject private var library = ExternalCourseLibrary.shared
    @ObservedObject private var readingProgress = CampusProgress.shared
    @State private var selection: UUID?
    @State private var category: UUID?
    @State private var uncategorized = false
    @State private var search = ""
    @State private var expanded = Set<String>()
    @State private var importing = false
    @State private var addCategory = false
    @State private var categoryName = ""
    @State private var removing: ExternalCourse?
    @State private var renameCourse: ExternalCourse?
    @State private var newTitle = ""
    @State private var deleteCategory: UUID?
    @State private var exported: URL?
    private var selected: ExternalCourse? { library.course(selection) }
    private var categoryTitle: String {
        if uncategorized { return "Uncategorized" }
        return library.index.categories.first { $0.id == category }?.name ?? "All categories"
    }
    private var courses: [ExternalCourse] {
        library.index.courses.filter { course in
            (uncategorized ? course.category == nil : category == nil || course.category == category) &&
            (search.isEmpty || course.title.localizedCaseInsensitiveContains(search))
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    private struct Row: Identifiable {
        let item: ExternalMaterial
        let depth: Int
        var id: String { item.id }
    }
    private func rows(_ course: ExternalCourse) -> [Row] {
        if !search.isEmpty {
            return course.materials.filter { $0.path.localizedCaseInsensitiveContains(search) }.map { Row(item: $0, depth: 0) }
        }
        let grouped = Dictionary(grouping: course.materials, by: \.parent)
        var result: [Row] = []
        func visit(_ parent: String, _ depth: Int) {
            for item in (grouped[parent] ?? []).sorted(by: {
                if $0.folder != $1.folder { return $0.folder }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }) {
                result.append(Row(item: item, depth: depth))
                if item.folder && expanded.contains(item.path) { visit(item.path, depth + 1) }
            }
        }
        visit("", 0)
        return result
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
                    Text("\(library.viewedCount(course)) of \(course.materials.filter { !$0.folder }.count) viewed · Available offline")
                        .font(.caption).foregroundStyle(.secondary)
                    Menu {
                        Button("Uncategorized") { library.move(course, category: nil) }
                        ForEach(library.index.categories) { value in Button(value.name) { library.move(course, category: value.id) } }
                    } label: { Label("Move to category", systemImage: "folder") }
                    Button("Export course ZIP") { Task { exported = await library.exportZIP(course) } }.disabled(library.busy)
                    if let exported { ShareLink(item: exported) { Label("Share exported ZIP", systemImage: "square.and.arrow.up") } }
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
                    Button { importing = true } label: { Label("Import course ZIP", systemImage: "square.and.arrow.down") }
                        .disabled(library.busy)
                }
                TextField(selected == nil ? "Search courses" : "Search materials and folders", text: $search)
            }
            if let course = selected {
                Section("Course materials") {
                    ForEach(rows(course)) { row in
                        HStack(spacing: 8) {
                            Button {
                                if row.item.folder {
                                    if !search.isEmpty {
                                        search = ""
                                        let parts = row.item.path.components(separatedBy: "/")
                                        for n in 1...parts.count { expanded.insert(parts.prefix(n).joined(separator: "/")) }
                                    } else if expanded.contains(row.item.path) { expanded.remove(row.item.path) }
                                    else { expanded.insert(row.item.path) }
                                } else if let url = library.file(row.item, course: course) {
                                    onOpen(CampusStudyPDF.preferred(MoodleFile(url: url)))
                                } else { library.error = "The local file is missing." }
                            } label: {
                                HStack(spacing: 9) {
                                    if row.item.folder {
                                        Image(systemName: expanded.contains(row.item.path) ? "chevron.down" : "chevron.right").font(.caption)
                                    }
                                    Image(systemName: row.item.folder ? "folder.fill" : "doc")
                                        .foregroundStyle(row.item.folder ? Color.orange : Color.accentColor)
                                    VStack(alignment: .leading) {
                                        Text(row.item.name).foregroundStyle(.primary)
                                        if !search.isEmpty { Text(row.item.parent).font(.caption).foregroundStyle(.secondary) }
                                    }
                                    Spacer(minLength: 0)
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            if !row.item.folder {
                                let viewed = library.viewed(row.item, in: course)
                                Button { library.toggle(row.item, in: course) } label: {
                                    Image(systemName: viewed ? "checkmark.circle.fill" : "circle")
                                        .font(.title3).foregroundStyle(viewed ? Color.green : Color.secondary)
                                        .frame(minWidth: 32, minHeight: 36)
                                }.buttonStyle(.borderless).accessibilityLabel(viewed ? "Mark as not viewed" : "Mark as viewed")
                            }
                        }.padding(.leading, CGFloat(min(row.depth, 8)) * 16)
                    }
                }
            } else {
                Section("\(courses.count) courses") {
                    ForEach(courses) { course in
                        Button {
                            selection = course.id; search = ""; expanded = []; exported = nil
                        } label: {
                            HStack {
                                Image(systemName: "folder.fill").foregroundStyle(Color.orange)
                                VStack(alignment: .leading) {
                                    Text(course.title).font(.headline).foregroundStyle(.primary)
                                    Text(library.index.categories.first { $0.id == course.category }?.name ?? "Uncategorized")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        .contextMenu {
                            Button("Rename") { newTitle = course.title; renameCourse = course }
                            Menu("Move to category") {
                                Button("Uncategorized") { library.move(course, category: nil) }
                                ForEach(library.index.categories) { value in Button(value.name) { library.move(course, category: value.id) } }
                            }
                            Button("Delete imported course", role: .destructive) { removing = course }
                        }
                    }
                    if courses.isEmpty { Text("Import a ZIP archive to add a course.").foregroundStyle(.secondary) }
                }
            }
        }
        .task { await library.prepareProgress() }
        .sheet(isPresented: $importing) {
            ExternalCourseZIPPicker { url in
                importing = false
                guard let url else { return }
                let targetCategory = category
                Task {
                    if let id = await library.importZIP(url, category: targetCategory) {
                        selection = id; expanded = []; search = ""; exported = nil
                    }
                }
            }
        }
        .alert("Create category", isPresented: $addCategory) {
            TextField("Category name", text: $categoryName)
            Button("Create") { if let id = library.addCategory(categoryName) { category = id; uncategorized = false } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename course", isPresented: Binding(get: { renameCourse != nil }, set: { if !$0 { renameCourse = nil } })) {
            TextField("Course name", text: $newTitle)
            Button("Save") { if let course = renameCourse { library.rename(course, title: newTitle) }; renameCourse = nil }
            Button("Cancel", role: .cancel) { renameCourse = nil }
        }
        .confirmationDialog("Delete this imported course and its files?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Delete", role: .destructive) {
                if let course = removing { library.remove(course); if selection == course.id { selection = nil } }
                removing = nil
            }
        }
        .confirmationDialog("Remove category? Its courses will become uncategorized.", isPresented: Binding(get: { deleteCategory != nil }, set: { if !$0 { deleteCategory = nil } })) {
            Button("Remove category", role: .destructive) {
                if let id = deleteCategory { library.removeCategory(id); if category == id { category = nil } }
                deleteCategory = nil
            }
        }
        .alert("External courses", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button("OK") { library.error = nil }
        } message: { Text(library.error ?? "") }
    }
}


#if os(iOS)
// Use a dedicated UIKit document picker rather than competing with the
// enclosing Moodle view's SwiftUI PDF fileImporter.
private struct ExternalCourseZIPPicker: UIViewControllerRepresentable {
    let onPick: (URL?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.zip], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {
        context.coordinator.onPick = onPick
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var onPick: (URL?) -> Void
        init(onPick: @escaping (URL?) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onPick(nil)
        }
    }
}
#endif
