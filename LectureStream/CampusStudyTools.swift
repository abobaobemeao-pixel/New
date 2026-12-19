// Study tools shared by the iOS and macOS apps (this file is identical in both):
// - jumping to a page when a PDF opens (from overviews and search)
// - page bookmarks, stored in the PDF's outline under "Bookmarks"
// - collecting highlights, notes and bookmarks for overviews and export
// - search across all of your materials
// - storage sizes

import Foundation
import PDFKit
import SwiftUI
import Combine

// MARK: - Opening a PDF at a page

/// Remembers which page a PDF should open at. The reader takes the request
/// when it loads that file.
@MainActor enum CampusPageRequest {
    private static var pending: [String: Int] = [:]
    static func request(_ url: URL, page: Int) {
        pending[url.standardizedFileURL.path] = max(0, page)
    }
    static func take(_ url: URL) -> Int? {
        pending.removeValue(forKey: url.standardizedFileURL.path)
    }
}

// MARK: - Bookmarks in the PDF outline

enum CampusBookmarks {
    static let folderTitle = "Bookmarks"

    private static func folder(in document: PDFDocument, create: Bool) -> PDFOutline? {
        if document.outlineRoot == nil {
            guard create else { return nil }
            document.outlineRoot = PDFOutline()
        }
        guard let root = document.outlineRoot else { return nil }
        for index in 0..<root.numberOfChildren {
            // Some PDF writers give folders a destination too; a folder with
            // entries is ours either way.
            if let child = root.child(at: index), child.label == folderTitle,
               child.destination == nil || child.numberOfChildren > 0 { return child }
        }
        guard create else { return nil }
        let folder = PDFOutline()
        folder.label = folderTitle
        root.insertChild(folder, at: root.numberOfChildren)
        return folder
    }
    /// Bookmarked pages (0-based) with their titles, in page order.
    static func list(_ document: PDFDocument) -> [(page: Int, title: String)] {
        guard let folder = folder(in: document, create: false) else { return [] }
        var result: [(page: Int, title: String)] = []
        for index in 0..<folder.numberOfChildren {
            guard let child = folder.child(at: index), let page = child.destination?.page else { continue }
            let number = document.index(for: page)
            guard number != NSNotFound else { continue }
            result.append((number, child.label ?? "Page \(number + 1)"))
        }
        return result.sorted { $0.page < $1.page }
    }
    static func contains(_ document: PDFDocument, page: Int) -> Bool {
        list(document).contains { $0.page == page }
    }
    static func add(_ document: PDFDocument, page index: Int, title: String) {
        guard let page = document.page(at: index) else { return }
        // Clear an old bookmark first: removing the last one also removes an
        // empty folder, so the folder must be looked up (or made) afterwards.
        remove(document, page: index)
        guard let folder = folder(in: document, create: true) else { return }
        let item = PDFOutline()
        item.label = title
        let top = page.bounds(for: .cropBox)
        item.destination = PDFDestination(page: page, at: CGPoint(x: top.minX, y: top.maxY))
        // Keep the folder sorted by page.
        var position = folder.numberOfChildren
        for i in 0..<folder.numberOfChildren {
            if let other = folder.child(at: i)?.destination?.page, document.index(for: other) > index { position = i; break }
        }
        folder.insertChild(item, at: position)
    }
    static func remove(_ document: PDFDocument, page index: Int) {
        guard let folder = folder(in: document, create: false) else { return }
        for i in stride(from: folder.numberOfChildren - 1, through: 0, by: -1) {
            if let child = folder.child(at: i), let page = child.destination?.page, document.index(for: page) == index {
                child.removeFromParent()
            }
        }
        if folder.numberOfChildren == 0 { folder.removeFromParent() }
    }
}

// MARK: - Highlights, notes and bookmarks of documents

struct CampusMarkEntry: Identifiable, Sendable {
    enum Kind: Sendable { case mark(CampusTextMarkupKind), bookmark }
    let id = UUID()
    let page: Int            // 0-based
    let kind: Kind
    let text: String
    let note: String
    var rect: CGRect = .zero
    var symbol: String {
        switch kind {
        case .mark(let kind): return kind.symbol
        case .bookmark: return "bookmark.fill"
        }
    }
    var label: String {
        switch kind {
        case .mark(let kind): return kind.title
        case .bookmark: return "Bookmark"
        }
    }
}

struct CampusMarkGroup: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let url: URL
    let entries: [CampusMarkEntry]
}

enum CampusStudyScan {
    /// All marks and bookmarks in a document, in page order.
    static func entries(in document: PDFDocument) -> [CampusMarkEntry] {
        var result: [CampusMarkEntry] = []
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let marks = page.annotations.filter { CampusTextMarkupKind.of($0) != nil }
                .sorted { $0.bounds.maxY != $1.bounds.maxY ? $0.bounds.maxY > $1.bounds.maxY : $0.bounds.minX < $1.bounds.minX }
            for annotation in marks {
                guard let kind = CampusTextMarkupKind.of(annotation) else { continue }
                let text = page.selection(for: annotation.bounds.insetBy(dx: 0.5, dy: 0.5))?.string?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                result.append(CampusMarkEntry(page: index, kind: .mark(kind), text: text, note: annotation.contents ?? "", rect: annotation.bounds))
            }
        }
        for bookmark in CampusBookmarks.list(document) {
            result.append(CampusMarkEntry(page: bookmark.page, kind: .bookmark, text: bookmark.title, note: ""))
        }
        // A mark that runs over several lines is stored line by line; the
        // lines directly below each other become one entry.
        var merged: [CampusMarkEntry] = []
        for entry in result.enumerated().sorted(by: { $0.element.page != $1.element.page ? $0.element.page < $1.element.page : $0.offset < $1.offset }).map(\.element) {
            if case .mark(let kind) = entry.kind, let last = merged.last, case .mark(let lastKind) = last.kind,
               lastKind == kind, last.page == entry.page, last.note.isEmpty, entry.note.isEmpty,
               last.rect.minY - entry.rect.maxY < max(last.rect.height, entry.rect.height) * 0.8,
               last.rect.minY > entry.rect.midY {
                merged[merged.count - 1] = CampusMarkEntry(page: last.page, kind: last.kind, text: last.text + " " + entry.text, note: "",
                                                           rect: entry.rect)
            } else { merged.append(entry) }
        }
        return merged
    }
    /// Reads several PDFs off the main thread.
    static func scan(_ files: [(title: String, url: URL)]) async -> [CampusMarkGroup] {
        await Task.detached(priority: .userInitiated) {
            files.compactMap { file -> CampusMarkGroup? in
                guard !Task.isCancelled, let document = PDFDocument(url: file.url), !document.isLocked else { return nil }
                let entries = entries(in: document)
                return entries.isEmpty ? nil : CampusMarkGroup(title: file.title, url: file.url, entries: entries)
            }
        }.value
    }
    static func markdown(title: String, groups: [CampusMarkGroup]) -> String {
        var lines = ["# " + title, ""]
        for group in groups {
            if groups.count > 1 { lines += ["## " + group.title, ""] }
            for entry in group.entries {
                switch entry.kind {
                case .bookmark:
                    lines.append("- 🔖 **Page \(entry.page + 1)**: " + entry.text)
                case .mark(let kind):
                    let text = entry.text.isEmpty ? "(no text)" : entry.text
                    let styled = kind == .strikeOut ? "~~" + text + "~~" : kind == .underline ? "_" + text + "_" : "> " + text
                    lines.append(kind == .highlight ? "- p. \(entry.page + 1)\n  " + styled : "- p. \(entry.page + 1): " + styled)
                }
                if !entry.note.isEmpty { lines.append("  - Note: " + entry.note) }
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
    /// Writes the Markdown export to a temporary file for sharing.
    static func exportFile(title: String, groups: [CampusMarkGroup]) -> URL? {
        let clean = title.components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)).joined(separator: "_")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent((clean.isEmpty ? "Highlights" : clean) + " – Highlights.md")
        do { try Data(markdown(title: title, groups: groups).utf8).write(to: url, options: .atomic); return url }
        catch { return nil }
    }
}

/// Overview of highlights, underlines, strike-throughs, notes and bookmarks
/// for one PDF or a whole course, with Markdown export.
@MainActor struct CampusMarksView: View {
    let title: String
    /// nil while scanning.
    let groups: [CampusMarkGroup]?
    /// Offered on bookmarks when the PDF is open (the reader's own list).
    /// Receives the bookmark and its new name; the list stays open.
    var renameBookmark: ((CampusMarkEntry, String) -> Void)? = nil
    let select: (CampusMarkGroup, CampusMarkEntry) -> Void
    let close: () -> Void
    @State private var export: URL?
    @State private var filter = 0
    @State private var renaming: CampusMarkEntry?
    @State private var newName = ""
    private func beginRename(_ entry: CampusMarkEntry) {
        newName = entry.text.isEmpty ? "Page \(entry.page + 1)" : entry.text
        renaming = entry
    }

    private func visible(_ entries: [CampusMarkEntry]) -> [CampusMarkEntry] {
        entries.filter { entry in
            switch (filter, entry.kind) {
            case (1, .mark): return true
            case (2, .bookmark): return true
            case (3, _): return !entry.note.isEmpty
            case (0, _): return true
            default: return false
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if let groups {
                    Picker("Show", selection: $filter) {
                        Text("All").tag(0); Text("Marks").tag(1); Text("Bookmarks").tag(2); Text("Notes").tag(3)
                    }.pickerStyle(.segmented)
                    if groups.isEmpty {
                        Text("No highlights or bookmarks yet. Select text in a PDF to highlight it, or bookmark a page from the reader.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(groups) { group in
                        let entries = visible(group.entries)
                        if !entries.isEmpty {
                            Section(groups.count > 1 ? group.title : "") {
                                ForEach(entries) { entry in
                                    Button { select(group, entry) } label: {
                                        HStack(alignment: .top, spacing: 10) {
                                            Image(systemName: entry.symbol).foregroundStyle(.orange).frame(width: 22)
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(entry.text.isEmpty ? entry.label : entry.text).lineLimit(4).foregroundStyle(.primary)
                                                if !entry.note.isEmpty {
                                                    Label(entry.note, systemImage: "text.bubble").font(.callout).foregroundStyle(.secondary)
                                                }
                                                Text("Page \(entry.page + 1) · " + entry.label).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }.contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                    .contextMenu {
                                        if case .bookmark = entry.kind, renameBookmark != nil {
                                            Button { beginRename(entry) } label: { Label("Rename bookmark…", systemImage: "pencil") }
                                        }
                                    }
                                    .swipeActions(edge: .trailing) {
                                        if case .bookmark = entry.kind, renameBookmark != nil {
                                            Button { beginRename(entry) } label: { Label("Rename", systemImage: "pencil") }.tint(.orange)
                                        }
                                    }
                                }
                            }
                        }
                    }
                } else {
                    HStack { ProgressView(); Text("Collecting highlights…").foregroundStyle(.secondary) }
                }
            }
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .alert("Bookmark name", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Save") {
                    if let entry = renaming { renameBookmark?(entry, newName) }
                    renaming = nil
                }
                Button("Cancel", role: .cancel) { renaming = nil }
            } message: { Text("The name is saved in the PDF.") }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done", action: close) }
                ToolbarItem(placement: .primaryAction) {
                    if let export {
                        ShareLink(item: export) { Label("Export as Markdown", systemImage: "square.and.arrow.up") }
                    }
                }
            }
            .task(id: groups?.count ?? -1) {
                if let groups, !groups.isEmpty { export = CampusStudyScan.exportFile(title: title, groups: groups) }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
    }
}

// MARK: - Search across all materials

struct CampusSearchSource: Sendable {
    let title: String
    let place: String
    let url: URL
}

struct CampusSearchHit: Identifiable, Sendable {
    let id = UUID()
    let source: CampusSearchSource
    let page: Int?          // 0-based for PDFs
    let snippet: String
}

enum CampusSearch {
    static let perFile = 5
    /// Finds `query` in PDFs and text files. Stops early when cancelled.
    static func run(_ query: String, in sources: [CampusSearchSource], found: @escaping @MainActor ([CampusSearchHit]) -> Void) async {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard needle.count >= 2 else { return }
        for source in sources {
            if Task.isCancelled { return }
            let hits = await Task.detached(priority: .userInitiated) { search(needle, in: source) }.value
            if !hits.isEmpty && !Task.isCancelled { await found(hits) }
        }
    }
    private static func search(_ needle: String, in source: CampusSearchSource) -> [CampusSearchHit] {
        var hits: [CampusSearchHit] = []
        if source.title.localizedCaseInsensitiveContains(needle) {
            hits.append(CampusSearchHit(source: source, page: nil, snippet: "Name matches"))
        }
        let ext = source.url.pathExtension.lowercased()
        if ext == "pdf" {
            guard let document = PDFDocument(url: source.url), !document.isLocked else { return hits }
            for match in document.findString(needle, withOptions: [.caseInsensitive, .diacriticInsensitive]).prefix(perFile) {
                guard let page = match.pages.first else { continue }
                let line = match.copy() as? PDFSelection ?? match
                line.extendForLineBoundaries()
                let snippet = (line.string ?? needle).replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
                hits.append(CampusSearchHit(source: source, page: document.index(for: page), snippet: String(snippet.prefix(220))))
            }
        } else if CampusTextFile.isText(source.url), let loaded = try? CampusTextFile.load(source.url) {
            let text = loaded.text
            var range = text.startIndex..<text.endIndex
            var count = 0
            while count < perFile, let found = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: range) {
                let start = text.index(found.lowerBound, offsetBy: -60, limitedBy: text.startIndex) ?? text.startIndex
                let end = text.index(found.upperBound, offsetBy: 100, limitedBy: text.endIndex) ?? text.endIndex
                let snippet = text[start..<end].replacingOccurrences(of: "\n", with: " ")
                hits.append(CampusSearchHit(source: source, page: nil, snippet: (start > text.startIndex ? "…" : "") + snippet + (end < text.endIndex ? "…" : "")))
                range = found.upperBound..<text.endIndex
                count += 1
            }
        }
        return hits
    }
}

@MainActor struct CampusSearchAllView: View {
    let sources: [CampusSearchSource]
    let open: (CampusSearchHit) -> Void
    let close: () -> Void
    @State private var query = ""
    @State private var hits: [CampusSearchHit] = []
    @State private var searching = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Search in all your materials", text: $query)
                        .autocorrectionDisabled()
                    Text("\(sources.count) files: downloaded Moodle materials, your own files and external courses.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if searching { HStack { ProgressView(); Text("Searching…").foregroundStyle(.secondary) } }
                if !searching && hits.isEmpty && query.trimmingCharacters(in: .whitespaces).count >= 2 {
                    Text("No matches.").foregroundStyle(.secondary)
                }
                ForEach(groupedTitles, id: \.self) { key in
                    let group = hits.filter { $0.source.url.path == key }
                    if let first = group.first {
                        Section(first.source.title + (first.source.place.isEmpty ? "" : " · " + first.source.place)) {
                            ForEach(group) { hit in
                                Button { open(hit) } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(hit.snippet).lineLimit(3).foregroundStyle(.primary)
                                        if let page = hit.page { Text("Page \(page + 1)").font(.caption).foregroundStyle(.secondary) }
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Search all materials")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done", action: close) } }
            .task(id: query) {
                hits = []
                let value = query
                guard value.trimmingCharacters(in: .whitespaces).count >= 2 else { searching = false; return }
                try? await Task.sleep(nanoseconds: 350_000_000)   // wait until typing pauses
                guard !Task.isCancelled else { return }
                searching = true
                await CampusSearch.run(value, in: sources) { found in hits.append(contentsOf: found) }
                if !Task.isCancelled { searching = false }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 560)
        #endif
    }
    private var groupedTitles: [String] {
        var seen = Set<String>()
        return hits.map(\.source.url.path).filter { seen.insert($0).inserted }
    }
}

// MARK: - Storage

enum CampusStorage {
    /// Total size of a folder or file in bytes (allocated size where available).
    static func size(of url: URL) -> Int64 {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey]
        func bytes(_ file: URL) -> Int64 {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return 0 }
            return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0)
        }
        guard isDirectory.boolValue else { return bytes(url) }
        var total: Int64 = 0
        if let walker = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) {
            for case let file as URL in walker { total += bytes(file) }
        }
        return total
    }
    static func text(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
    static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CampusStream", isDirectory: true)
    }
}

// MARK: - Storage overview

struct CampusStorageEntry: Identifiable {
    let id: String
    let section: String
    let title: String
    let folders: [URL]
    var actionTitle: String? = nil
    var confirm: String? = nil
    var action: (() -> Void)? = nil
}

@MainActor struct CampusStorageView: View {
    let entries: () -> [CampusStorageEntry]
    let note: String
    let close: () -> Void
    @State private var current: [CampusStorageEntry] = []
    @State private var sizes: [String: Int64] = [:]
    @State private var free: Int64?
    @State private var pending: CampusStorageEntry?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    let total = sizes.values.reduce(0, +)
                    LabeledContent("Used by CampusStream", value: sizes.isEmpty ? "…" : CampusStorage.text(total))
                    if let free { LabeledContent("Free on this device", value: CampusStorage.text(free)) }
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
                ForEach(sectionNames, id: \.self) { name in
                    Section(name) {
                        ForEach(current.filter { $0.section == name }) { entry in
                            HStack {
                                Text(entry.title).lineLimit(2)
                                Spacer()
                                Text(sizes[entry.id].map(CampusStorage.text) ?? "…").foregroundStyle(.secondary).monospacedDigit()
                                if let title = entry.actionTitle, entry.action != nil {
                                    Button(title, role: .destructive) { pending = entry }.buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Storage")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done", action: close) } }
            .task { await reload() }
            .alert(pending?.confirm ?? "Free this space?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
                Button(pending?.actionTitle ?? "Remove", role: .destructive) {
                    pending?.action?()
                    pending = nil
                    Task { await reload() }
                }
                Button("Cancel", role: .cancel) { pending = nil }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
    }
    private var sectionNames: [String] {
        var seen = Set<String>()
        return current.map(\.section).filter { seen.insert($0).inserted }
    }
    private func reload() async {
        current = entries()
        let targets = current.map { ($0.id, $0.folders) }
        let measured = await Task.detached(priority: .utility) { () -> [String: Int64] in
            var result: [String: Int64] = [:]
            for (id, folders) in targets { result[id] = folders.reduce(0) { $0 + CampusStorage.size(of: $1) } }
            return result
        }.value
        sizes = measured
        let home = URL(fileURLWithPath: NSHomeDirectory())
        if let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage { free = capacity }
    }
}

// MARK: - Gathering materials

/// One readable file of a course, with the version that carries your marks.
struct CampusStudyItem {
    let title: String
    let place: String
    let file: MoodleFile
    let viewed: Bool
    let key: String
}

@MainActor enum CampusStudyMaterials {
    static func isReadable(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "pdf" || CampusTextFile.isText(url)
    }
    /// Downloaded Moodle materials and your own files of one course.
    static func moodle(course: URL, offline: MoodleOfflineLibrary) -> [CampusStudyItem] {
        var items: [CampusStudyItem] = []
        if let saved = offline.course(for: course) {
            for entry in saved.entries where !entry.link.isFolder {
                let viewed = offline.isViewed(entry.url, course: saved.url)
                guard let local = offline.localURL(entry, course: saved),
                      FileManager.default.fileExists(atPath: local.path), isReadable(local) else { continue }
                let file = local.pathExtension.lowercased() == "pdf" ? CampusStudyPDF.preferred(MoodleFile(url: local, source: entry.url)) : MoodleFile(url: local, source: entry.url)
                items.append(CampusStudyItem(title: entry.title, place: entry.section, file: file, viewed: viewed, key: entry.url.absoluteString))
            }
        }
        for link in CampusImportedPDFs.shared.links(course: course) {
            guard let found = CampusImportedPDFs.shared.file(link.url), isReadable(found.url) else { continue }
            let file = found.url.pathExtension.lowercased() == "pdf" ? CampusStudyPDF.preferred(found) : found
            items.append(CampusStudyItem(title: link.title, place: link.section.isEmpty ? "Your files" : link.section, file: file,
                                         viewed: true, key: link.url.absoluteString))
        }
        return items
    }
    /// Everything that can be searched: downloaded courses, your own files and external courses.
    static func all(offline: MoodleOfflineLibrary) -> [(source: CampusSearchSource, file: MoodleFile)] {
        var result: [(source: CampusSearchSource, file: MoodleFile)] = []
        var seen = Set<String>()
        func add(_ title: String, _ place: String, _ file: MoodleFile) {
            guard isReadable(file.url), seen.insert(file.url.standardizedFileURL.path).inserted else { return }
            result.append((CampusSearchSource(title: title, place: place, url: file.url), file))
        }
        for saved in offline.courses {
            for item in moodle(course: saved.url, offline: offline) { add(item.title, saved.title, item.file) }
        }
        for link in CampusImportedPDFs.shared.allLinks() {
            guard let found = CampusImportedPDFs.shared.file(link.url) else { continue }
            add(link.title, link.section.isEmpty ? "Your files" : link.section,
                found.url.pathExtension.lowercased() == "pdf" ? CampusStudyPDF.preferred(found) : found)
        }
        for file in ExternalCourseStudy.files() {
            let base = MoodleFile(url: file.url)
            add(file.title, file.course, file.url.pathExtension.lowercased() == "pdf" ? CampusStudyPDF.preferred(base) : base)
        }
        return result
    }
    static func pdfs(_ items: [CampusStudyItem]) -> [(title: String, url: URL)] {
        items.filter { $0.file.url.pathExtension.lowercased() == "pdf" }.map { ($0.title, $0.file.url) }
    }
    static func storage(offline: MoodleOfflineLibrary, lectures: [URL]) -> [CampusStorageEntry] {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var entries: [CampusStorageEntry] = []
        for saved in offline.courses {
            entries.append(CampusStorageEntry(id: "moodle." + saved.id, section: "Downloaded Moodle courses", title: saved.title,
                                              folders: [offline.storageFolder(saved)], actionTitle: "Remove",
                                              confirm: "Remove the downloaded materials of \(saved.title)? Your own files and annotations stay.",
                                              action: { offline.remove(saved) }))
        }
        for course in ExternalCourseStudy.courses {
            entries.append(CampusStorageEntry(id: "external." + course.id.uuidString, section: "External courses", title: course.title,
                                              folders: [course.folder], actionTitle: "Delete",
                                              confirm: "Delete the external course \(course.title) and its files?",
                                              action: { ExternalCourseStudy.remove(course.id) }))
        }
        let stream = support.appendingPathComponent("CampusStream", isDirectory: true)
        entries.append(CampusStorageEntry(id: "notes", section: "Your work", title: "Annotated PDFs and your own files",
                                          folders: [stream.appendingPathComponent("StudyNotes", isDirectory: true)]))
        entries.append(CampusStorageEntry(id: "small", section: "Your work", title: "Folders, notes, bookmarks and reading progress",
                                          folders: ["PersonalFolders", "LectureTextNotes", "Bookmarks", "ReadingProgress"].map { stream.appendingPathComponent($0, isDirectory: true) }))
        if !lectures.isEmpty {
            entries.append(CampusStorageEntry(id: "lectures", section: "TUM Live", title: "Downloaded lectures (manage in Downloads)", folders: lectures))
        }
        #if os(iOS)
        let usb = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("CampusStreamUSB", isDirectory: true)
        #else
        let usb = stream.appendingPathComponent("CampusStreamUSB", isDirectory: true)
        #endif
        entries.append(CampusStorageEntry(id: "sync", section: "Other", title: "Sync folder (cleaned up automatically)", folders: [usb]))
        #if os(iOS)
        // On iOS the temporary folder belongs to this app alone. The Mac app is
        // not sandboxed, so its temporary folder is shared and never cleared here.
        let temporary = FileManager.default.temporaryDirectory
        entries.append(CampusStorageEntry(id: "temp", section: "Other", title: "Temporary files", folders: [temporary], actionTitle: "Clear",
                                          confirm: "Clear temporary files such as exports and previews?", action: {
            for url in (try? FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil)) ?? [] {
                try? FileManager.default.removeItem(at: url)
            }
        }))
        #endif
        return entries
    }
}

// MARK: - Undo

/// One undoable action at a time, offered in a banner for a few seconds.
@MainActor final class CampusUndo: ObservableObject {
    static let shared = CampusUndo()
    struct Offer: Identifiable {
        let id = UUID()
        let title: String
        let action: () -> Void
        let expire: () -> Void
    }
    @Published private(set) var current: Offer?

    /// `expire` runs when the offer is no longer available (to free space).
    func offer(_ title: String, expire: @escaping () -> Void = {}, undo: @escaping () -> Void) {
        current?.expire()
        let next = Offer(title: title, action: undo, expire: expire)
        current = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.current?.id == next.id else { return }
            self.current = nil
            next.expire()
        }
    }
    func perform() {
        guard let value = current else { return }
        current = nil
        value.action()
    }
    func dismiss() {
        guard let value = current else { return }
        current = nil
        value.expire()
    }
}

struct CampusUndoBanner: ViewModifier {
    @ObservedObject private var undo = CampusUndo.shared
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let offer = undo.current {
                HStack(spacing: 14) {
                    Text(offer.title).font(.subheadline).lineLimit(2)
                    Spacer(minLength: 8)
                    Button("Undo") { undo.perform() }.font(.subheadline.bold())
                    Button { undo.dismiss() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Dismiss")
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
                .padding(.horizontal, 16).padding(.bottom, 18)
                .frame(maxWidth: 520)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .id(offer.id)
            }
        }
        .animation(.easeOut(duration: 0.2), value: undo.current?.id)
    }
}

extension View {
    func campusUndoBanner() -> some View { modifier(CampusUndoBanner()) }
}

// MARK: - Featured and hidden courses

/// Featured courses (shown first, in their own section) and courses hidden in
/// CampusStream, for Moodle and external courses.
///
/// Featured syncs for Moodle courses, and for external courses whose "Sync
/// this course" is on: it travels as a reading-progress record (an on/off
/// value, newest wins) under its own key, so the sync helper and older
/// builds pass it on unchanged. The order of the Featured section and hidden
/// courses stay on each device.
@MainActor final class CampusCourseFlags: ObservableObject {
    static let shared = CampusCourseFlags()
    static let featuredSection = "Featured"
    /// The order courses were featured in on this device.
    @Published private(set) var order: [String]
    @Published private(set) var hidden: Set<String>
    private let featuredKey = "CampusCourseFlags.featured"
    private let hiddenKey = "CampusCourseFlags.hidden"
    private var progressWatch: AnyCancellable?

    private init() {
        order = UserDefaults.standard.stringArray(forKey: featuredKey) ?? []
        hidden = Set(UserDefaults.standard.stringArray(forKey: hiddenKey) ?? [])
        // A featured mark received from another device redraws the lists.
        progressWatch = CampusProgress.shared.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.objectWillChange.send() }
        }
        // Courses featured before the mark synced (or before their sync was
        // switched on) send their mark now.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.shareLocalMarks() }
    }
    /// Sends the featured mark of every course featured on this device that
    /// syncs but has no synced record yet.
    func shareLocalMarks() {
        for key in order {
            guard let record = synced(key), CampusProgress.shared.value(record.id) == nil else { continue }
            CampusProgress.shared.set(record.id, scope: record.scope, viewed: true)
        }
    }
    /// The synced record for a course, nil when it does not sync.
    private func synced(_ key: String) -> (id: String, scope: String)? {
        if key.hasPrefix("moodle:") { return (CampusProgress.key("moodle", "featured|" + key), "moodle") }
        if key.hasPrefix("external:"), let id = UUID(uuidString: String(key.dropFirst("external:".count))),
           ExternalCourseStudy.courses.first(where: { $0.id == id })?.syncs == true {
            return (CampusProgress.key("external", "featured|" + key), "external")
        }
        return nil
    }
    /// Featured courses among `candidates` (and any featured here before),
    /// in the order they were featured; ones featured on another device last.
    func featuredKeys(among candidates: [String]) -> [String] {
        var result = order.filter { isFeatured($0) }
        for key in candidates where !result.contains(key) && isFeatured(key) { result.append(key) }
        return result
    }
    /// The external course a Featured row stands for.
    static func externalCourse(_ url: URL) -> UUID? {
        url.scheme == "campus-external" ? UUID(uuidString: url.lastPathComponent) : nil
    }
    /// "moodle:<course id>" for a Moodle course link, nil for anything else.
    static func key(moodle url: URL) -> String? {
        guard url.path == "/course/view.php",
              let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value,
              let number = Int(id), number > 0 else { return nil }
        return "moodle:\(number)"
    }
    static func key(external id: UUID) -> String { "external:" + id.uuidString }

    func isFeatured(_ key: String?) -> Bool {
        guard let key else { return false }
        if let record = synced(key), let value = CampusProgress.shared.value(record.id) { return value }
        return order.contains(key)
    }
    func isHidden(_ key: String?) -> Bool { key.map(hidden.contains) ?? false }
    func setFeatured(_ key: String, _ on: Bool) {
        order.removeAll { $0 == key }
        if on { order.append(key) }
        UserDefaults.standard.set(order, forKey: featuredKey)
        if let record = synced(key) { CampusProgress.shared.set(record.id, scope: record.scope, viewed: on) }
    }
    func setHidden(_ key: String, _ on: Bool) {
        if on { hidden.insert(key) } else { hidden.remove(key) }
        UserDefaults.standard.set(Array(hidden).sorted(), forKey: hiddenKey)
    }

    /// The Moodle course list with these flags applied. `known` is every
    /// course the app knows (all semesters, downloaded ones), so a featured
    /// course stays on top whichever semester is selected.
    func arrange(_ list: [MoodleLink], known: [MoodleLink], showingHidden: Bool, includeExternal: Bool = true) -> [MoodleLink] {
        func isCourse(_ item: MoodleLink) -> Bool { Self.key(moodle: item.url) != nil }
        var seen = Set<String>()
        func unique(_ items: [MoodleLink]) -> [MoodleLink] {
            items.filter { item in seen.insert(Self.key(moodle: item.url) ?? item.url.absoluteString).inserted }
        }
        if showingHidden {
            return unique(list + known.filter { isHidden(Self.key(moodle: $0.url)) })
        }
        let visible = list.filter { !isHidden(Self.key(moodle: $0.url)) }
        let pool = visible + known.filter { !isHidden(Self.key(moodle: $0.url)) }
        let externals = includeExternal ? ExternalCourseStudy.courses : []
        let candidates = pool.compactMap { Self.key(moodle: $0.url) } + externals.map { Self.key(external: $0.id) }
        let top = featuredKeys(among: candidates).compactMap { key -> MoodleLink? in
            if let course = pool.first(where: { Self.key(moodle: $0.url) == key }) {
                return MoodleLink(title: course.title, url: course.url, section: Self.featuredSection,
                                  hidden: course.hidden, visibilityAction: course.visibilityAction)
            }
            // An external course opens the external course screen.
            if let course = externals.first(where: { Self.key(external: $0.id) == key }),
               let url = URL(string: "campus-external://course/" + course.id.uuidString) {
                return MoodleLink(title: course.title, url: url, section: Self.featuredSection)
            }
            return nil
        }
        let topKeys = Set(top.compactMap { Self.key(moodle: $0.url) })
        return unique(top + visible.filter { !topKeys.contains(Self.key(moodle: $0.url) ?? "") })
    }
}

// MARK: - Material search inside a course screen

/// Full-text results for the search bar of a course, shown in place of the
/// course's material list while you type.
@MainActor struct CampusMaterialSearchResults: View {
    let query: String
    /// Changes when the set of files changes (this course or everything).
    let scope: String
    let sources: () -> [(source: CampusSearchSource, file: MoodleFile)]
    let open: (MoodleFile, Int?) -> Void
    @State private var hits: [CampusSearchHit] = []
    @State private var files: [String: MoodleFile] = [:]
    @State private var searching = false
    @State private var searched = 0

    var body: some View {
        Group {
            Section {
                if query.trimmingCharacters(in: .whitespaces).count < 2 {
                    Text("Type at least two characters to search inside PDFs and text files.").foregroundStyle(.secondary)
                } else if searching {
                    HStack { ProgressView(); Text("Searching \(searched) files…").foregroundStyle(.secondary) }
                } else if hits.isEmpty {
                    Text("No matches in \(searched) files.").foregroundStyle(.secondary)
                }
                Text("Searches files on this device: downloaded Moodle materials, your own files and external courses.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(groupedPaths, id: \.self) { path in
                let group = hits.filter { $0.source.url.path == path }
                if let first = group.first {
                    Section(first.source.title + (first.source.place.isEmpty ? "" : " · " + first.source.place)) {
                        ForEach(group) { hit in
                            Button { open(files[path] ?? MoodleFile(url: hit.source.url), hit.page) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(hit.snippet).lineLimit(3).foregroundStyle(.primary)
                                    if let page = hit.page { Text("Page \(page + 1)").font(.caption).foregroundStyle(.secondary) }
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .task(id: query + "|" + scope) {
            hits = []
            let value = query
            guard value.trimmingCharacters(in: .whitespaces).count >= 2 else { searching = false; return }
            try? await Task.sleep(nanoseconds: 350_000_000)   // wait until typing pauses
            guard !Task.isCancelled else { return }
            let found = sources()
            files = Dictionary(found.map { ($0.source.url.path, $0.file) }, uniquingKeysWith: { a, _ in a })
            searched = found.count
            searching = true
            await CampusSearch.run(value, in: found.map(\.source)) { more in hits.append(contentsOf: more) }
            if !Task.isCancelled { searching = false }
        }
    }
    private var groupedPaths: [String] {
        var seen = Set<String>()
        return hits.map(\.source.url.path).filter { seen.insert($0).inserted }
    }
}

// MARK: - Sample files

enum CampusSampleKind: String, CaseIterable, Identifiable {
    case blankPDF, checkeredPDF, thoughts, note
    var id: String { rawValue }
    var title: String {
        switch self {
        case .blankPDF: return "PDF with a blank page"
        case .checkeredPDF: return "PDF with a checkered page"
        case .thoughts: return "Empty text file “thoughts”"
        case .note: return "Note with checklists and pictures"
        }
    }
    var symbol: String {
        switch self {
        case .blankPDF: return "doc"
        case .checkeredPDF: return "squareshape.split.3x3"
        case .thoughts: return "doc.plaintext"
        case .note: return "note.text"
        }
    }
    /// Writes the sample into a fresh temporary folder and returns the file.
    func make() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CampusSample-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        switch self {
        case .thoughts:
            let url = folder.appendingPathComponent("thoughts.txt")
            try Data().write(to: url)
            return url
        case .note:
            let url = folder.appendingPathComponent("Note.md")
            try Data("# Note\n\n- [ ] \n".utf8).write(to: url)
            return url
        case .blankPDF, .checkeredPDF:
            let url = folder.appendingPathComponent(self == .blankPDF ? "Blank page.pdf" : "Checkered page.pdf")
            try Self.page(checkered: self == .checkeredPDF).write(to: url)
            return url
        }
    }
    /// One A4 page. The creation time is in the PDF's info, so two samples
    /// are separate files rather than duplicates of each other.
    static func page(checkered: Bool) -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 595.28, height: 841.89)
        let info: [CFString: Any] = [kCGPDFContextTitle: checkered ? "Checkered page" : "Blank page",
                                     kCGPDFContextCreator: "CampusStream " + ISO8601DateFormatter().string(from: Date())]
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, info as CFDictionary) else { return Data() }
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(box)
        if checkered {
            let step: CGFloat = 5 * 72 / 25.4   // 5 mm
            context.setStrokeColor(CGColor(red: 0.62, green: 0.74, blue: 0.86, alpha: 0.55))
            context.setLineWidth(0.4)
            var x: CGFloat = 0
            while x <= box.width { context.move(to: CGPoint(x: x, y: 0)); context.addLine(to: CGPoint(x: x, y: box.height)); x += step }
            var y: CGFloat = 0
            while y <= box.height { context.move(to: CGPoint(x: 0, y: y)); context.addLine(to: CGPoint(x: box.width, y: y)); y += step }
            context.strokePath()
        }
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }
}
