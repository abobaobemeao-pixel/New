// Study tools shared by the iOS and macOS apps (this file is identical in both):
// - jumping to a page when a PDF opens (from overviews, search and lecture notes)
// - the page most recently read, for slide-linked lecture timestamps
// - page bookmarks, stored in the PDF's outline under "Bookmarks"
// - collecting highlights, notes and bookmarks for overviews and export
// - search across all of your materials
// - storage sizes

import Foundation
import PDFKit
import SwiftUI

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

/// The PDF page read most recently, so a lecture timestamp can point to the slide.
@MainActor final class CampusReadingPosition {
    static let shared = CampusReadingPosition()
    private(set) var url: URL?
    private(set) var title = ""
    private(set) var page = 0
    private(set) var date = Date.distantPast
    func update(url: URL, page: Int) {
        self.url = url
        title = url.deletingPathExtension().lastPathComponent
        self.page = max(0, page)
        date = Date()
    }
    /// The position if a PDF was read within the last few hours.
    var recent: (url: URL, title: String, page: Int)? {
        guard let url, Date().timeIntervalSince(date) < 4 * 3600, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return (url, title, page)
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
            if let child = root.child(at: index), child.label == folderTitle, child.destination == nil { return child }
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
        guard let page = document.page(at: index), let folder = folder(in: document, create: true) else { return }
        remove(document, page: index)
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
    let select: (CampusMarkGroup, CampusMarkEntry) -> Void
    let close: () -> Void
    @State private var export: URL?
    @State private var filter = 0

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

// MARK: - Exam mode

struct CampusExamMaterial: Identifiable {
    let id: String
    let title: String
    let viewed: Bool
    let file: MoodleFile?
}

/// Exam preparation for one course: exam date countdown, viewed materials,
/// highlights, notes and bookmarks. `lectures` adds a lecture section where
/// TUM Live data is available.
@MainActor struct CampusExamView<Lectures: View>: View {
    let title: String
    let key: String
    let materials: [CampusExamMaterial]
    let pdfs: [(title: String, url: URL)]
    let open: (URL, Int?) -> Void
    let close: () -> Void
    @ViewBuilder let lectures: () -> Lectures
    @State private var examDate: Date?
    @State private var marks: [CampusMarkGroup]?

    private var storageKey: String { "CampusExam.date." + key }
    private var viewedCount: Int { materials.filter(\.viewed).count }

    var body: some View {
        NavigationStack {
            List {
                Section("Exam") {
                    if let date = examDate {
                        DatePicker("Exam date", selection: Binding(get: { date }, set: { examDate = $0; save() }),
                                   displayedComponents: [.date, .hourAndMinute])
                        Text(countdown(to: date)).font(.title3.bold()).foregroundStyle(date < Date() ? Color.secondary : Color.accentColor)
                        Button("Remove exam date", role: .destructive) { examDate = nil; save() }
                    } else {
                        Button { examDate = Calendar.current.date(byAdding: .day, value: 14, to: Date()); save() } label: {
                            Label("Set exam date", systemImage: "calendar.badge.plus")
                        }
                    }
                }
                Section("Materials") {
                    if materials.isEmpty {
                        Text("Download the course (Sync settings) to track which materials you have viewed.").foregroundStyle(.secondary)
                    } else {
                        ProgressView(value: Double(viewedCount), total: Double(max(1, materials.count)))
                        Text("\(viewedCount) of \(materials.count) materials viewed").font(.subheadline)
                    }
                    if let marks {
                        let entries = marks.flatMap(\.entries)
                        let highlights = entries.filter { if case .mark = $0.kind { return true }; return false }.count
                        let bookmarks = entries.filter { if case .bookmark = $0.kind { return true }; return false }.count
                        let notes = entries.filter { !$0.note.isEmpty }.count
                        Text("\(highlights) marks · \(notes) notes · \(bookmarks) bookmarks in \(marks.count) PDFs")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        HStack { ProgressView(); Text("Collecting highlights…").font(.caption).foregroundStyle(.secondary) }
                    }
                }
                lectures()
                let unviewed = materials.filter { !$0.viewed }
                if !unviewed.isEmpty {
                    Section("Not viewed yet (\(unviewed.count))") {
                        ForEach(unviewed.prefix(60)) { item in
                            Button { if let file = item.file { open(file.url, nil) } } label: {
                                HStack {
                                    Image(systemName: "circle").foregroundStyle(.secondary)
                                    Text(item.title).foregroundStyle(item.file == nil ? Color.secondary : Color.primary).lineLimit(2)
                                }
                            }.buttonStyle(.plain).disabled(item.file == nil)
                        }
                    }
                }
                if let marks {
                    let pages = marks.flatMap { group in group.entries.compactMap { entry -> (CampusMarkGroup, CampusMarkEntry)? in
                        if case .bookmark = entry.kind { return (group, entry) }; return nil } }
                    if !pages.isEmpty {
                        Section("Bookmarked pages") {
                            ForEach(Array(pages.enumerated()), id: \.offset) { _, pair in
                                let (group, entry) = pair
                                Button { open(group.url, entry.page) } label: {
                                    Label(group.title + " · p. \(entry.page + 1)", systemImage: "bookmark.fill")
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                    let noted = marks.flatMap { group in group.entries.filter { !$0.note.isEmpty }.map { (group, $0) } }
                    if !noted.isEmpty {
                        Section("Your notes") {
                            ForEach(Array(noted.enumerated()), id: \.offset) { _, pair in
                                let (group, entry) = pair
                                Button { open(group.url, entry.page) } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.note)
                                        Text(group.title + " · p. \(entry.page + 1)").font(.caption).foregroundStyle(.secondary)
                                    }
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Exam mode · " + title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done", action: close) } }
            .task {
                let stored = UserDefaults.standard.double(forKey: storageKey)
                examDate = stored > 0 ? Date(timeIntervalSinceReferenceDate: stored) : nil
                marks = await CampusStudyScan.scan(pdfs)
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 600)
        #endif
    }
    private func save() {
        if let examDate { UserDefaults.standard.set(examDate.timeIntervalSinceReferenceDate, forKey: storageKey) }
        else { UserDefaults.standard.removeObject(forKey: storageKey) }
    }
    private func countdown(to date: Date) -> String {
        let calendar = Calendar.current
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: Date()), to: calendar.startOfDay(for: date)).day ?? 0
        if date < Date() { return "The exam date has passed." }
        if days == 0 { return "The exam is today." }
        return days == 1 ? "1 day left" : "\(days) days left"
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
            .confirmationDialog(pending?.confirm ?? "Free this space?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible) {
                Button(pending?.actionTitle ?? "Remove", role: .destructive) {
                    pending?.action?()
                    pending = nil
                    Task { await reload() }
                }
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
    static func moodle(course: URL, offline: MoodleOfflineLibrary, everything: Bool = false) -> [CampusStudyItem] {
        var items: [CampusStudyItem] = []
        if let saved = offline.course(for: course) {
            for entry in saved.entries where !entry.link.isFolder {
                let viewed = offline.isViewed(entry.url, course: saved.url)
                guard let local = offline.localURL(entry, course: saved),
                      FileManager.default.fileExists(atPath: local.path) else {
                    if everything { items.append(CampusStudyItem(title: entry.title, place: entry.section, file: MoodleFile(url: entry.url), viewed: viewed, key: entry.url.absoluteString)) }
                    continue
                }
                guard everything || isReadable(local) else { continue }
                let file = local.pathExtension.lowercased() == "pdf" ? CampusStudyPDF.preferred(MoodleFile(url: local, source: entry.url)) : MoodleFile(url: local, source: entry.url)
                items.append(CampusStudyItem(title: entry.title, place: entry.section, file: file, viewed: viewed, key: entry.url.absoluteString))
            }
        }
        for link in CampusImportedPDFs.shared.links(course: course) {
            guard let found = CampusImportedPDFs.shared.file(link.url), everything || isReadable(found.url) else { continue }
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
    @Published private(set) var offer: Offer?

    /// `expire` runs when the offer is no longer available (to free space).
    func offer(_ title: String, expire: @escaping () -> Void = {}, undo: @escaping () -> Void) {
        offer?.expire()
        let next = Offer(title: title, action: undo, expire: expire)
        offer = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.offer?.id == next.id else { return }
            self.offer = nil
            next.expire()
        }
    }
    func perform() {
        guard let current = offer else { return }
        offer = nil
        current.action()
    }
    func dismiss() {
        guard let current = offer else { return }
        offer = nil
        current.expire()
    }
}

struct CampusUndoBanner: ViewModifier {
    @ObservedObject private var undo = CampusUndo.shared
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let offer = undo.offer {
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
        .animation(.easeOut(duration: 0.2), value: undo.offer?.id)
    }
}

extension View {
    func campusUndoBanner() -> some View { modifier(CampusUndoBanner()) }
}
