import SwiftUI
import AppKit
import AVFoundation

// Personal lecture workspace. Store only local metadata, never signed stream URLs.
@MainActor final class LectureWorkspace: ObservableObject {
    static let shared = LectureWorkspace()
    private struct Saved: Codable {
        var courses: [Course] = []
        var lectures: [Video] = []
        var notes: [String: String] = [:]
    }
    @Published private var accounts: [String: Saved] = [:]
    @Published private(set) var warning: String?
    private let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CampusStream/LectureWorkspace.json")
    private var readable = true
    private init() {
        if FileManager.default.fileExists(atPath: file.path) {
            do { accounts = try JSONDecoder().decode([String: Saved].self, from: Data(contentsOf: file)) }
            catch { readable = false; warning = "Saved lecture workspace could not be read. The original file has been retained." }
        }
    }
    private func persist() {
        guard readable else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(accounts).write(to: file, options: .atomic)
            warning = nil
        } catch { warning = "Could not save your lecture workspace: " + error.localizedDescription }
    }
    func courses(_ scope: String) -> [Course] { accounts[scope]?.courses ?? [] }
    func lectures(_ scope: String) -> [Video] { accounts[scope]?.lectures ?? [] }
    func isPinned(_ course: Course, scope: String) -> Bool { courses(scope).contains { $0.id == course.id } }
    func isPinned(_ video: Video, scope: String) -> Bool { lectures(scope).contains { $0.id == video.id } }
    func toggle(_ course: Course, scope: String) {
        var value = accounts[scope] ?? Saved()
        if isPinned(course, scope: scope) { value.courses.removeAll { $0.id == course.id } }
        else {
            // Retain course identity and playable lecture placeholders only.
            let recordings = course.recordings.map { Video(lecture: $0, courseName: course.name, courseSlug: course.slug).localCopy.lecture }
            value.courses.insert(Course(id: course.id, name: course.name, slug: course.slug, semester: course.semester,
                streams: recordings, lastRecording: nil, visibility: course.visibility), at: 0)
        }
        accounts[scope] = value; persist()
    }
    func toggle(_ video: Video, scope: String) {
        var value = accounts[scope] ?? Saved()
        if isPinned(video, scope: scope) { value.lectures.removeAll { $0.id == video.id } }
        else { value.lectures.insert(video.localCopy, at: 0) }
        accounts[scope] = value; persist()
    }
    func note(_ video: Video, scope: String) -> String {
        accounts[scope]?.notes[String(video.id)] ?? ""
    }
    func setNote(_ text: String, video: Video, scope: String) {
        var value = accounts[scope] ?? Saved()
        guard value.notes[String(video.id)] != text else { return }
        value.notes[String(video.id)] = text
        accounts[scope] = value; persist()
    }
    func binding(_ video: Video, scope: String) -> Binding<String> {
        Binding(get: { self.note(video, scope: scope) }, set: { self.setNote($0, video: video, scope: scope) })
    }
}

@MainActor struct LectureTextNotes: View {
    let video: Video
    let scope: String
    var playback: NativePlayback?
    var floating = false
    @ObservedObject private var workspace = LectureWorkspace.shared
    @ObservedObject private var panels = LectureNotesPanelController.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Lecture notes", systemImage: "note.text").font(.headline)
                Spacer()
                if let playback {
                    Button {
                        let time = max(0, playback.player.currentTime().seconds)
                        guard time.isFinite, time < Double(Int.max) else { return }
                        let n = Int(time)
                        let stamp = String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
                        let old = workspace.note(video, scope: scope)
                        workspace.setNote(old + (old.isEmpty || old.hasSuffix("\n") ? "" : "\n") + "[\(stamp)] ", video: video, scope: scope)
                    } label: { Label("Timestamp", systemImage: "clock") }
                }
                if floating {
                    Button("Minimize main window") { panels.minimizeMainWindow() }
                    Button("Dock") { panels.dock() }.help("Return to the in-app notes")
                } else {
                    Button {
                        panels.open(video: video, scope: scope, playback: playback)
                    } label: { Label("Float", systemImage: "macwindow.on.rectangle") }
                }
            }
            if floating {
                Text(video.lecture.title).font(.subheadline.bold()).lineLimit(2)
                Text(video.courseName).font(.caption).foregroundStyle(.secondary)
                if let playback {
                    HStack {
                        Button { playback.player.pause() } label: { Label("Pause", systemImage: "pause.fill") }
                        Button { playback.player.playImmediately(atRate: playback.speed) } label: { Label("Play", systemImage: "play.fill") }
                    }
                }
            }
            if !floating && panels.floatingLectureID == video.id {
                VStack(spacing: 8) {
                    Label("Notes are in the floating window", systemImage: "macwindow.on.rectangle")
                    Button("Dock notes") { panels.dock() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TextEditor(text: workspace.binding(video, scope: scope))
                    .font(.body).padding(5)
                    .frame(minHeight: 100)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.25)))
            }
            if let warning = workspace.warning {
                Text(warning).font(.caption).foregroundStyle(.red)
            } else {
                Text("Saved on this Mac automatically · \(video.lecture.title)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }.padding(12)
    }
}

private final class LectureFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor final class LectureNotesPanelController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = LectureNotesPanelController()
    private var panel: NSPanel?
    private var scope: String?
    private weak var mainWindow: NSWindow?
    @Published private(set) var floatingLectureID: Int?
    func open(video: Video, scope: String, playback: NativePlayback?) {
        close()
        mainWindow = NSApp.mainWindow ?? NSApp.keyWindow
        let panel = LectureFloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 360),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.title = "CampusStream · Lecture notes"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.minSize = NSSize(width: 320, height: 240)
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: LectureTextNotes(video: video, scope: scope, playback: playback, floating: true))
        panel.center()
        self.panel = panel
        self.scope = scope
        floatingLectureID = video.id
        panel.orderFrontRegardless()
        panel.makeKey()
    }
    func minimizeMainWindow() {
        mainWindow?.miniaturize(nil)
        panel?.orderFrontRegardless()
    }
    func dock() {
        let window = mainWindow
        close()
        window?.deminiaturize(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
    func close() {
        let old = panel
        panel = nil; scope = nil; floatingLectureID = nil
        old?.delegate = nil
        old?.orderOut(nil)
        old?.close()
    }
    func closeIfDifferentAccount(_ scope: String) {
        if let old = self.scope, old != scope { close() }
    }
    func windowWillClose(_ notification: Notification) {
        panel = nil; scope = nil; floatingLectureID = nil
    }
}
