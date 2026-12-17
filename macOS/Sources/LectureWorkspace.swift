import SwiftUI
import Combine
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
    private var bookmarkObserver: AnyCancellable?
    private init() {
        if FileManager.default.fileExists(atPath: file.path) {
            do { accounts = try JSONDecoder().decode([String: Saved].self, from: Data(contentsOf: file)) }
            catch { readable = false; warning = "Saved lecture workspace could not be read. The original file has been retained." }
        }
        // Keep the original local workspace as a backup while migrating old notes.
        for (scope, value) in accounts {
            CampusBookmarkStore.shared.migrate(value.courses, scope: scope)
            CampusBookmarkStore.shared.migrate(value.lectures, category: "lecture", scope: scope)
            for (rawID, text) in value.notes {
                if let id = Int(rawID) { CampusLectureTextStore.shared.seed(text, lectureID: id, scope: scope) }
            }
        }
        bookmarkObserver = NotificationCenter.default.publisher(for: CampusBookmarkStore.didChange).sink { [weak self] _ in
            Task { @MainActor in self?.objectWillChange.send() }
        }
    }
    func courses(_ scope: String) -> [Course] { CampusBookmarkStore.shared.courses(scope) }
    func lectures(_ scope: String) -> [Video] { CampusBookmarkStore.shared.videos("lecture", scope: scope) }
    func isPinned(_ course: Course, scope: String) -> Bool { CampusBookmarkStore.shared.contains("course", id: course.id, scope: scope) }
    func isPinned(_ video: Video, scope: String) -> Bool { CampusBookmarkStore.shared.contains("lecture", id: video.id, scope: scope) }
    func toggle(_ course: Course, scope: String) { CampusBookmarkStore.shared.toggle(course, scope: scope) }
    func toggle(_ video: Video, scope: String) { CampusBookmarkStore.shared.toggle(video, category: "lecture", scope: scope) }

}

@MainActor struct LectureTextNotes: View {
    let video: Video
    let scope: String
    var playback: NativePlayback?
    var floating = false
    /// Shows a hide button next to the title (the player's notes).
    var onHide: (() -> Void)? = nil
    @ObservedObject private var notes = CampusLectureTextStore.shared
    @ObservedObject private var panels = LectureNotesPanelController.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let onHide {
                    Button(action: onHide) {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.down").font(.caption.bold())
                            Label("Lecture notes", systemImage: "note.text").font(.headline)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).help("Hide lecture notes")
                } else {
                    Label("Lecture notes", systemImage: "note.text").font(.headline)
                }
                Spacer()
                if let playback {
                    Button {
                        let time = max(0, playback.player.currentTime().seconds)
                        guard time.isFinite, time < Double(Int.max) else { return }
                        let n = Int(time)
                        let stamp = String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
                        let old = notes.text(video.id, scope: scope)
                        notes.set(old + (old.isEmpty || old.hasSuffix("\n") ? "" : "\n") + "[\(stamp)] ", lectureID: video.id, scope: scope, video: video)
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
                TextEditor(text: notes.binding(video, scope: scope))
                    .font(.body).padding(5)
                    .frame(minHeight: 100)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.25)))
            }
            CampusLectureNoteHistory(lectureID: video.id, scope: scope)
            if let warning = notes.warning {
                Text(warning).font(.caption).foregroundStyle(.red)
            } else {
                Text("Saved automatically · USB sync when enabled").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }.padding(12)
            .task(id: video.id) { notes.register([video], scope: scope) }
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
