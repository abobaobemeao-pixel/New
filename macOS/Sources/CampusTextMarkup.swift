// Highlight, underline and strike-through on selected PDF text, for the
// iOS and macOS readers (this file is identical in both targets).
//
// Marks are standard PDF markup annotations, so GoodNotes, Preview and other
// readers show them too. They appear on the page at once and are then saved
// into the annotated version in the background; the reader stays in reading mode.

import Foundation
import PDFKit
#if os(iOS)
import UIKit
typealias CampusPlatformColor = UIColor
#else
import AppKit
typealias CampusPlatformColor = NSColor
#endif

enum CampusTextMarkupKind: String, Sendable, CaseIterable {
    case highlight, underline, strikeOut
    var subtype: PDFAnnotationSubtype {
        switch self {
        case .highlight: return .highlight
        case .underline: return .underline
        case .strikeOut: return .strikeOut
        }
    }
    var title: String {
        switch self {
        case .highlight: return "Highlight"
        case .underline: return "Underline"
        case .strikeOut: return "Strike through"
        }
    }
    var removeTitle: String {
        switch self {
        case .highlight: return "Remove highlight"
        case .underline: return "Remove underline"
        case .strikeOut: return "Remove strike-through"
        }
    }
    var symbol: String {
        switch self {
        case .highlight: return "highlighter"
        case .underline: return "underline"
        case .strikeOut: return "strikethrough"
        }
    }
    private static func clean(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
    }
    static func of(_ annotation: PDFAnnotation) -> CampusTextMarkupKind? {
        let type = clean(annotation.type ?? "")
        return allCases.first { clean($0.subtype.rawValue) == type }
    }
}

struct CampusMarkerColor: Sendable, Identifiable {
    let name: String
    let red: CGFloat, green: CGFloat, blue: CGFloat
    var id: String { name }
    static let all = [
        CampusMarkerColor(name: "Yellow", red: 1.00, green: 0.86, blue: 0.20),
        CampusMarkerColor(name: "Green", red: 0.45, green: 0.86, blue: 0.40),
        CampusMarkerColor(name: "Blue", red: 0.40, green: 0.70, blue: 1.00),
        CampusMarkerColor(name: "Pink", red: 1.00, green: 0.50, blue: 0.72),
        CampusMarkerColor(name: "Orange", red: 1.00, green: 0.62, blue: 0.22)
    ]
    func platformColor(for kind: CampusTextMarkupKind) -> CampusPlatformColor {
        CampusPlatformColor(red: red, green: green, blue: blue, alpha: kind == .highlight ? 0.5 : 1)
    }
    /// The colour of an existing mark (to put it back on undo).
    static func of(_ annotation: PDFAnnotation) -> CampusMarkerColor {
        var r: CGFloat = 1, g: CGFloat = 0.86, b: CGFloat = 0.2, a: CGFloat = 1
        #if os(macOS)
        if let rgb = annotation.color.usingColorSpace(.deviceRGB) { rgb.getRed(&r, green: &g, blue: &b, alpha: &a) }
        #else
        _ = annotation.color.getRed(&r, green: &g, blue: &b, alpha: &a)
        #endif
        return CampusMarkerColor(name: "Restored", red: r, green: g, blue: b)
    }
}

/// One change to save into the annotated PDF.
struct CampusTextMarkupEdit: Sendable {
    enum Action: Sendable {
        case add(CampusTextMarkupKind, CGRect, CampusMarkerColor)
        case remove(CampusTextMarkupKind, CGRect)
        /// Sets the note shown with a mark (empty removes it).
        case note(CampusTextMarkupKind, CGRect, String)
        case bookmark(String)
        case unbookmark
    }
    let page: Int
    let action: Action

    static func annotation(_ kind: CampusTextMarkupKind, _ rect: CGRect, _ color: CampusMarkerColor) -> PDFAnnotation {
        let annotation = PDFAnnotation(bounds: rect, forType: kind.subtype, withProperties: nil)
        annotation.color = color.platformColor(for: kind)
        return annotation
    }
    static func matches(_ annotation: PDFAnnotation, _ kind: CampusTextMarkupKind, _ rect: CGRect) -> Bool {
        guard CampusTextMarkupKind.of(annotation) == kind else { return false }
        let b = annotation.bounds
        return abs(b.minX - rect.minX) < 1 && abs(b.minY - rect.minY) < 1 && abs(b.width - rect.width) < 1 && abs(b.height - rect.height) < 1
    }
    /// Applies the edits to a copy of the PDF. Runs off the main thread on a
    /// document that nothing else uses.
    static func apply(_ edits: [CampusTextMarkupEdit], source: URL, target: URL) throws {
        guard let document = PDFDocument(url: source), !document.isLocked, document.pageCount > 0 else {
            throw NSError(domain: "CampusStream.Highlight", code: 1, userInfo: [NSLocalizedDescriptionKey: "This PDF could not be opened for highlighting."])
        }
        for edit in edits {
            guard let page = document.page(at: edit.page) else { continue }
            switch edit.action {
            case .add(let kind, let rect, let color):
                page.addAnnotation(annotation(kind, rect, color))
            case .remove(let kind, let rect):
                if let existing = page.annotations.first(where: { matches($0, kind, rect) }) { page.removeAnnotation(existing) }
            case .note(let kind, let rect, let text):
                if let existing = page.annotations.first(where: { matches($0, kind, rect) }) { existing.contents = text.isEmpty ? nil : text }
            case .bookmark(let title):
                CampusBookmarks.add(document, page: edit.page, title: title)
            case .unbookmark:
                CampusBookmarks.remove(document, page: edit.page)
            }
        }
        guard document.write(to: target) else {
            throw NSError(domain: "CampusStream.Highlight", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not save the highlighted PDF."])
        }
    }
}

/// Connects the reader's buttons and the text menu to the PDF view.
@MainActor final class CampusSelectionMarker: ObservableObject {
    @Published private(set) var hasSelection = false
    /// The selected text has highlights, underlines or strike-throughs on it.
    @Published private(set) var selectionHasMarks = false
    @Published var colorName = UserDefaults.standard.string(forKey: "CampusMarker.color") ?? "Yellow" {
        didSet { UserDefaults.standard.set(colorName, forKey: "CampusMarker.color") }
    }
    weak var view: PDFView?
    var onEdits: (([CampusTextMarkupEdit]) -> Void)? {
        // Set during view updates, so publish the change afterwards.
        didSet { if (oldValue == nil) != (onEdits == nil) { DispatchQueue.main.async { [weak self] in self?.selectionChanged() } } }
    }
    var enabled: Bool { onEdits != nil }
    var color: CampusMarkerColor { CampusMarkerColor.all.first { $0.name == colorName } ?? CampusMarkerColor.all[0] }

    // MARK: Undo (⌘Z) and redo (⇧⌘Z)

    private struct Step { let undo: [CampusTextMarkupEdit]; let redo: [CampusTextMarkupEdit] }
    private var undoSteps: [Step] = []
    private var redoSteps: [Step] = []
    private weak var undoDocument: PDFDocument?
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    private func record(_ done: [CampusTextMarkupEdit], inverse: [CampusTextMarkupEdit]) {
        guard !done.isEmpty else { return }
        if undoDocument !== view?.document { undoSteps = []; redoSteps = []; undoDocument = view?.document }
        undoSteps.append(Step(undo: inverse, redo: done))
        if undoSteps.count > 200 { undoSteps.removeFirst() }
        redoSteps.removeAll()
        updateUndoState()
    }
    private func updateUndoState() {
        let same = undoDocument != nil && undoDocument === view?.document
        let u = same && !undoSteps.isEmpty, r = same && !redoSteps.isEmpty
        if u != canUndo { canUndo = u }
        if r != canRedo { canRedo = r }
    }
    func undo() {
        updateUndoState()
        guard canUndo, let onEdits, let step = undoSteps.popLast() else { return }
        applyLocally(step.undo)
        onEdits(step.undo)
        redoSteps.append(step)
        updateUndoState()
    }
    func redo() {
        updateUndoState()
        guard canRedo, let onEdits, let step = redoSteps.popLast() else { return }
        applyLocally(step.redo)
        onEdits(step.redo)
        undoSteps.append(step)
        updateUndoState()
    }
    /// Shows edits on the open document, the same way they are saved.
    private func applyLocally(_ edits: [CampusTextMarkupEdit]) {
        guard let document = view?.document else { return }
        for edit in edits {
            guard let page = document.page(at: edit.page) else { continue }
            switch edit.action {
            case .add(let kind, let rect, let color):
                page.addAnnotation(CampusTextMarkupEdit.annotation(kind, rect, color))
            case .remove(let kind, let rect):
                if let existing = page.annotations.first(where: { CampusTextMarkupEdit.matches($0, kind, rect) }) { page.removeAnnotation(existing) }
            case .note(let kind, let rect, let text):
                if let existing = page.annotations.first(where: { CampusTextMarkupEdit.matches($0, kind, rect) }) { existing.contents = text.isEmpty ? nil : text }
            case .bookmark(let title):
                CampusBookmarks.add(document, page: edit.page, title: title)
            case .unbookmark:
                CampusBookmarks.remove(document, page: edit.page)
            }
        }
        refreshBookmarks()
        selectionChanged()
    }
    /// Edits that put removed marks back, with their colour and note.
    private static func restoring(_ annotation: PDFAnnotation, kind: CampusTextMarkupKind, page: Int) -> [CampusTextMarkupEdit] {
        var edits = [CampusTextMarkupEdit(page: page, action: .add(kind, annotation.bounds, CampusMarkerColor.of(annotation)))]
        if let note = annotation.contents, !note.isEmpty {
            edits.append(CampusTextMarkupEdit(page: page, action: .note(kind, annotation.bounds, note)))
        }
        return edits
    }

    func selectionChanged() {
        let text = view?.currentSelection?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let value = enabled && !text.isEmpty
        if value != hasSelection { hasSelection = value }
        let marked = value && !marksInSelection().isEmpty
        if marked != selectionHasMarks { selectionHasMarks = marked }
    }
    /// Marks that overlap the selected text, line by line.
    func marksInSelection() -> [(PDFAnnotation, PDFPage)] {
        guard let view, let document = view.document, let selection = view.currentSelection else { return [] }
        var found: [(PDFAnnotation, PDFPage)] = []
        var seen = Set<ObjectIdentifier>()
        for line in selection.selectionsByLine() {
            for page in line.pages where page.document === document {
                let rect = line.bounds(for: page)
                guard rect.width > 0.5, rect.height > 0.5 else { continue }
                for annotation in page.annotations where CampusTextMarkupKind.of(annotation) != nil {
                    let overlap = annotation.bounds.intersection(rect)
                    // Ignore marks on neighbouring lines that only touch this one.
                    guard !overlap.isNull, overlap.width > 0.5,
                          overlap.height >= 0.3 * min(rect.height, annotation.bounds.height),
                          seen.insert(ObjectIdentifier(annotation)).inserted else { continue }
                    found.append((annotation, page))
                }
            }
        }
        return found
    }
    /// Removes every highlight, underline and strike-through on the selected text.
    func removeMarksInSelection() {
        guard let onEdits, let view, let document = view.document else { return }
        var edits: [CampusTextMarkupEdit] = []
        var inverse: [CampusTextMarkupEdit] = []
        for (annotation, page) in marksInSelection() {
            guard let kind = CampusTextMarkupKind.of(annotation) else { continue }
            let index = document.index(for: page)
            edits.append(CampusTextMarkupEdit(page: index, action: .remove(kind, annotation.bounds)))
            inverse += Self.restoring(annotation, kind: kind, page: index)
            page.removeAnnotation(annotation)
        }
        view.clearSelection()
        selectionChanged()
        if !edits.isEmpty { record(edits, inverse: inverse); onEdits(edits) }
    }
    /// Marks the selected text line by line, shows it at once and hands the
    /// change over for saving.
    func mark(_ kind: CampusTextMarkupKind) {
        guard let onEdits, let view, let document = view.document, let selection = view.currentSelection else { return }
        let color = color
        var edits: [CampusTextMarkupEdit] = []
        for line in selection.selectionsByLine() {
            for page in line.pages where page.document === document {
                let rect = line.bounds(for: page)
                guard rect.width > 0.5, rect.height > 0.5, rect.width.isFinite, rect.height.isFinite else { continue }
                page.addAnnotation(CampusTextMarkupEdit.annotation(kind, rect, color))
                edits.append(CampusTextMarkupEdit(page: document.index(for: page), action: .add(kind, rect, color)))
            }
        }
        view.clearSelection()
        selectionChanged()
        if !edits.isEmpty {
            record(edits, inverse: edits.reversed().compactMap { edit in
                if case .add(let kind, let rect, _) = edit.action { return CampusTextMarkupEdit(page: edit.page, action: .remove(kind, rect)) }
                return nil
            })
            onEdits(edits)
        }
    }
    /// The topmost mark at a point in view coordinates.
    func mark(at point: CGPoint) -> (PDFAnnotation, PDFPage)? {
        guard let view, let page = view.page(for: point, nearest: false) else { return nil }
        let pagePoint = view.convert(point, to: page)
        guard let mark = page.annotations.reversed().first(where: {
            CampusTextMarkupKind.of($0) != nil && $0.bounds.insetBy(dx: -2, dy: -2).contains(pagePoint)
        }) else { return nil }
        return (mark, page)
    }
    // MARK: Notes, bookmarks and page jumps

    /// The mark whose note is being edited; the reader shows a text field for it.
    struct NoteTarget: Identifiable {
        let id = UUID()
        let annotation: PDFAnnotation
        let page: PDFPage
    }
    @Published var noteTarget: NoteTarget?
    @Published var noteText = ""
    /// Bookmarked pages of the open document (0-based).
    @Published private(set) var bookmarkedPages: Set<Int> = []
    /// A page to show once the document is in the view.
    var pendingPage: Int?

    func beginNote(_ annotation: PDFAnnotation, on page: PDFPage) {
        noteText = annotation.contents ?? ""
        noteTarget = NoteTarget(annotation: annotation, page: page)
    }
    func saveNote() {
        guard let target = noteTarget, let onEdits, let kind = CampusTextMarkupKind.of(target.annotation),
              let document = target.page.document else { noteTarget = nil; return }
        let text = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
        let old = target.annotation.contents ?? ""
        target.annotation.contents = text.isEmpty ? nil : text
        let index = document.index(for: target.page)
        let edit = CampusTextMarkupEdit(page: index, action: .note(kind, target.annotation.bounds, text))
        record([edit], inverse: [CampusTextMarkupEdit(page: index, action: .note(kind, target.annotation.bounds, old))])
        onEdits([edit])
        noteTarget = nil
    }
    func refreshBookmarks() {
        let pages = view?.document.map { Set(CampusBookmarks.list($0).map(\.page)) } ?? []
        if pages != bookmarkedPages { bookmarkedPages = pages }
    }
    func toggleBookmark(page index: Int) {
        guard let onEdits, let document = view?.document, index >= 0, index < document.pageCount else { return }
        if let old = CampusBookmarks.list(document).first(where: { $0.page == index }) {
            CampusBookmarks.remove(document, page: index)
            let edit = CampusTextMarkupEdit(page: index, action: .unbookmark)
            record([edit], inverse: [CampusTextMarkupEdit(page: index, action: .bookmark(old.title))])
            onEdits([edit])
        } else {
            let title = "Page \(index + 1)"
            CampusBookmarks.add(document, page: index, title: title)
            let edit = CampusTextMarkupEdit(page: index, action: .bookmark(title))
            record([edit], inverse: [CampusTextMarkupEdit(page: index, action: .unbookmark)])
            onEdits([edit])
        }
        refreshBookmarks()
    }
    /// Page whose bookmark is being named (shows the name field).
    @Published var bookmarkNamePage: Int?
    @Published var bookmarkName = ""
    func beginBookmarkName(page index: Int) {
        guard onEdits != nil, let document = view?.document, index >= 0, index < document.pageCount else { return }
        bookmarkName = CampusBookmarks.list(document).first { $0.page == index }?.title ?? "Page \(index + 1)"
        bookmarkNamePage = index
    }
    /// Names (or renames) the bookmark of a page directly.
    func renameBookmark(page index: Int, title: String) {
        bookmarkNamePage = index
        bookmarkName = title
        saveBookmarkName()
    }
    /// Adds the bookmark, or renames it, with the name typed.
    func saveBookmarkName() {
        guard let index = bookmarkNamePage, let onEdits, let document = view?.document else { bookmarkNamePage = nil; return }
        let typed = String(bookmarkName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        let title = typed.isEmpty ? "Page \(index + 1)" : typed
        let old = CampusBookmarks.list(document).first { $0.page == index }?.title
        CampusBookmarks.add(document, page: index, title: title)
        let edit = CampusTextMarkupEdit(page: index, action: .bookmark(title))
        record([edit], inverse: [CampusTextMarkupEdit(page: index, action: old.map { CampusTextMarkupEdit.Action.bookmark($0) } ?? CampusTextMarkupEdit.Action.unbookmark)])
        onEdits([edit])
        bookmarkNamePage = nil
        refreshBookmarks()
    }
    func go(toPage index: Int) {
        guard let view, let page = view.document?.page(at: index) else { pendingPage = index; return }
        view.go(to: page)
    }
    /// Called by the PDF view after it shows a document.
    func applyPendingPage() {
        guard let index = pendingPage, let view, let document = view.document, let page = document.page(at: min(index, max(0, document.pageCount - 1))) else { return }
        pendingPage = nil
        // A reader that is still sliding onto the screen has no size yet and
        // PDFKit ignores go(to:), then lays out at page 1. Try again until
        // the page is shown, for up to about a second.
        jump(view, to: page, attempt: 0)
    }
    private func jump(_ view: PDFView, to page: PDFPage, attempt: Int) {
        let delays = [0.0, 0.1, 0.25, 0.45, 0.7, 1.0]
        guard attempt < delays.count else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { [weak self, weak view] in
            guard let self, let view, page.document === view.document else { return }
            if view.bounds.width > 1, view.bounds.height > 1 {
                if view.currentPage === page && attempt > 1 { return }
                view.go(to: page)
            }
            self.jump(view, to: page, attempt: attempt + 1)
        }
    }

    func remove(_ annotation: PDFAnnotation, on page: PDFPage) {
        guard let onEdits, let kind = CampusTextMarkupKind.of(annotation), let document = page.document else { return }
        let rect = annotation.bounds
        let index = document.index(for: page)
        let inverse = Self.restoring(annotation, kind: kind, page: index)
        page.removeAnnotation(annotation)
        let edit = CampusTextMarkupEdit(page: index, action: .remove(kind, rect))
        record([edit], inverse: inverse)
        onEdits([edit])
    }
}
