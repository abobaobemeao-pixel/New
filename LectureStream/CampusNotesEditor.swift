import SwiftUI
import PhotosUI
import PencilKit
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// MARK: - Rich notes stored as Markdown
//
// A note is a plain .md file. The editor shows it like Apple Notes: titles and
// headings in large type, bold and italic text, bullet, numbered and to-do
// lists with round boxes, pictures and Pencil drawings. What is saved is
// ordinary Markdown, readable in Obsidian, GitHub or any text editor:
//
//   # Title / ## Heading / ### Subheading
//   **bold**, *italic*
//   - bullet, 1. numbered, - [ ] to-do, - [x] done
//   ![image](data:image/jpeg;base64,…)            pictures, inside the file
//   ![drawing](data:image/png;base64,…)<!--campus-drawing:…-->   drawings, editable again
//
// Pictures and drawings are kept inside the note, so a note stays one file:
// it syncs, moves, undoes and deletes like any other file.

#if os(iOS)
typealias CampusNoteImage = UIImage
typealias CampusNoteColor = UIColor
#else
typealias CampusNoteImage = NSImage
typealias CampusNoteColor = NSColor
#endif

enum CampusNoteBlock: String, CaseIterable, Identifiable {
    case title, heading, subheading, body
    var id: String { rawValue }
    var label: String {
        switch self {
        case .title: return "Title"
        case .heading: return "Heading"
        case .subheading: return "Subheading"
        case .body: return "Body"
        }
    }
    var prefix: String {
        switch self {
        case .title: return "# "
        case .heading: return "## "
        case .subheading: return "### "
        case .body: return ""
        }
    }
}

/// A to-do box, a picture or a drawing inside the text.
final class CampusNoteAttachment: NSTextAttachment {
    enum Kind {
        case task(done: Bool)
        case picture(data: Data, type: String)                       // "jpeg" or "png"
        case drawing(png: Data, drawing: Data)
    }
    var kind: Kind { didSet { cachedMarkdown = nil; decoded = nil; shownKey = nil } }
    private var decoded: CampusNoteImage?
    private var shownKey: String?
    init(_ kind: Kind) {
        self.kind = kind
        super.init(data: nil, ofType: nil)
        refreshImage(size: 17)
    }
    required init?(coder: NSCoder) { fatalError("Not archived") }

    var isTask: Bool { if case .task = kind { return true }; return false }
    var isDone: Bool { if case .task(let done) = kind { return done }; return false }

    /// The round box (like Notes) or the picture itself.
    func refreshImage(size: CGFloat, maxWidth: CGFloat = 640) {
        // Nothing to redo when the size and look are unchanged.
        let key = isTask ? "t\(isDone)\(size)" : "p\(Int(maxWidth))"
        if key == shownKey, image != nil { return }
        shownKey = key
        switch kind {
        case .task(let done):
            let side = (size * 1.25).rounded()
            image = Self.symbol(done ? "checkmark.circle.fill" : "circle", size: side,
                                color: done ? CampusNoteColor.systemOrange : CampusNoteColor.tertiaryLabelColorCompat)
            bounds = CGRect(x: 0, y: -(side - size) / 2 - size * 0.18, width: side, height: side)
        case .picture(let data, _), .drawing(let data, _):
            // Decoded once, not on every restyle.
            guard let picture = decoded ?? CampusNoteImage(data: data) else { return }
            decoded = picture
            if image !== picture { image = picture }
            let width = min(picture.size.width, maxWidth)
            let scale = picture.size.width > 0 ? width / picture.size.width : 1
            bounds = CGRect(x: 0, y: 0, width: width, height: picture.size.height * scale)
        }
    }
    private static func symbol(_ name: String, size: CGFloat, color: CampusNoteColor) -> CampusNoteImage? {
        #if os(iOS)
        let configuration = UIImage.SymbolConfiguration(pointSize: size, weight: .regular)
        return UIImage(systemName: name, withConfiguration: configuration)?.withTintColor(color, renderingMode: .alwaysOriginal)
        #else
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        #endif
    }
    private var cachedMarkdown: String?
    /// What the attachment is in the Markdown file (pictures are encoded once).
    var markdown: String {
        if case .task = kind { return taskMarkdown }
        if let cachedMarkdown { return cachedMarkdown }
        let value = encodedMarkdown
        cachedMarkdown = value
        return value
    }
    private var taskMarkdown: String { isDone ? "- [x]" : "- [ ]" }
    private var encodedMarkdown: String {
        switch kind {
        case .task(let done): return done ? "- [x]" : "- [ ]"
        case .picture(let data, let type):
            return "![image](data:image/\(type);base64,\(data.base64EncodedString()))"
        case .drawing(let png, let drawing):
            return "![drawing](data:image/png;base64,\(png.base64EncodedString()))<!--campus-drawing:\(drawing.base64EncodedString())-->"
        }
    }
}

extension CampusNoteColor {
    static var tertiaryLabelColorCompat: CampusNoteColor {
        #if os(iOS)
        return .tertiaryLabel
        #else
        return .tertiaryLabelColor
        #endif
    }
    static var primaryTextCompat: CampusNoteColor {
        #if os(iOS)
        return .label
        #else
        return .textColor
        #endif
    }
    static var secondaryTextCompat: CampusNoteColor {
        #if os(iOS)
        return .secondaryLabel
        #else
        return .secondaryLabelColor
        #endif
    }
}

enum CampusNoteFormat {
    static func isNote(_ url: URL) -> Bool { ["md", "markdown"].contains(url.pathExtension.lowercased()) }
    static let bullet = "\u{2022}"       // shown for "- " list items
    static let maxPictureSide: CGFloat = 1600

    private static let taskLine = try! NSRegularExpression(pattern: #"^([ \t]*)[-*+] \[([ xX])\]"#, options: [.anchorsMatchLines])
    private static let bulletLine = try! NSRegularExpression(pattern: #"^([ \t]*)[-*+] (?!\[[ xX]\])"#, options: [.anchorsMatchLines])
    private static let picture = try! NSRegularExpression(
        pattern: #"!\[[^\]\n]*\]\(data:image/(png|jpeg|jpg);base64,([A-Za-z0-9+/=]+)\)(<!--campus-drawing:([A-Za-z0-9+/=]+)-->)?"#)

    // MARK: Markdown → what the editor shows

    static func attributed(from markdown: String, fontSize: CGFloat) -> NSMutableAttributedString {
        let result = NSMutableAttributedString(string: markdown)
        // Pictures and drawings first (they can sit anywhere on a line).
        for match in picture.matches(in: result.string, range: NSRange(location: 0, length: (result.string as NSString).length)).reversed() {
            let text = result.string as NSString
            guard let data = Data(base64Encoded: text.substring(with: match.range(at: 2))) else { continue }
            let type = text.substring(with: match.range(at: 1)) == "png" ? "png" : "jpeg"
            let kind: CampusNoteAttachment.Kind
            if match.range(at: 4).location != NSNotFound, let drawing = Data(base64Encoded: text.substring(with: match.range(at: 4))) {
                kind = .drawing(png: data, drawing: drawing)
            } else {
                kind = .picture(data: data, type: type)
            }
            result.replaceCharacters(in: match.range, with: NSAttributedString(attachment: CampusNoteAttachment(kind)))
        }
        for match in taskLine.matches(in: result.string, range: NSRange(location: 0, length: (result.string as NSString).length)).reversed() {
            let text = result.string as NSString
            let done = text.substring(with: match.range(at: 2)) != " "
            let indent = text.substring(with: match.range(at: 1))
            let replacement = NSMutableAttributedString(string: indent)
            replacement.append(NSAttributedString(attachment: CampusNoteAttachment(.task(done: done))))
            result.replaceCharacters(in: match.range, with: replacement)
        }
        for match in bulletLine.matches(in: result.string, range: NSRange(location: 0, length: (result.string as NSString).length)).reversed() {
            let text = result.string as NSString
            result.replaceCharacters(in: match.range, with: text.substring(with: match.range(at: 1)) + bullet + " ")
        }
        restyle(result, fontSize: fontSize, width: 640)
        return result
    }

    // MARK: What the editor shows → Markdown

    static func markdown(from text: NSAttributedString) -> String {
        let string = text.string as NSString
        var output = ""
        output.reserveCapacity(string.length)
        var location = 0
        while location < string.length {
            let line = string.lineRange(for: NSRange(location: location, length: 0))
            location = line.location + line.length
            var cursor = line.location
            // "• " at the start of a line is a "- " list item in the file.
            var indent = line.location
            while indent < line.location + line.length, [0x20, 0x09].contains(string.character(at: indent)) { indent += 1 }
            if indent + 1 < line.location + line.length, string.character(at: indent) == 0x2022, string.character(at: indent + 1) == 0x20 {
                output += string.substring(with: NSRange(location: line.location, length: indent - line.location)) + "-"
                cursor = indent + 1
            }
            text.enumerateAttribute(.attachment, in: NSRange(location: cursor, length: line.location + line.length - cursor)) { value, range, _ in
                guard value != nil else { return }
                output += string.substring(with: NSRange(location: cursor, length: range.location - cursor))
                // Anything that is not a note attachment cannot be written and is left out.
                if let attachment = value as? CampusNoteAttachment {
                    for _ in 0..<range.length { output += attachment.markdown }
                }
                cursor = range.location + range.length
            }
            output += string.substring(with: NSRange(location: cursor, length: line.location + line.length - cursor))
        }
        return output
    }

    /// A picture pasted or dropped in from another app becomes a note picture.
    private static func adopt(_ foreign: NSTextAttachment) -> CampusNoteAttachment? {
        var data = foreign.contents ?? foreign.fileWrapper?.regularFileContents
        #if os(iOS)
        if data == nil { data = foreign.image?.pngData() }
        #else
        if data == nil { data = foreign.image?.tiffRepresentation }
        #endif
        guard let data, let jpeg = CampusNoteController.pictureData(from: data) else { return nil }
        return CampusNoteAttachment(.picture(data: jpeg, type: "jpeg"))
    }

    // MARK: Look

    private static let headingLine = try! NSRegularExpression(pattern: #"^(#{1,3}) (.*)$"#, options: [.anchorsMatchLines])
    private static let boldRun = try! NSRegularExpression(pattern: #"(\*\*|__)(?=\S)(.+?)(?<=\S)\1"#)
    private static let italicRun = try! NSRegularExpression(pattern: #"(?<![*_\w])([*_])(?=\S)([^*_\n]+?)(?<=\S)\1(?![*_\w])"#)
    private static let numberLine = try! NSRegularExpression(pattern: #"^([ \t]*)(\d{1,3}[.)]) "#, options: [.anchorsMatchLines])

    static func font(size: CGFloat, bold: Bool = false, italic: Bool = false, weight: CampusFontWeight = .regular) -> CampusPlatformFont {
        #if os(iOS)
        var font = UIFont.systemFont(ofSize: size, weight: bold ? .bold : weight.ui)
        var traits: UIFontDescriptor.SymbolicTraits = []
        if italic { traits.insert(.traitItalic) }
        if bold { traits.insert(.traitBold) }
        if !traits.isEmpty, let descriptor = font.fontDescriptor.withSymbolicTraits(traits) { font = UIFont(descriptor: descriptor, size: size) }
        return font
        #else
        var font = NSFont.systemFont(ofSize: size, weight: bold ? .bold : weight.ns)
        if italic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        return font
        #endif
    }

    /// Fonts, colours and spacing for the whole note. Changes no characters;
    /// pictures and boxes are kept and resized to `width`.
    static func restyle(_ text: NSMutableAttributedString, fontSize: CGFloat, width: CGFloat) {
        let string = text.string as NSString
        let all = NSRange(location: 0, length: string.length)
        guard all.length > 0 else { return }
        var attachments: [(NSRange, CampusNoteAttachment)] = []
        text.enumerateAttribute(.attachment, in: all) { value, range, _ in
            if let attachment = value as? CampusNoteAttachment { attachments.append((range, attachment)) }
            else if let foreign = value as? NSTextAttachment, let converted = adopt(foreign) {
                attachments.append((range, converted))
            }
        }
        let secondary = CampusNoteColor.secondaryTextCompat
        let marker = CampusNoteColor.tertiaryLabelColorCompat
        text.beginEditing()
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = fontSize * 0.35
        paragraph.lineSpacing = 2
        text.setAttributes([.font: font(size: fontSize), .foregroundColor: CampusNoteColor.primaryTextCompat, .paragraphStyle: paragraph], range: all)
        for (range, attachment) in attachments {
            attachment.refreshImage(size: fontSize, maxWidth: max(120, width - 40))
            text.addAttribute(.attachment, value: attachment, range: range)
        }
        var location = 0
        while location < string.length {
            let line = string.lineRange(for: NSRange(location: location, length: 0))
            location = line.location + line.length
            var content = line
            while content.length > 0, let scalar = UnicodeScalar(string.character(at: content.location + content.length - 1)),
                  CharacterSet.newlines.contains(scalar) { content.length -= 1 }
            let lineText = string.substring(with: content) as NSString
            let local = NSRange(location: 0, length: lineText.length)
            // Headings: the "#" marks stay but fade; the words get big.
            if let heading = headingLine.firstMatch(in: lineText as String, range: local) {
                let level = heading.range(at: 1).length
                let size = level == 1 ? fontSize * 1.75 : level == 2 ? fontSize * 1.38 : fontSize * 1.15
                text.addAttribute(.font, value: font(size: size, bold: level < 3, weight: .semibold), range: content)
                text.addAttributes([.foregroundColor: marker, .font: font(size: fontSize * 0.8)],
                                   range: NSRange(location: content.location, length: level + 1))
                continue
            }
            // Lists: more room between items, wrapped lines line up with the text.
            var first = 0
            while first < lineText.length, [0x20, 0x09].contains(lineText.character(at: first)) { first += 1 }
            let startsWithBox = first < lineText.length && lineText.character(at: first) == 0xFFFC
                && attachments.contains { $0.0.location == content.location + first && $0.1.isTask }
            let isBullet = lineText.length >= first + 2 && lineText.substring(with: NSRange(location: first, length: 2)) == bullet + " "
            let isNumber = numberLine.firstMatch(in: lineText as String, range: local) != nil
            if startsWithBox || isBullet || isNumber {
                let list = NSMutableParagraphStyle()
                list.paragraphSpacing = fontSize * 0.5
                list.lineSpacing = 2
                list.headIndent = fontSize * 1.7
                text.addAttribute(.paragraphStyle, value: list, range: line)
            }
            if startsWithBox, let box = attachments.first(where: { $0.0.location == content.location + first })?.1, box.isDone {
                let rest = NSRange(location: content.location + first + 1, length: content.length - first - 1)
                if rest.length > 0 {
                    text.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: secondary], range: rest)
                }
            }
            // **bold** and *italic*: the stars fade, the words change.
            for match in boldRun.matches(in: lineText as String, range: local) {
                let inner = match.range(at: 2)
                text.addAttribute(.font, value: font(size: fontSize, bold: true), range: NSRange(location: content.location + inner.location, length: inner.length))
                let mark = match.range(at: 1).length
                text.addAttribute(.foregroundColor, value: marker, range: NSRange(location: content.location + match.range.location, length: mark))
                text.addAttribute(.foregroundColor, value: marker, range: NSRange(location: content.location + match.range.location + match.range.length - mark, length: mark))
            }
            for match in italicRun.matches(in: lineText as String, range: local) {
                let inner = match.range(at: 2)
                let target = NSRange(location: content.location + inner.location, length: inner.length)
                let current = text.attribute(.font, at: target.location, effectiveRange: nil) as? CampusPlatformFont
                #if os(iOS)
                let bold = current?.fontDescriptor.symbolicTraits.contains(.traitBold) ?? false
                #else
                let bold = current?.fontDescriptor.symbolicTraits.contains(.bold) ?? false
                #endif
                text.addAttribute(.font, value: font(size: fontSize, bold: bold, italic: true), range: target)
                text.addAttribute(.foregroundColor, value: marker, range: NSRange(location: content.location + match.range.location, length: 1))
                text.addAttribute(.foregroundColor, value: marker, range: NSRange(location: content.location + match.range.location + match.range.length - 1, length: 1))
            }
        }
        text.endEditing()
    }
}

enum CampusFontWeight {
    case regular, semibold, bold
    #if os(iOS)
    var ui: UIFont.Weight { self == .bold ? .bold : self == .semibold ? .semibold : .regular }
    #else
    var ns: NSFont.Weight { self == .bold ? .bold : self == .semibold ? .semibold : .regular }
    #endif
}

// MARK: - Editing actions

@MainActor final class CampusNoteController: ObservableObject {
    #if os(iOS)
    weak var view: UITextView?
    private var storage: NSTextStorage? { view?.textStorage }
    var selectedRange: NSRange {
        get { view?.selectedRange ?? NSRange(location: 0, length: 0) }
        set { view?.selectedRange = newValue }
    }
    #else
    weak var view: NSTextView?
    private var storage: NSTextStorage? { view?.textStorage }
    var selectedRange: NSRange {
        get { view?.selectedRange() ?? NSRange(location: 0, length: 0) }
        set { view?.setSelectedRange(newValue) }
    }
    #endif
    var fontSize: CGFloat = 17
    var width: CGFloat = 640
    /// Whether boxes may be ticked and the note changed.
    var canEdit = false
    /// Receives the Markdown after every change.
    var changed: ((String) -> Void)?
    /// A drawing to make or change (iPhone/iPad).
    @Published var drawing: CampusNoteDrawingRequest?

    func restyle() {
        guard let storage else { return }
        #if os(iOS)
        if view?.markedTextRange != nil { return }
        #else
        if view?.hasMarkedText() == true { return }
        #endif
        let selection = selectedRange
        CampusNoteFormat.restyle(storage, fontSize: fontSize, width: width)
        if selection.location + selection.length <= storage.length { selectedRange = selection }
        resetTyping()
    }
    func resetTyping() {
        let attributes: [NSAttributedString.Key: Any] = [.font: CampusNoteFormat.font(size: fontSize),
                                                         .foregroundColor: CampusNoteColor.primaryTextCompat]
        #if os(iOS)
        view?.typingAttributes = attributes
        #else
        view?.typingAttributes = attributes
        #endif
    }
    func publish() {
        guard let storage else { return }
        changed?(CampusNoteFormat.markdown(from: storage))
    }
    /// Changes the text so that Undo keeps working where it can.
    private func replace(in range: NSRange, with value: NSAttributedString) {
        guard let storage else { return }
        #if os(macOS)
        if let view, view.isEditable, view.shouldChangeText(in: range, replacementString: value.string) {
            storage.replaceCharacters(in: range, with: value)
            view.didChangeText()
            return
        }
        #endif
        storage.replaceCharacters(in: range, with: value)
        undoIsStale = true
    }
    private func replace(in range: NSRange, with value: String) {
        replace(in: range, with: NSAttributedString(string: value))
    }
    private var undoIsStale = false

    private func finish(select range: NSRange? = nil) {
        if undoIsStale {
            // Undo steps recorded before a direct change would point at the wrong text.
            view?.undoManager?.removeAllActions()
            undoIsStale = false
        }
        restyle()
        if let range { selectedRange = range }
        publish()
    }

    // Lines touched by the selection (without their line breaks).
    private func selectedLines() -> [NSRange] {
        guard let storage else { return [] }
        let text = storage.string as NSString
        let selection = selectedRange
        var lines: [NSRange] = []
        var location = text.lineRange(for: NSRange(location: min(selection.location, text.length), length: 0)).location
        let end = selection.location + max(selection.length - 1, 0)
        repeat {
            let line = CampusChecklist.lineRange(in: text, at: location)
            lines.append(line)
            let full = text.lineRange(for: NSRange(location: line.location, length: 0))
            location = full.location + full.length
        } while location <= end && location < text.length
        return lines
    }
    private func indent(of line: NSRange, in text: NSString) -> Int {
        var index = line.location
        while index < line.location + line.length, [0x20, 0x09].contains(text.character(at: index)) { index += 1 }
        return index
    }
    private enum Marker { case none, bullet, number, task }
    /// What list marker a line starts with, and how many characters it takes.
    private func marker(of line: NSRange) -> (Marker, NSRange) {
        guard let storage else { return (.none, NSRange(location: line.location, length: 0)) }
        let text = storage.string as NSString
        let start = indent(of: line, in: text)
        let rest = NSRange(location: start, length: line.location + line.length - start)
        if rest.length > 0, text.character(at: start) == 0xFFFC,
           (storage.attribute(.attachment, at: start, effectiveRange: nil) as? CampusNoteAttachment)?.isTask == true {
            let length = rest.length > 1 && text.character(at: start + 1) == 0x20 ? 2 : 1
            return (.task, NSRange(location: start, length: length))
        }
        if rest.length >= 2, text.character(at: start) == 0x2022, text.character(at: start + 1) == 0x20 {
            return (.bullet, NSRange(location: start, length: 2))
        }
        let words = text.substring(with: rest) as NSString
        if let match = try? NSRegularExpression(pattern: #"^\d{1,3}[.)] "#).firstMatch(in: words as String, range: NSRange(location: 0, length: words.length)) {
            return (.number, NSRange(location: start, length: match.range.length))
        }
        return (.none, NSRange(location: start, length: 0))
    }

    func setBlock(_ block: CampusNoteBlock) {
        guard canEdit, let storage else { return }
        let text = storage.string as NSString
        for line in selectedLines().reversed() {
            let words = text.substring(with: line) as NSString
            var existing = 0
            if let match = try? NSRegularExpression(pattern: "^#{1,3} ").firstMatch(in: words as String, range: NSRange(location: 0, length: words.length)) {
                existing = match.range.length
            }
            replace(in: NSRange(location: line.location, length: existing), with: block.prefix)
        }
        finish()
    }
    /// Wraps the selection in ** or * (or unwraps it).
    func toggleWrap(_ mark: String) {
        guard canEdit, let storage else { return }
        let text = storage.string as NSString
        let selection = selectedRange
        let length = (mark as NSString).length
        if selection.location >= length, selection.location + selection.length + length <= text.length,
           text.substring(with: NSRange(location: selection.location - length, length: length)) == mark,
           text.substring(with: NSRange(location: selection.location + selection.length, length: length)) == mark {
            replace(in: NSRange(location: selection.location + selection.length, length: length), with: "")
            replace(in: NSRange(location: selection.location - length, length: length), with: "")
            finish(select: NSRange(location: selection.location - length, length: selection.length))
            return
        }
        replace(in: NSRange(location: selection.location + selection.length, length: 0), with: mark)
        replace(in: NSRange(location: selection.location, length: 0), with: mark)
        finish(select: NSRange(location: selection.location + length, length: selection.length))
    }
    private func toggleList(_ wanted: Marker) {
        guard canEdit, let storage else { return }
        let lines = selectedLines()
        let text = storage.string as NSString
        let filled = lines.filter { text.substring(with: $0).trimmingCharacters(in: .whitespaces).isEmpty == false }
        let allWanted = !filled.isEmpty && filled.allSatisfy { marker(of: $0).0 == wanted }
        var number = lines.count
        for line in lines.reversed() {
            let (kind, range) = marker(of: line)
            if allWanted {
                if kind == wanted { replace(in: range, with: "") }
            } else {
                if lines.count > 1 && text.substring(with: line).trimmingCharacters(in: .whitespaces).isEmpty { number -= 1; continue }
                let replacement: NSAttributedString
                switch wanted {
                case .bullet: replacement = NSAttributedString(string: CampusNoteFormat.bullet + " ")
                case .number: replacement = NSAttributedString(string: "\(number). ")
                case .task:
                    let box = NSMutableAttributedString(attachment: CampusNoteAttachment(.task(done: false)))
                    box.append(NSAttributedString(string: " "))
                    replacement = box
                case .none: replacement = NSAttributedString(string: "")
                }
                replace(in: range, with: replacement)
                number -= 1
            }
        }
        let end = (lines.last.map { CampusChecklist.lineRange(in: storage.string as NSString, at: $0.location) })
        finish(select: end.map { NSRange(location: $0.location + $0.length, length: 0) })
    }
    func toggleBullets() { toggleList(.bullet) }
    func toggleNumbers() { toggleList(.number) }
    func toggleChecklist() { toggleList(.task) }

    /// Ticks or unticks the box at a character offset.
    @discardableResult
    func toggleTask(at index: Int) -> Bool {
        guard canEdit, let storage, index < storage.length,
              let box = storage.attribute(.attachment, at: index, effectiveRange: nil) as? CampusNoteAttachment, box.isTask else { return false }
        box.kind = .task(done: !box.isDone)
        storage.edited(.editedAttributes, range: NSRange(location: index, length: 1), changeInLength: 0)
        finish()
        return true
    }
    /// Whether Return at this spot is on a list item (and so handled by `handleReturn`).
    func continuesList(at range: NSRange) -> Bool {
        guard let storage else { return false }
        let line = CampusChecklist.lineRange(in: storage.string as NSString, at: range.location)
        let (kind, markerRange) = marker(of: line)
        return kind != .none && range.location >= markerRange.location + markerRange.length
    }
    /// Return continues a list; on an empty item it ends the list.
    func handleReturn(at range: NSRange) -> Bool {
        guard let storage else { return true }
        let text = storage.string as NSString
        let line = CampusChecklist.lineRange(in: text, at: range.location)
        let (kind, markerRange) = marker(of: line)
        guard kind != .none, range.location >= markerRange.location + markerRange.length else { return true }
        let content = text.substring(with: NSRange(location: markerRange.location + markerRange.length,
                                                   length: line.location + line.length - markerRange.location - markerRange.length))
        if content.trimmingCharacters(in: .whitespaces).isEmpty {
            replace(in: NSRange(location: markerRange.location, length: line.location + line.length - markerRange.location), with: "")
            finish(select: NSRange(location: markerRange.location, length: 0))
            return false
        }
        let leading = text.substring(with: NSRange(location: line.location, length: markerRange.location - line.location))
        let next = NSMutableAttributedString(string: "\n" + leading)
        switch kind {
        case .bullet: next.append(NSAttributedString(string: CampusNoteFormat.bullet + " "))
        case .number:
            let current = Int(text.substring(with: markerRange).prefix { $0.isNumber }) ?? 0
            next.append(NSAttributedString(string: "\(current + 1). "))
        case .task:
            next.append(NSAttributedString(attachment: CampusNoteAttachment(.task(done: false))))
            next.append(NSAttributedString(string: " "))
        case .none: break
        }
        replace(in: range, with: next)
        finish(select: NSRange(location: range.location + next.length, length: 0))
        return false
    }

    /// Puts a picture or drawing on its own line at the cursor.
    func insert(_ attachment: CampusNoteAttachment) {
        guard canEdit, let storage else { return }
        let selection = selectedRange
        let text = storage.string as NSString
        let piece = NSMutableAttributedString()
        if selection.location > 0, text.character(at: selection.location - 1) != 0x0A { piece.append(NSAttributedString(string: "\n")) }
        piece.append(NSAttributedString(attachment: attachment))
        piece.append(NSAttributedString(string: "\n"))
        replace(in: selection, with: piece)
        finish(select: NSRange(location: selection.location + piece.length, length: 0))
    }
    /// Replaces an edited drawing in place.
    func replace(_ old: CampusNoteAttachment, with kind: CampusNoteAttachment.Kind) {
        guard let storage else { return }
        old.kind = kind
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
            if (value as? CampusNoteAttachment) === old {
                storage.edited(.editedAttributes, range: range, changeInLength: 0)
                stop.pointee = true
            }
        }
        finish()
    }
    /// A tap at a character offset: ticks a box, or opens a drawing.
    func tapped(at index: Int) -> Bool {
        guard let storage, index < storage.length,
              let attachment = storage.attribute(.attachment, at: index, effectiveRange: nil) as? CampusNoteAttachment else { return false }
        if attachment.isTask { return toggleTask(at: index) }
        #if os(iOS)
        if case .drawing = attachment.kind, canEdit { drawing = CampusNoteDrawingRequest(attachment: attachment); return true }
        #endif
        return false
    }

    /// Shrinks a picture to at most 1600 px and stores it as JPEG.
    nonisolated static func pictureData(from data: Data) -> Data? {
        guard let image = CampusNoteImage(data: data) else { return nil }
        let size = image.size
        let scale = min(1, CampusNoteFormat.maxPictureSide / max(size.width, size.height, 1))
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        #if os(iOS)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
        return resized.jpegData(compressionQuality: 0.75)
        #else
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(target.width), pixelsHigh: Int(target.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: CGRect(origin: .zero, size: target))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.75])
        #endif
    }
}

struct CampusNoteDrawingRequest: Identifiable {
    let id = UUID()
    /// The drawing to change, or nil for a new one.
    let attachment: CampusNoteAttachment?
}

// MARK: - Note screen

/// A Markdown note shown like a page in Notes: big titles, round to-do
/// boxes, pictures and drawings. Saved back as plain Markdown.
@MainActor struct CampusNoteDocumentView: View {
    let url: URL
    @StateObject private var controller = CampusNoteController()
    @State private var content: NSMutableAttributedString?
    @State private var markdown = ""
    @State private var saved = ""
    @State private var failure: String?
    @State private var editing = false
    @State private var status: String?
    @State private var saver: ((Data) throws -> Void)?
    @State private var tooLarge = false
    @State private var photo: PhotosPickerItem?
    @State private var choosingPicture = false
    @AppStorage("CampusNote.size") private var fontSize = 17.0

    static let editLimit = 40 * 1024 * 1024
    private var dirty: Bool { markdown != saved }
    private var canEdit: Bool { saver != nil && !tooLarge }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if let failure {
                VStack(spacing: 12) {
                    Image(systemName: "note.text").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text(failure).multilineTextAlignment(.center).foregroundStyle(.secondary)
                }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let content {
                CampusNoteTextView(initial: content, markdown: $markdown, editable: editing && canEdit,
                                   fontSize: CGFloat(fontSize), controller: controller)
                    .id(url)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url) { await load() }
        .onDisappear { saveIfNeeded() }
        .onChange(of: canEdit) { _, value in controller.canEdit = value }
        // A box ticked while reading is saved straight away.
        .onChange(of: markdown) { _, _ in if !editing { saveIfNeeded() } }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) { insertPicture(data) }
                photo = nil
            }
        }
        .fileImporter(isPresented: $choosingPicture, allowedContentTypes: [.image]) { result in
            guard case .success(let picked) = result else { return }
            let access = picked.startAccessingSecurityScopedResource()
            defer { if access { picked.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: picked) { insertPicture(data) }
        }
        #if os(iOS)
        .sheet(item: $controller.drawing) { request in
            CampusNoteDrawingSheet(start: request.attachment.flatMap { attachment -> PKDrawing? in
                if case .drawing(_, let data) = attachment.kind { return try? PKDrawing(data: data) }
                return nil
            }) { drawing in
                guard let png = CampusNoteDrawingSheet.render(drawing) else { return }
                let kind = CampusNoteAttachment.Kind.drawing(png: png, drawing: drawing.dataRepresentation())
                if let old = request.attachment { controller.replace(old, with: kind) }
                else { controller.insert(CampusNoteAttachment(kind)) }
            }
        }
        #endif
    }

    private var controls: some View {
        HStack(spacing: 12) {
            if editing && canEdit {
                Menu {
                    ForEach(CampusNoteBlock.allCases) { block in
                        Button(block.label) { controller.setBlock(block) }
                    }
                } label: { Label("Style", systemImage: "textformat") }
                    .help("Title, heading, subheading or body text")
                Button { controller.toggleWrap("**") } label: { Label("Bold", systemImage: "bold") }
                    .keyboardShortcut("b", modifiers: .command).help("Bold (⌘B)")
                Button { controller.toggleWrap("*") } label: { Label("Italic", systemImage: "italic") }
                    .keyboardShortcut("i", modifiers: .command).help("Italic (⌘I)")
                Menu {
                    Button { controller.toggleBullets() } label: { Label("Bulleted list", systemImage: "list.bullet") }
                    Button { controller.toggleNumbers() } label: { Label("Numbered list", systemImage: "list.number") }
                } label: { Label("Lists", systemImage: "list.bullet") }
            }
            if canEdit {
                Button {
                    editing = true
                    controller.toggleChecklist()
                } label: { Label("Checklist", systemImage: "checklist") }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                    .help("Turn the selected lines into to-dos (⇧⌘L)")
            }
            if editing && canEdit {
                Menu {
                    PhotosPicker(selection: $photo, matching: .images) { Label("Photo library", systemImage: "photo.on.rectangle") }
                    Button { choosingPicture = true } label: { Label("Picture from Files", systemImage: "folder") }
                    #if os(iOS)
                    Button { controller.drawing = CampusNoteDrawingRequest(attachment: nil) } label: {
                        Label("Drawing", systemImage: "pencil.tip.crop.circle")
                    }
                    #endif
                } label: { Label("Insert", systemImage: "photo.badge.plus") }
            }
            Spacer(minLength: 4)
            if let status, !(editing && canEdit) {
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Menu {
                Button("Larger text") { fontSize = min(30, fontSize + 1) }
                Button("Smaller text") { fontSize = max(11, fontSize - 1) }
            } label: { Label("Text size", systemImage: "textformat.size") }
            if canEdit {
                if editing {
                    Button(dirty ? "Save" : "Done") { saveIfNeeded(); editing = false }.fontWeight(.semibold)
                } else {
                    Button { editing = true } label: { Label("Edit", systemImage: "square.and.pencil") }
                }
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private func insertPicture(_ data: Data) {
        editing = true
        Task.detached(priority: .userInitiated) {
            let jpeg = CampusNoteController.pictureData(from: data)
            await MainActor.run {
                guard let jpeg else { status = "That picture could not be read."; return }
                controller.insert(CampusNoteAttachment(.picture(data: jpeg, type: "jpeg")))
            }
        }
    }

    private func load() async {
        let url = url
        do {
            let data = try await Task.detached(priority: .userInitiated) { try Data(contentsOf: url, options: .mappedIfSafe) }.value
            let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            tooLarge = data.count > Self.editLimit
            saver = ExternalCourseText.saver(for: url) ?? CampusImportedPDFs.shared.textSaver(for: url)
            controller.canEdit = canEdit
            content = CampusNoteFormat.attributed(from: text, fontSize: CGFloat(fontSize))
            // What the file will look like once written back, so opening is not a change.
            let normal = CampusNoteFormat.markdown(from: content ?? NSAttributedString())
            markdown = normal
            saved = normal
            failure = nil
            status = tooLarge ? "Too large to edit" : (saver == nil ? "Read-only" : nil)
        } catch {
            failure = "This note could not be opened: " + error.localizedDescription
        }
    }

    private func saveIfNeeded() {
        guard dirty, let saver else { return }
        do {
            try saver(Data(markdown.utf8))
            saved = markdown
            status = "Saved"
        } catch {
            status = "Not saved: " + error.localizedDescription
        }
    }
}

// MARK: - Native note views

#if os(iOS)
private final class CampusNoteUITextView: UITextView {
    var onWidth: ((CGFloat) -> Void)?
    private var lastWidth: CGFloat = 0
    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width - textContainerInset.left - textContainerInset.right - 2 * textContainer.lineFragmentPadding
        if width > 0, abs(width - lastWidth) > 1 {
            lastWidth = width
            DispatchQueue.main.async { [weak self] in self?.onWidth?(width) }
        }
    }
}

private struct CampusNoteTextView: UIViewRepresentable {
    let initial: NSAttributedString
    @Binding var markdown: String
    let editable: Bool
    let fontSize: CGFloat
    let controller: CampusNoteController

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }
    func makeUIView(context: Context) -> UITextView {
        let view = CampusNoteUITextView()
        view.delegate = context.coordinator
        view.allowsEditingTextAttributes = false
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .interactive
        view.backgroundColor = .systemBackground
        view.textContainerInset = UIEdgeInsets(top: 18, left: 16, bottom: 60, right: 16)
        view.attributedText = initial
        view.isEditable = editable
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        let binding = $markdown
        controller.view = view
        controller.fontSize = fontSize
        controller.changed = { binding.wrappedValue = $0 }
        view.onWidth = { [weak controller] width in
            controller?.width = width
            controller?.restyle()
        }
        controller.restyle()
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        controller.view = view
        if view.isEditable != editable {
            view.isEditable = editable
            if editable { view.becomeFirstResponder() } else { view.resignFirstResponder() }
        }
        if controller.fontSize != fontSize {
            controller.fontSize = fontSize
            controller.restyle()
        }
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        weak var controller: CampusNoteController?
        init(controller: CampusNoteController) { self.controller = controller }

        func textViewDidChange(_ view: UITextView) {
            guard view.markedTextRange == nil else { return }
            controller?.restyle()
            controller?.publish()
        }
        func textView(_ view: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            // The list is continued just after the key, outside the text view's own change.
            if text == "\n", let controller, controller.continuesList(at: range) {
                DispatchQueue.main.async { _ = controller.handleReturn(at: range) }
                return false
            }
            return true
        }
        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? UITextView, let controller else { return }
            let point = gesture.location(in: view)
            guard let position = view.closestPosition(to: point) else { return }
            let offset = view.offset(from: view.beginningOfDocument, to: position)
            let length = view.textStorage.length
            // The tap lands next to an attachment; look on both sides.
            for index in [offset, offset - 1] where index >= 0 && index < length {
                guard view.textStorage.attribute(.attachment, at: index, effectiveRange: nil) is CampusNoteAttachment,
                      let start = view.position(from: view.beginningOfDocument, offset: index),
                      let end = view.position(from: start, offset: 1),
                      let range = view.textRange(from: start, to: end),
                      view.firstRect(for: range).insetBy(dx: -10, dy: -6).contains(point) else { continue }
                if controller.tapped(at: index) { return }
            }
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

/// A page to draw on with Apple Pencil or a finger.
struct CampusNoteDrawingSheet: View {
    let start: PKDrawing?
    let done: (PKDrawing) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var drawing = PKDrawing()

    init(start: PKDrawing?, done: @escaping (PKDrawing) -> Void) {
        self.start = start
        self.done = done
        _drawing = State(initialValue: start ?? PKDrawing())
    }

    var body: some View {
        NavigationStack {
            CampusNoteCanvas(drawing: $drawing)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(start == nil ? "New drawing" : "Drawing")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            if !drawing.strokes.isEmpty { done(drawing) }
                            dismiss()
                        }.fontWeight(.semibold)
                    }
                }
        }
        .interactiveDismissDisabled()
    }

    /// The drawing as a PNG on white, cropped to what was drawn.
    static func render(_ drawing: PKDrawing) -> Data? {
        let drawn = drawing.bounds
        guard !drawn.isEmpty else { return nil }
        let rect = CGRect(x: 0, y: max(0, drawn.minY - 24), width: max(drawn.maxX + 24, 320),
                          height: drawn.maxY + 24 - max(0, drawn.minY - 24))
        var picture: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            picture = drawing.image(from: rect, scale: 2)
        }
        guard let picture else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return UIGraphicsImageRenderer(size: rect.size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: rect.size))
            picture.draw(in: CGRect(origin: .zero, size: rect.size))
        }.pngData()
    }
}

private struct CampusNoteCanvas: UIViewRepresentable {
    @Binding var drawing: PKDrawing
    func makeCoordinator() -> Coordinator { Coordinator(drawing: $drawing) }
    func makeUIView(context: Context) -> PKCanvasView {
        let canvas = PKCanvasView()
        canvas.drawing = drawing
        canvas.drawingPolicy = .anyInput
        canvas.backgroundColor = .white
        canvas.isOpaque = true
        canvas.overrideUserInterfaceStyle = .light
        canvas.alwaysBounceVertical = true
        canvas.contentSize = CGSize(width: 0, height: max(1400, drawing.bounds.maxY + 400))
        canvas.delegate = context.coordinator
        let picker = context.coordinator.picker
        picker.overrideUserInterfaceStyle = .light
        picker.addObserver(canvas)
        picker.setVisible(true, forFirstResponder: canvas)
        DispatchQueue.main.async { canvas.becomeFirstResponder() }
        return canvas
    }
    func updateUIView(_ canvas: PKCanvasView, context: Context) {}
    static func dismantleUIView(_ canvas: PKCanvasView, coordinator: Coordinator) {
        coordinator.picker.setVisible(false, forFirstResponder: canvas)
        coordinator.picker.removeObserver(canvas)
    }

    @MainActor final class Coordinator: NSObject, PKCanvasViewDelegate {
        let drawing: Binding<PKDrawing>
        let picker = PKToolPicker()
        init(drawing: Binding<PKDrawing>) { self.drawing = drawing }
        func canvasViewDrawingDidChange(_ canvas: PKCanvasView) {
            drawing.wrappedValue = canvas.drawing
            // Room to keep drawing further down.
            let needed = canvas.drawing.bounds.maxY + 400
            if canvas.contentSize.height < needed {
                canvas.contentSize = CGSize(width: canvas.bounds.width, height: needed)
            }
        }
    }
}
#else
private final class CampusNoteNSTextView: NSTextView {
    weak var controller: CampusNoteController?
    var onWidth: ((CGFloat) -> Void)?
    private var lastWidth: CGFloat = 0
    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        let width = size.width - 2 * textContainerInset.width - 2 * (textContainer?.lineFragmentPadding ?? 0)
        if width > 0, abs(width - lastWidth) > 1 {
            lastWidth = width
            DispatchQueue.main.async { [weak self] in self?.onWidth?(width) }
        }
    }
    // A click on a to-do circle ticks it, while reading or editing.
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let controller, let layout = layoutManager, let container = textContainer, let storage = textStorage {
            let index = characterIndexForInsertion(at: point)
            for candidate in [index, index - 1] where candidate >= 0 && candidate < storage.length {
                guard storage.attribute(.attachment, at: candidate, effectiveRange: nil) is CampusNoteAttachment else { continue }
                let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: candidate, length: 1), actualCharacterRange: nil)
                var rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
                rect.origin.x += textContainerOrigin.x
                rect.origin.y += textContainerOrigin.y
                if rect.insetBy(dx: -8, dy: -5).contains(point), controller.tapped(at: candidate) { return }
            }
        }
        super.mouseDown(with: event)
    }
}

private struct CampusNoteTextView: NSViewRepresentable {
    let initial: NSAttributedString
    @Binding var markdown: String
    let editable: Bool
    let fontSize: CGFloat
    let controller: CampusNoteController

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        let view = CampusNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), textContainer: container)
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainerInset = NSSize(width: 18, height: 18)
        view.isRichText = true
        view.importsGraphics = true
        view.allowsUndo = true
        view.usesFontPanel = false
        view.drawsBackground = false
        view.isEditable = editable
        view.isSelectable = true
        view.delegate = context.coordinator
        view.controller = controller
        storage.setAttributedString(initial)
        scroll.documentView = view
        let binding = $markdown
        controller.view = view
        controller.fontSize = fontSize
        controller.changed = { binding.wrappedValue = $0 }
        view.onWidth = { [weak controller] width in
            controller?.width = width
            controller?.restyle()
        }
        controller.restyle()
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        controller.view = view
        if view.isEditable != editable {
            view.isEditable = editable
            if editable { view.window?.makeFirstResponder(view) }
        }
        if controller.fontSize != fontSize {
            controller.fontSize = fontSize
            controller.restyle()
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        weak var controller: CampusNoteController?
        init(controller: CampusNoteController) { self.controller = controller }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, !view.hasMarkedText() else { return }
            controller?.restyle()
            controller?.publish()
        }
        func textView(_ view: NSTextView, shouldChangeTextIn range: NSRange, replacementString text: String?) -> Bool {
            // The list is continued just after the key, outside the text view's own change.
            if text == "\n", let controller, controller.continuesList(at: range) {
                DispatchQueue.main.async { _ = controller.handleReturn(at: range) }
                return false
            }
            return true
        }
    }
}
#endif
