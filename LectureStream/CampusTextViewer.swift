// CampusStream text documents: a native viewer and editor for plain-text
// files (.txt, .md, .csv, code, logs …) on iPhone, iPad and Mac.
//
// Uses UITextView / NSTextView for speed with long files and for the
// system find bar. Files of external courses can be edited; the change is
// saved back into the course and syncs like any other file change. Other
// files (Moodle downloads, imported study files) open read-only.
//
// The file is identical in the iOS and macOS targets.

import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

enum CampusTextFile {
    static let extensions: Set<String> = [
        "txt", "text", "md", "markdown", "csv", "tsv", "log", "json", "xml", "yaml", "yml", "toml", "ini", "cfg", "conf",
        "tex", "bib", "srt", "vtt", "py", "swift", "c", "h", "cc", "cpp", "hpp", "java", "kt", "js", "ts", "jsx", "tsx",
        "html", "htm", "css", "scss", "sh", "zsh", "bash", "rb", "go", "rs", "php", "sql", "r", "m", "mm", "hs", "ml",
        "scala", "lua", "pl", "asm", "s", "vhd", "vhdl", "v", "sv", "make", "cmake", "gradle", "properties", "gitignore"
    ]
    /// Larger files open read-only to keep scrolling smooth.
    static let editLimit = 5_000_000
    static let readLimit = 20_000_000

    static func isText(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if extensions.contains(ext) { return true }
        if ext.isEmpty, ["makefile", "dockerfile", "readme", "license"].contains(url.lastPathComponent.lowercased()) { return true }
        guard let type = UTType(filenameExtension: ext) else { return false }
        return type.conforms(to: .plainText) || type.conforms(to: .sourceCode)
    }

    struct Loaded {
        var text: String
        var encoding: String.Encoding
        var truncated: Bool
        var size: Int
    }

    /// Reads a file, trying UTF-8 first, then UTF-16 (with byte-order mark),
    /// then Windows Latin-1, which decodes any byte sequence.
    static func load(_ url: URL) throws -> Loaded {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: readLimit) ?? Data()
        let truncated = size > data.count
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let text = String(data: data, encoding: .utf16) {
            return Loaded(text: text, encoding: .utf16, truncated: truncated, size: size)
        }
        var body = data
        if body.starts(with: [0xEF, 0xBB, 0xBF]) { body = body.dropFirst(3) }
        if let text = String(data: body, encoding: .utf8) {
            return Loaded(text: text, encoding: .utf8, truncated: truncated, size: size)
        }
        // A cut-off file may end in the middle of a UTF-8 character.
        if truncated, let text = String(data: body.dropLast(3), encoding: .utf8) {
            return Loaded(text: text, encoding: .utf8, truncated: true, size: size)
        }
        let text = String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
        return Loaded(text: text, encoding: .windowsCP1252, truncated: truncated, size: size)
    }

    /// Saves in the file's own encoding when possible, otherwise as UTF-8.
    static func encode(_ text: String, encoding: String.Encoding) -> Data {
        text.data(using: encoding) ?? Data(text.utf8)
    }
}

/// Lets the toolbar reach the native text view (find bar).
#if os(iOS)
typealias CampusPlatformFont = UIFont
enum CampusTextColors {
    static var primary: UIColor { .label }
    static var secondary: UIColor { .secondaryLabel }
    static var accent: UIColor { .tintColor }
}
#else
typealias CampusPlatformFont = NSFont
enum CampusTextColors {
    static var primary: NSColor { .textColor }
    static var secondary: NSColor { .secondaryLabelColor }
    static var accent: NSColor { .controlAccentColor }
}
#endif

// MARK: - Checklists

/// To-do lines in text files. The file keeps Markdown task syntax
/// ("- [ ] item", "- [x] item"), so it stays plain text that any editor,
/// Obsidian or GitHub understands. In the viewer those lines show as ☐ / ☑
/// that you can tap.
enum CampusChecklist {
    static let open: Character = "\u{2610}"     // ☐
    static let done: Character = "\u{2611}"     // ☑
    private static let storedTask = try! NSRegularExpression(pattern: #"^([ \t]*)[-*+] \[([ xX])\]( |$)"#, options: [.anchorsMatchLines])
    private static let shownTask = try! NSRegularExpression(pattern: "^([ \\t]*)([\u{2610}\u{2611}])( |$)", options: [.anchorsMatchLines])

    /// File text → what the viewer shows.
    static func display(_ text: String) -> String {
        guard text.contains("[") else { return text }
        let range = NSRange(text.startIndex..., in: text)
        var result = text
        for match in storedTask.matches(in: text, range: range).reversed() {
            guard let whole = Range(match.range, in: result), let indent = Range(match.range(at: 1), in: text),
                  let mark = Range(match.range(at: 2), in: text) else { continue }
            let box = text[mark] == " " ? open : done
            result.replaceSubrange(whole, with: String(text[indent]) + String(box) + " ")
        }
        return result
    }
    /// What the viewer shows → file text.
    static func storage(_ text: String) -> String {
        guard text.contains(open) || text.contains(done) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        var result = text
        for match in shownTask.matches(in: text, range: range).reversed() {
            guard let whole = Range(match.range, in: result), let indent = Range(match.range(at: 1), in: text),
                  let mark = Range(match.range(at: 2), in: text) else { continue }
            let checked = text[mark].first == done
            result.replaceSubrange(whole, with: String(text[indent]) + (checked ? "- [x] " : "- [ ] "))
        }
        return result
    }
    /// The line around a character offset (UTF-16), without its line break.
    static func lineRange(in text: NSString, at location: Int) -> NSRange {
        let line = text.lineRange(for: NSRange(location: min(location, text.length), length: 0))
        var length = line.length
        while length > 0, let scalar = UnicodeScalar(text.character(at: line.location + length - 1)),
              CharacterSet.newlines.contains(scalar) { length -= 1 }
        return NSRange(location: line.location, length: length)
    }
    /// Where the box of a line is (UTF-16 offset), if the line is a to-do.
    static func boxLocation(in text: NSString, line: NSRange) -> Int? {
        var index = line.location
        while index < line.location + line.length {
            let unit = text.character(at: index)
            if unit == 0x20 || unit == 0x09 { index += 1; continue }
            return (unit == 0x2610 || unit == 0x2611) ? index : nil
        }
        return nil
    }
    /// The edit that turns the given lines into to-dos, or back into plain
    /// lines if they all are to-dos already. Returns the replaced range and
    /// the new text for it.
    static func toggleLines(in text: NSString, selection: NSRange) -> (NSRange, String) {
        let first = lineRange(in: text, at: selection.location)
        let last = lineRange(in: text, at: max(selection.location, selection.location + selection.length - (selection.length > 0 ? 1 : 0)))
        let span = NSRange(location: first.location, length: last.location + last.length - first.location)
        let lines = text.substring(with: span).components(separatedBy: "\n")
        let allTasks = lines.allSatisfy { line in
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            return trimmed.first == open || trimmed.first == done || line.trimmingCharacters(in: .whitespaces).isEmpty
        } && lines.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let changed = lines.map { line -> String in
            let indent = String(line.prefix { $0 == " " || $0 == "\t" })
            var rest = line.dropFirst(indent.count)
            if allTasks {
                if rest.first == open || rest.first == done { rest = rest.dropFirst(); if rest.first == " " { rest = rest.dropFirst() } }
                return indent + rest
            }
            if rest.first == open || rest.first == done { return line }
            if lines.count > 1 && rest.isEmpty { return line }
            return indent + String(open) + " " + rest
        }
        return (span, changed.joined(separator: "\n"))
    }
}

@MainActor final class CampusTextController: ObservableObject {
    /// Called after the text was changed from code (checklist), so the
    /// view's text binding is updated.
    var changed: (() -> Void)?
    /// Whether boxes may be ticked (the file can be saved).
    var canToggle = false

    /// Turns the selected lines into to-dos, or back into plain lines.
    func toggleChecklist() {
        guard let storage = storage, let text = currentText else { return }
        let selection = selectedRange
        let (range, replacement) = CampusChecklist.toggleLines(in: text, selection: selection)
        storage.replaceCharacters(in: range, with: replacement)
        select(NSRange(location: range.location + (replacement as NSString).length, length: 0))
        changed?()
    }
    /// Ticks or unticks the box at a character offset. Returns whether it did.
    @discardableResult
    func toggleBox(near location: Int) -> Bool {
        guard canToggle, let storage = storage, let text = currentText, text.length > 0 else { return false }
        let line = CampusChecklist.lineRange(in: text, at: min(location, text.length))
        guard let box = CampusChecklist.boxLocation(in: text, line: line) else { return false }
        let ticked = text.character(at: box) == 0x2611
        storage.replaceCharacters(in: NSRange(location: box, length: 1), with: String(ticked ? CampusChecklist.open : CampusChecklist.done))
        changed?()
        return true
    }
    /// Return on a to-do line starts the next to-do; on an empty to-do it
    /// ends the list. Returns false when it handled the key itself.
    func handleReturn(at range: NSRange) -> Bool {
        guard let storage = storage, let text = currentText else { return true }
        let line = CampusChecklist.lineRange(in: text, at: range.location)
        guard let box = CampusChecklist.boxLocation(in: text, line: line) else { return true }
        let indent = text.substring(with: NSRange(location: line.location, length: box - line.location))
        var contentStart = box + 1
        if contentStart < line.location + line.length, text.character(at: contentStart) == 0x20 { contentStart += 1 }
        let content = text.substring(with: NSRange(location: contentStart, length: line.location + line.length - contentStart))
        if content.trimmingCharacters(in: .whitespaces).isEmpty {
            storage.replaceCharacters(in: line, with: indent)
            select(NSRange(location: line.location + (indent as NSString).length, length: 0))
        } else {
            let insert = "\n" + indent + String(CampusChecklist.open) + " "
            storage.replaceCharacters(in: range, with: insert)
            select(NSRange(location: range.location + (insert as NSString).length, length: 0))
        }
        changed?()
        return false
    }
    private var styled = false
    /// Strikes through ticked to-dos and tints the boxes (display only).
    /// Skipped while typing in text without to-dos, so long files stay fast.
    func restyle(font: CampusPlatformFont, force: Bool = false) {
        guard let storage = storage else { return }
        let text = storage.string as NSString
        guard text.length < 2_000_000 else { return }
        let hasBoxes = storage.string.contains(CampusChecklist.open) || storage.string.contains(CampusChecklist.done)
        if !force && !hasBoxes && !styled { return }
        styled = hasBoxes
        let all = NSRange(location: 0, length: text.length)
        storage.beginEditing()
        storage.setAttributes([.font: font, .foregroundColor: CampusTextColors.primary], range: all)
        if hasBoxes {
            var location = 0
            while location < text.length {
                let line = CampusChecklist.lineRange(in: text, at: location)
                if let box = CampusChecklist.boxLocation(in: text, line: line) {
                    storage.addAttribute(.foregroundColor, value: CampusTextColors.accent, range: NSRange(location: box, length: 1))
                    if text.character(at: box) == 0x2611 {
                        let rest = NSRange(location: box + 1, length: line.location + line.length - box - 1)
                        if rest.length > 0 {
                            storage.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue,
                                                   .foregroundColor: CampusTextColors.secondary], range: rest)
                        }
                    }
                }
                let next = text.lineRange(for: NSRange(location: line.location, length: 0))
                location = max(next.location + next.length, location + 1)
            }
        }
        storage.endEditing()
    }
    #if os(iOS)
    private var storage: NSTextStorage? { view?.textStorage }
    private var currentText: NSString? { view.map { $0.text as NSString } }
    private var selectedRange: NSRange { view?.selectedRange ?? NSRange(location: 0, length: 0) }
    private func select(_ range: NSRange) { view?.selectedRange = range }
    #else
    private var storage: NSTextStorage? { view?.textStorage }
    private var currentText: NSString? { view.map { $0.string as NSString } }
    private var selectedRange: NSRange { view?.selectedRange() ?? NSRange(location: 0, length: 0) }
    private func select(_ range: NSRange) { view?.setSelectedRange(range) }
    #endif
    #if os(iOS)
    weak var view: UITextView?
    func find() {
        guard let view else { return }
        view.becomeFirstResponder()
        view.findInteraction?.presentFindNavigator(showingReplace: false)
    }
    #else
    weak var view: NSTextView?
    func find() {
        guard let view else { return }
        view.window?.makeFirstResponder(view)
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        view.performTextFinderAction(item)
    }
    #endif
}

@MainActor struct CampusTextDocumentView: View {
    let url: URL
    @StateObject private var controller = CampusTextController()
    @State private var text = ""
    @State private var saved = ""
    @State private var info: CampusTextFile.Loaded?
    @State private var failure: String?
    @State private var editing = false
    @State private var status: String?
    @AppStorage("CampusText.monospaced") private var monospaced = false
    @AppStorage("CampusText.size") private var fontSize = 15.0
    @AppStorage("CampusText.wrap") private var wrap = true
    @State private var saver: ((Data) throws -> Void)?

    private var dirty: Bool { text != saved }
    private var canEdit: Bool {
        guard let info, saver != nil else { return false }
        return !info.truncated && info.size <= CampusTextFile.editLimit
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if let failure {
                VStack(spacing: 12) {
                    Image(systemName: "doc.text").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text(failure).multilineTextAlignment(.center).foregroundStyle(.secondary)
                }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if info == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                CampusNativeTextView(text: $text, editable: editing, monospaced: monospaced, fontSize: fontSize,
                                     wrap: wrap, canToggle: canEdit, controller: controller)
            }
        }
        .task(id: url) { await load() }
        .onDisappear { saveIfNeeded() }
        // A box ticked while reading is saved straight away.
        .onChange(of: text) { _, _ in if !editing { saveIfNeeded() } }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Button { controller.find() } label: { Label("Find", systemImage: "magnifyingglass") }
            Menu {
                Toggle("Monospaced font", isOn: $monospaced)
                Toggle("Wrap long lines", isOn: $wrap)
                Button("Larger text") { fontSize = min(32, fontSize + 1) }
                Button("Smaller text") { fontSize = max(9, fontSize - 1) }
            } label: { Label("Display", systemImage: "textformat.size") }
            Spacer(minLength: 4)
            if let status {
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if canEdit {
                Button {
                    editing = true
                    controller.toggleChecklist()
                } label: { Label("Checklist", systemImage: "checklist") }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                    .help("Turn the selected lines into to-dos (⇧⌘L)")
                if editing {
                    Button(dirty ? "Save" : "Done") { saveIfNeeded(); editing = false }.fontWeight(.semibold)
                } else {
                    Button { editing = true } label: { Label("Edit", systemImage: "pencil") }
                }
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private func describe() -> String? {
        guard let info else { return nil }
        let lines = text.reduce(into: 1) { if $1 == "\n" { $0 += 1 } }
        var parts = [lines == 1 ? "1 line" : "\(lines) lines"]
        if info.encoding != .utf8 { parts.append(info.encoding == .utf16 ? "UTF-16" : "Windows Latin-1") }
        if info.truncated { parts.append("first 20 MB, read-only") }
        else if saver == nil { parts.append("read-only") }
        else if info.size > CampusTextFile.editLimit { parts.append("too large to edit") }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        let url = url
        do {
            let loaded = try await Task.detached(priority: .userInitiated) { try CampusTextFile.load(url) }.value
            info = loaded
            let shown = CampusChecklist.display(loaded.text)
            text = shown
            saved = shown
            saver = ExternalCourseText.saver(for: url) ?? CampusImportedPDFs.shared.textSaver(for: url)
            failure = nil
            status = describe()
        } catch {
            failure = "This text file could not be opened: " + error.localizedDescription
        }
    }

    private func saveIfNeeded() {
        guard dirty, let saver, let info else { return }
        do {
            try saver(CampusTextFile.encode(CampusChecklist.storage(text), encoding: info.encoding))
            saved = text
            status = "Saved · " + (describe() ?? "")
        } catch {
            status = "Not saved: " + error.localizedDescription
        }
    }
}

// MARK: - Native text views

#if os(iOS)
private struct CampusNativeTextView: UIViewRepresentable {
    @Binding var text: String
    let editable: Bool
    let monospaced: Bool
    let fontSize: Double
    let wrap: Bool
    let canToggle: Bool
    let controller: CampusTextController

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, controller: controller) }
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        // Tapping a ☐ / ☑ ticks it, while reading or editing.
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        let coordinator = context.coordinator
        controller.changed = { [weak view, weak coordinator] in
            guard let view, let coordinator else { return }
            coordinator.text.wrappedValue = view.text
            coordinator.restyle(view)
        }
        view.isFindInteractionEnabled = true
        view.alwaysBounceVertical = true
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.textContainerInset = UIEdgeInsets(top: 14, left: 10, bottom: 24, right: 10)
        view.backgroundColor = .systemBackground
        view.text = text
        controller.view = view
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.text = $text
        controller.canToggle = canToggle
        var restyle = false
        if view.text != text { view.text = text; restyle = true }
        view.isEditable = editable
        view.isSelectable = true
        let size = CGFloat(fontSize)
        let font = monospaced ? UIFont.monospacedSystemFont(ofSize: size, weight: .regular) : UIFont.systemFont(ofSize: size)
        if context.coordinator.font != font { context.coordinator.font = font; restyle = true }
        if restyle { context.coordinator.restyle(view, force: true) }
        // UITextView always wraps; without wrapping, long lines scroll horizontally.
        view.textContainer.widthTracksTextView = wrap
        if !wrap { view.textContainer.size = CGSize(width: 100_000, height: CGFloat.greatestFiniteMagnitude) }
        controller.view = view
    }
    @MainActor final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var text: Binding<String>
        var font = UIFont.systemFont(ofSize: 15)
        weak var controller: CampusTextController?
        init(text: Binding<String>, controller: CampusTextController) { self.text = text; self.controller = controller }
        func restyle(_ view: UITextView, force: Bool = false) {
            let selection = view.selectedRange
            controller?.restyle(font: font, force: force)
            view.selectedRange = selection
            view.typingAttributes = [.font: font, .foregroundColor: UIColor.label]
        }
        func textViewDidChange(_ textView: UITextView) {
            text.wrappedValue = textView.text
            restyle(textView)
        }
        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText string: String) -> Bool {
            guard string == "\n", let controller else { return true }
            return controller.handleReturn(at: range)
        }
        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? UITextView, let controller, controller.canToggle else { return }
            let point = gesture.location(in: view)
            guard let position = view.closestPosition(to: point) else { return }
            let text = view.text as NSString
            let offset = view.offset(from: view.beginningOfDocument, to: position)
            let line = CampusChecklist.lineRange(in: text, at: min(offset, text.length))
            guard let box = CampusChecklist.boxLocation(in: text, line: line),
                  let start = view.position(from: view.beginningOfDocument, offset: box),
                  let end = view.position(from: start, offset: 1),
                  let range = view.textRange(from: start, to: end) else { return }
            // Only a tap on (or right next to) the box itself.
            guard view.firstRect(for: range).insetBy(dx: -12, dy: -8).contains(point) else { return }
            controller.toggleBox(near: box)
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
#else
private struct CampusNativeTextView: NSViewRepresentable {
    @Binding var text: String
    let editable: Bool
    let monospaced: Bool
    let fontSize: Double
    let wrap: Bool
    let canToggle: Bool
    let controller: CampusTextController

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, controller: controller) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.delegate = context.coordinator
        // Clicking a ☐ / ☑ ticks it, while reading or editing.
        let click = NSClickGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.clicked(_:)))
        click.delegate = context.coordinator
        view.addGestureRecognizer(click)
        let coordinator = context.coordinator
        controller.changed = { [weak view, weak coordinator] in
            guard let view, let coordinator else { return }
            coordinator.text.wrappedValue = view.string
            coordinator.restyle(view)
        }
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.textContainerInset = NSSize(width: 10, height: 14)
        view.string = text
        controller.view = view
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        controller.canToggle = canToggle
        var restyle = false
        if view.string != text { view.string = text; restyle = true }
        view.isEditable = editable
        view.isSelectable = true
        let size = CGFloat(fontSize)
        let font = monospaced ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular) : NSFont.systemFont(ofSize: size)
        if context.coordinator.font != font { context.coordinator.font = font; restyle = true }
        if restyle { context.coordinator.restyle(view, force: true) }
        if let container = view.textContainer {
            container.widthTracksTextView = wrap
            if !wrap { container.size = NSSize(width: 100_000, height: CGFloat.greatestFiniteMagnitude) }
        }
        view.isHorizontallyResizable = !wrap
        scroll.hasHorizontalScroller = !wrap
        controller.view = view
    }
    @MainActor final class Coordinator: NSObject, NSTextViewDelegate, NSGestureRecognizerDelegate {
        var text: Binding<String>
        var font = NSFont.systemFont(ofSize: 15)
        weak var controller: CampusTextController?
        init(text: Binding<String>, controller: CampusTextController) { self.text = text; self.controller = controller }
        func restyle(_ view: NSTextView, force: Bool = false) {
            let selection = view.selectedRanges
            controller?.restyle(font: font, force: force)
            view.selectedRanges = selection
            view.typingAttributes = [.font: font, .foregroundColor: NSColor.textColor]
        }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
            restyle(view)
        }
        func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString string: String?) -> Bool {
            guard string == "\n", let controller else { return true }
            return controller.handleReturn(at: range)
        }
        @objc func clicked(_ gesture: NSClickGestureRecognizer) {
            guard let view = gesture.view as? NSTextView, let controller, controller.canToggle,
                  let layout = view.layoutManager, let container = view.textContainer else { return }
            let point = gesture.location(in: view)
            let text = view.string as NSString
            let index = view.characterIndexForInsertion(at: point)
            let line = CampusChecklist.lineRange(in: text, at: min(index, text.length))
            guard let box = CampusChecklist.boxLocation(in: text, line: line) else { return }
            let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: box, length: 1), actualCharacterRange: nil)
            var rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            rect.origin.x += view.textContainerOrigin.x
            rect.origin.y += view.textContainerOrigin.y
            // Only a click on (or right next to) the box itself.
            guard rect.insetBy(dx: -10, dy: -6).contains(point) else { return }
            controller.toggleBox(near: box)
        }
        func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldRecognizeSimultaneouslyWith other: NSGestureRecognizer) -> Bool { true }
    }
}
#endif
