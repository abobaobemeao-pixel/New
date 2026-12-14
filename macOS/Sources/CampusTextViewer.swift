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
@MainActor final class CampusTextController: ObservableObject {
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
                                     wrap: wrap, controller: controller)
            }
        }
        .task(id: url) { await load() }
        .onDisappear { saveIfNeeded() }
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
            text = loaded.text
            saved = loaded.text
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
            try saver(CampusTextFile.encode(text, encoding: info.encoding))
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
    let controller: CampusTextController

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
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
        if view.text != text { view.text = text }
        view.isEditable = editable
        view.isSelectable = true
        let size = CGFloat(fontSize)
        let font = monospaced ? UIFont.monospacedSystemFont(ofSize: size, weight: .regular) : UIFont.systemFont(ofSize: size)
        if view.font != font { view.font = font }
        // UITextView always wraps; without wrapping, long lines scroll horizontally.
        view.textContainer.widthTracksTextView = wrap
        if !wrap { view.textContainer.size = CGSize(width: 100_000, height: CGFloat.greatestFiniteMagnitude) }
        controller.view = view
    }
    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func textViewDidChange(_ textView: UITextView) { text.wrappedValue = textView.text }
    }
}
#else
private struct CampusNativeTextView: NSViewRepresentable {
    @Binding var text: String
    let editable: Bool
    let monospaced: Bool
    let fontSize: Double
    let wrap: Bool
    let controller: CampusTextController

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.delegate = context.coordinator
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
        if view.string != text { view.string = text }
        view.isEditable = editable
        view.isSelectable = true
        let size = CGFloat(fontSize)
        let font = monospaced ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular) : NSFont.systemFont(ofSize: size)
        if view.font != font { view.font = font }
        if let container = view.textContainer {
            container.widthTracksTextView = wrap
            if !wrap { container.size = NSSize(width: 100_000, height: CGFloat.greatestFiniteMagnitude) }
        }
        view.isHorizontallyResizable = !wrap
        scroll.hasHorizontalScroller = !wrap
        controller.view = view
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
        }
    }
}
#endif
