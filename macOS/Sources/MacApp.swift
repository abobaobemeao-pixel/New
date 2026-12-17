import SwiftUI
import AppKit
import AVKit
import AVFoundation

@main struct LectureStreamMacApp: App {
    @StateObject private var store = Store()
    var body: some Scene {
        Window("CampusStream", id: "main") {
            MacCampusRoot().environmentObject(store).environmentObject(store.downloads)
                .frame(minWidth: 850, minHeight: 540)
                .modifier(CampusUSBObserver())
                .tint(Color(red: 0.13, green: 0.46, blue: 0.94))
        }.defaultSize(width: 1280, height: 800)
    }
}
private enum Destination: String, CaseIterable, Identifiable {
    case home = "Home", live = "Live now", enrolled = "My courses", earlier = "Earlier semesters", courses = "All courses"
    case saved = "Watch later", history = "History", downloads = "Downloads", pinnedCourses = "Pinned courses", pinnedLectures = "Pinned lectures"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: return "house"
        case .live: return "dot.radiowaves.left.and.right"
        case .enrolled: return "graduationcap"
        case .earlier: return "clock.badge.checkmark"
        case .courses: return "rectangle.stack"
        case .saved: return "bookmark"
        case .pinnedCourses: return "pin.fill"
        case .pinnedLectures: return "pin"
        case .history: return "clock.arrow.circlepath"
        case .downloads: return "arrow.down.circle"
        }
    }
}
struct DesktopRoot: View {
    @EnvironmentObject private var store: Store
    @AppStorage("CampusMacReaderFocus") private var readerFocus = false
    /// "Hide bars" while a lecture plays: only the lecture page is shown.
    private var lectureFocus: Bool { readerFocus && store.player != nil }
    @AppStorage("CampusMacSidesHidden") private var sidesHidden = false
    @State private var columns: NavigationSplitViewVisibility = .all
    /// "Hide all" while a lecture plays: the navigation column and the lecture list too.
    private var lectureSidesHidden: Bool { sidesHidden && store.player != nil }
    @EnvironmentObject private var downloads: DownloadStore
    @StateObject private var playback = NativePlayback()
    @ObservedObject private var workspace = LectureWorkspace.shared
    @State private var showLectureSidebar = true
    var active = true
    var onBrowseMoodle: () -> Void = {}
    var onRestoreLecture: () -> Void = {}
    @State private var destination: Destination? = .home
    @State private var search = ""
    @State private var course: Course?
    @State private var courseLectures: [Video] = []
    @State private var courseLoading = false
    @State private var courseError: String?
    @State private var confirmSignOut = false
    @State private var deleting: OfflineLecture?
    private var current: Destination { destination ?? .home }
    private var browsingCourses: Bool { current == .enrolled || current == .courses || current == .pinnedCourses || current == .earlier }
    private var courseList: [Course] {
        if current == .earlier {
            // Newest semester first, names sorted within each semester.
            return store.earlier.flatMap(\.courses).filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
        }
        let source = current == .pinnedCourses ? workspace.courses(downloads.scope) : (current == .enrolled ? store.enrolled : store.courses)
        return source
            .filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
    private var videos: [Video] {
        let base: [Video]
        switch current {
        case .home: base = store.videos
        case .live: base = store.liveVideos
        case .enrolled, .courses, .pinnedCourses, .earlier: base = courseLectures
        case .pinnedLectures: base = workspace.lectures(downloads.scope)
        case .saved: base = store.library.saved
        case .history: base = store.library.history
        case .downloads: base = downloads.items.map(\.video)
        }
        return base.filter { search.isEmpty || $0.lecture.title.localizedCaseInsensitiveContains(search) || $0.courseName.localizedCaseInsensitiveContains(search) }
    }
    private var navigationSidebar: some View {
            List(selection: $destination) {
                Section("Discover") {
                    ForEach([Destination.home, .live, .enrolled, .earlier, .courses]) { item in
                        Label(item.rawValue, systemImage: item.icon).tag(item)
                    }
                }
                Section("Library") {
                    ForEach([Destination.pinnedCourses, .pinnedLectures, .saved, .history, .downloads]) { item in
                        Label(item.rawValue, systemImage: item.icon).tag(item)
                    }
                }
            }.listStyle(.sidebar).navigationTitle("LectureStream")
                .safeAreaInset(edge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Divider()
                        if let account = store.account {
                            Label(account.displayName.isEmpty ? "TUM account" : account.displayName, systemImage: "person.crop.circle.fill").font(.subheadline.bold())
                            Button("Sign out", role: .destructive) { confirmSignOut = true }.buttonStyle(.borderless)
                        } else {
                            Button { store.showLogin = true } label: { Label("Sign in to TUM", systemImage: "person.crop.circle") }.buttonStyle(.borderedProminent)
                            Text("Guest access to public lectures").font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
                }.navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 260)
    }
    private var lectureDetail: some View {
        VStack(spacing: 0) {
            if !lectureFocus {
            HStack {
                Button { showLectureSidebar.toggle() } label: {
                    Label(showLectureSidebar ? "Hide lecture list" : "Show lecture list", systemImage: "sidebar.left")
                }.help("Toggle course and lecture list")
                Spacer()
            }.padding(.horizontal, 12).padding(.vertical, 6)
            Divider()
            }
            HStack(spacing: 0) {
                if !lectureFocus && !lectureSidesHidden && (showLectureSidebar || store.player == nil) {
                    browser.frame(width: 310)
                    Divider()
                }
                playerPane.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
    @ViewBuilder private var playerPane: some View {
        if let video = store.player {
            DesktopPlayer(video: video, playback: playback, active: active,
                onBrowseMoodle: onBrowseMoodle, onRestoreLecture: onRestoreLecture)
        } else {
            VStack(spacing: 14) {
                Image(systemName: "play.rectangle").font(.system(size: 62, weight: .light)).foregroundStyle(.secondary)
                Text("Your campus, on demand").font(.title2.bold())
                Text("Choose a lecture to start watching.").foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    var body: some View {
        NavigationSplitView(columnVisibility: Binding(
            get: { lectureSidesHidden ? .detailOnly : columns },
            set: { if !lectureSidesHidden { columns = $0 } })) {
            navigationSidebar
        } detail: {
            lectureDetail
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            ToolbarItem(placement: .automatic) {
                if !store.semesters.isEmpty {
                    Menu {
                        ForEach(store.semesters) { term in
                            Button { resetCourse(); Task { await store.select(term) } } label: {
                                if term == store.selectedSemester { Label(term.label, systemImage: "checkmark") }
                                else if term == store.currentSemester { Text(term.label + " (current)") }
                                else { Text(term.label) }
                            }
                        }
                    } label: { Label(store.selectedSemester?.label ?? "Semester", systemImage: "calendar") }
                }
            }
            ToolbarItem(placement: .automatic) {
                Button { Task { await store.refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r", modifiers: .command).disabled(store.loading)
            }
        }
        .task {
            await store.start()
            if store.account == nil && CampusUniversityAccount.shared.remembered { store.showLogin = true }
            syncPlayback()
        }
        .onChange(of: destination) { _, value in
            resetCourse(); search = ""
            if value == .earlier { Task { await store.loadEarlier() } }
        }
        .onChange(of: store.player?.id) { _, _ in LectureNotesPanelController.shared.close(); syncPlayback() }
        .onChange(of: downloads.scope) { _, scope in LectureNotesPanelController.shared.closeIfDifferentAccount(scope); resetCourse(); syncPlayback() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in playback.stop() }
        .sheet(isPresented: $store.showLogin) { LoginScreen().frame(width: 740, height: 660) }
        .confirmationDialog("Sign out and remove this account’s offline videos?", isPresented: $confirmSignOut) {
            Button("Sign out", role: .destructive) { playback.stop(); Task { await store.signOut() } }
        }
        .confirmationDialog("Delete this offline video?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) {
                if let deleting {
                    if store.player?.id == deleting.id { playback.stop(); store.player = nil }
                    downloads.remove(deleting)
                }
                deleting = nil
            }
        }
    }
    private var browser: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    if browsingCourses && course != nil {
                        Button { resetCourse() } label: { Image(systemName: "chevron.left") }.help("Back to courses")
                    }
                    Text(browsingCourses ? course?.name ?? current.rawValue : current.rawValue).font(.title2.bold())
                    Spacer()
                    if store.loading || courseLoading { ProgressView().controlSize(.small) }
                }
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search", text: $search).textFieldStyle(.plain)
                    if !search.isEmpty { Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain) }
                }.padding(9).background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
                if let error = store.error, current != .downloads { Text(error).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
                if let courseError, browsingCourses, course != nil {
                    Text(courseError).font(.caption).foregroundStyle(.orange)
                    Button("Retry") { if let course { openCourse(course) } }
                }
                if current == .history && !store.library.history.isEmpty { Button("Clear history") { store.clearHistory() }.buttonStyle(.borderless) }
                if current == .downloads {
                    if let failed = downloads.failedVideo {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(failed.lecture.title, systemImage: "exclamationmark.triangle").font(.caption.bold())
                            Text(downloads.message ?? "Download failed").font(.caption).foregroundStyle(.secondary)
                            HStack {
                                Button("Retry") { downloads.retry(api: store.api) }.disabled(downloads.activeVideo != nil)
                                Button("Dismiss") { downloads.clearFailure() }
                            }.buttonStyle(.borderless)
                        }
                    } else if let message = downloads.message { Text(message).font(.caption).foregroundStyle(.secondary) }
                    if let active = downloads.activeVideo {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(active.lecture.title).font(.caption.bold())
                            if let fraction = downloads.progress {
                                ProgressView(value: fraction)
                                Text(fraction.formatted(.percent.precision(.fractionLength(0)))).font(.caption2)
                            } else { ProgressView() }
                            Button("Cancel download", role: .destructive) { downloads.cancel() }.buttonStyle(.borderless)
                        }
                    }
                    Text(ByteCountFormatter.string(fromByteCount: downloads.items.reduce(Int64(0)) { $0 + $1.bytes }, countStyle: .file) + " stored locally").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(16)
            Divider()
            if browsingCourses && course == nil {
                if current == .earlier && store.earlierLoading { emptyState("Loading earlier semesters…", "Your enrolled courses of past semesters are being collected.") }
                else if current == .earlier && store.account == nil { emptyState("Sign in", "Sign in to see the courses you were enrolled in.") }
                else if courseList.isEmpty { emptyState("No courses", current == .pinnedCourses ? "Pin courses from My courses or All courses." : current == .earlier ? (store.earlierError ?? "No enrolled courses were found in earlier semesters.") : "Select another semester, refresh, or sign in.") }
                else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(courseList) { item in
                                Button { openCourse(item) } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "books.vertical.fill").font(.title2).foregroundStyle(.blue).frame(width: 40, height: 46)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(item.name).font(.headline).foregroundStyle(.primary)
                                            Text(item.semester?.label ?? "Course").font(.caption).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if workspace.isPinned(item, scope: downloads.scope) { Image(systemName: "pin.fill").foregroundStyle(Color.accentColor) }
                                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                    }.padding(10).contentShape(Rectangle())
                                }.buttonStyle(.plain).background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                                .contextMenu {
                                    Button(workspace.isPinned(item, scope: downloads.scope) ? "Unpin course" : "Pin course") { workspace.toggle(item, scope: downloads.scope) }
                                }
                            }
                        }.padding(12)
                    }
                }
            } else if videos.isEmpty {
                emptyState(courseLoading || store.loading ? "Loading…" : "No lectures", current == .downloads ? "Download an eligible lecture from the player." : "Try another search, semester or course.")
            } else {
                ScrollView {
                    LazyVStack(spacing: 9) {
                        ForEach(videos) { video in
                            Button { store.open(video) } label: {
                                LectureTile(video: video, selected: store.player?.id == video.id, offline: downloads.localURL(for: video) != nil, pinned: workspace.isPinned(video, scope: downloads.scope))
                            }.buttonStyle(.plain).contextMenu {
                                Button(workspace.isPinned(video, scope: downloads.scope) ? "Unpin lecture" : "Pin lecture") { workspace.toggle(video, scope: downloads.scope) }
                                Button(store.isSaved(video) ? "Remove from watch later" : "Save to watch later") { store.toggle(video) }
                                if let item = downloads.items.first(where: { $0.id == video.id }), current == .downloads {
                                    Button("Delete download", role: .destructive) { deleting = item }
                                }
                            }
                        }
                    }.padding(12)
                }
            }
        }.frame(maxHeight: .infinity)
    }
    private func emptyState(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: current.icon).font(.system(size: 34)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func resetCourse() { course = nil; courseLectures = []; courseLoading = false; courseError = nil }
    private func openCourse(_ selected: Course) {
        course = selected
        search = ""
        courseError = nil
        courseLectures = selected.recordings.map { Video(lecture: $0, courseName: selected.name, courseSlug: selected.slug) }
        guard let term = selected.semester ?? store.selectedSemester else { return }
        courseLoading = true
        Task {
            defer { if course?.id == selected.id { courseLoading = false } }
            do {
                let detail = try await store.api.details(selected, fallback: term)
                guard course?.id == selected.id else { return }
                courseLectures = detail.recordings.map { Video(lecture: $0, courseName: detail.name, courseSlug: detail.slug) }
                    .sorted { ($0.lecture.date ?? .distantPast) > ($1.lecture.date ?? .distantPast) }
            } catch { if course?.id == selected.id { courseError = "Could not load all lectures. Please retry." } }
        }
    }
    private func syncPlayback() {
        guard let video = store.player else { playback.stop(); return }
        playback.begin(video: video, api: store.api, scope: downloads.scope, localURL: downloads.localURL(for: video))
    }
}
private struct LectureTile: View {
    let video: Video
    let selected: Bool
    let offline: Bool
    var pinned = false
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "play.circle.fill")
                .font(.system(size: 30)).foregroundStyle(Color.accentColor)
                .frame(width: 40, height: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(video.lecture.title).font(.subheadline.bold()).lineLimit(2).foregroundStyle(.primary)
                Text(video.courseName).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                HStack(spacing: 5) {
                    if pinned { Image(systemName: "pin.fill").foregroundStyle(Color.accentColor) }
                    if offline { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Available offline") }
                    if let date = video.lecture.date { Text(date.formatted(date: .abbreviated, time: .omitted)).foregroundStyle(.secondary) }
                }.font(.caption2)
            }
            Spacer(minLength: 8)
            if video.lecture.liveNow == true {
                Text("LIVE").font(.caption2.bold()).foregroundStyle(.red)
            } else if let length = video.lecture.durationText {
                Text(length).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10)).contentShape(Rectangle())
    }
}
private struct DesktopPlayer: View {
    @EnvironmentObject private var store: Store
    @AppStorage("CampusMacReaderFocus") private var readerFocus = false
    @EnvironmentObject private var downloads: DownloadStore
    let video: Video
    @ObservedObject var playback: NativePlayback
    var active = true
    var onBrowseMoodle: () -> Void = {}
    var onRestoreLecture: () -> Void = {}
    @ObservedObject private var workspace = LectureWorkspace.shared
    @AppStorage("CampusMacShowLectureNotes") private var showLectureNotes = true
    @State private var pipActive = false
    @State private var browseRequested = false
    @State private var pipNotice: String?
    @State private var showDownload = false
    @State private var showCustomSpeed = false
    private let speeds: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]
    /// Video height chosen with the handle under the video; 0 = fit the
    /// window width (16:9).
    @AppStorage("CampusMacVideoHeight") private var storedVideoHeight: Double = 0
    @State private var dragStart: CGFloat?
    var body: some View {
        // One scrolling page like YouTube (and the iPhone/iPad player):
        // the video, then the notes, then the title and buttons.
        GeometryReader { geometry in
            let limit = max(200, geometry.size.height - 60)
            let automatic = min(geometry.size.width * 9 / 16, geometry.size.height * 0.75)
            let height = max(200, min(storedVideoHeight > 0 ? CGFloat(storedVideoHeight) : automatic, limit))
            VStack(spacing: 0) {
                if !readerFocus { playerHeader }
                ScrollView {
                    VStack(spacing: 0) {
                        videoArea.frame(height: height)
                        resizeHandle(current: height, limit: limit)
                        if showLectureNotes {
                            LectureTextNotes(video: video, scope: downloads.scope, playback: playback,
                                             onHide: { withAnimation(.easeOut(duration: 0.15)) { showLectureNotes = false } })
                                .frame(height: 300)
                        } else {
                            Button { withAnimation(.easeOut(duration: 0.15)) { showLectureNotes = true } } label: {
                                HStack {
                                    Image(systemName: "chevron.right").font(.caption.bold())
                                    Label("Lecture notes", systemImage: "note.text").font(.headline)
                                    Spacer()
                                    Text("Show").foregroundStyle(.secondary)
                                }.padding(12).contentShape(Rectangle())
                            }.buttonStyle(.plain).help("Show lecture notes")
                        }
                        Divider()
                        infoPanel
                    }
                }
            }
        }
        .sheet(isPresented: $showDownload) { MacDownloadDialog(video: video).frame(width: 460, height: 330) }
        .sheet(isPresented: $showCustomSpeed) { customSpeedSheet }
    }
    /// Drag to make the video taller or shorter; double-click to fit the width again.
    private func resizeHandle(current: CGFloat, limit: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(Color.secondary.opacity(0.08))
            Capsule().fill(Color.secondary.opacity(0.55)).frame(width: 44, height: 5)
        }
        .frame(height: 12)
        .contentShape(Rectangle())
        .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
        .gesture(DragGesture(minimumDistance: 1)
            .onChanged { value in
                let start = dragStart ?? current
                if dragStart == nil { dragStart = current }
                storedVideoHeight = Double(max(200, min(limit, start + value.translation.height)))
            }
            .onEnded { _ in dragStart = nil })
        .onTapGesture(count: 2) { storedVideoHeight = 0 }
        .help("Drag to resize the video. Double-click to fit it to the window width.")
        .accessibilityLabel("Video size")
        .accessibilityAdjustableAction { direction in
            let step: CGFloat = 40
            storedVideoHeight = Double(max(200, min(limit, current + (direction == .increment ? step : -step))))
        }
    }
    private var playerHeader: some View {
            HStack {
                Label("Now watching", systemImage: "play.rectangle").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                Button { store.player = nil } label: { Image(systemName: "xmark.circle.fill").font(.title2) }.buttonStyle(.plain).help("Close lecture")
            }.padding(.horizontal, 14).padding(.vertical, 8)
    }
    private var videoArea: some View {
            ZStack {
                Color.black
                MacVideoSurface(player: playback.player, active: active && !playback.isLive, skip: { playback.skip($0) },
                    onPiPChanged: { value in
                        pipActive = value
                        if value && browseRequested {
                            browseRequested = false; pipNotice = nil; onBrowseMoodle()
                        }
                    }, onPiPFailed: {
                        browseRequested = false
                        pipNotice = "Picture in Picture could not start. Try the PiP control again."
                    }, restoreLecture: onRestoreLecture)
                if !playback.isLive && playback.selected != nil && playback.error == nil {
                    VStack {
                        HStack {
                            Button { playback.skip(-10) } label: { Image(systemName: "gobackward.10").font(.title2) }
                                .help("Back 10 seconds (←)")
                            Button { playback.skip(10) } label: { Image(systemName: "goforward.10").font(.title2) }
                                .help("Forward 10 seconds (→)")
                            Spacer()
                        }
                        Spacer()
                    }.buttonStyle(.bordered).environment(\.colorScheme, .dark).padding(10).disabled(!active)
                }
                if playback.loading || playback.buffering {
                    ProgressView(playback.loading ? "Loading lecture…" : "Buffering…").padding(14)
                        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
                        .environment(\.colorScheme, .dark).allowsHitTesting(false)
                }
                if let error = playback.error {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle").font(.title)
                        Text(error).multilineTextAlignment(.center).font(.callout)
                        Button("Retry") { playback.begin(video: video, api: store.api, scope: downloads.scope, localURL: downloads.localURL(for: video), force: true) }.buttonStyle(.borderedProminent)
                        Button("Sign in to TUM") { store.showLogin = true }
                    }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).background(.black.opacity(0.94)).environment(\.colorScheme, .dark)
                }
            }
    }
    private var infoPanel: some View {
            Group {
                VStack(alignment: .leading, spacing: 14) {
                    Text(video.lecture.title).font(.title2.bold()).textSelection(.enabled)
                    Text(video.courseName).font(.subheadline).foregroundStyle(.secondary)
                    Button {
                        if pipActive {
                            browseRequested = false; pipNotice = nil; onBrowseMoodle()
                        } else {
                            browseRequested = true
                            pipNotice = "Click the PiP icon in the video controls. Moodle opens when the floating video starts."
                        }
                    } label: { Label("Browse Moodle in PiP", systemImage: "pip") }
                        .buttonStyle(.borderedProminent).disabled(playback.selected == nil || playback.error != nil)
                    if let pipNotice {
                        HStack {
                            Text(pipNotice).font(.caption).foregroundStyle(.secondary)
                            if browseRequested { Button("Cancel") { browseRequested = false; self.pipNotice = nil }.buttonStyle(.borderless) }
                        }
                    }
                    HStack(spacing: 9) {
                        if playback.isLive { Label("LIVE", systemImage: "dot.radiowaves.left.and.right").foregroundStyle(.red).font(.caption.bold()) }
                        else {
                            Button { playback.skip(-10) } label: { Image(systemName: "gobackward.10") }.help("Back 10 seconds")
                            Button { playback.skip(10) } label: { Image(systemName: "goforward.10") }.help("Forward 10 seconds")
                        }
                        Menu {
                            ForEach(speeds, id: \.self) { speed in
                                Button { playback.changeSpeed(speed) } label: {
                                    if speed == playback.speed { Label(speedLabel(speed), systemImage: "checkmark") }
                                    else { Text(speedLabel(speed)) }
                                }
                            }
                            Divider()
                            Button("Custom speed…") { showCustomSpeed = true }
                        } label: { Label(speedLabel(playback.speed), systemImage: "speedometer") }
                        if playback.selected?.url.isFileURL == false {
                            Menu {
                                ForEach(StreamQuality.allCases) { quality in
                                    Button { playback.changeQuality(quality) } label: {
                                        if quality == playback.quality { Label(quality.title, systemImage: "checkmark") }
                                        else { Text(quality.title) }
                                    }
                                }
                            } label: { Label(playback.quality.title, systemImage: "gearshape") }
                        }
                    }
                    if playback.sources.count > 1 {
                        Menu {
                            ForEach(playback.sources) { source in
                                Button { Task { await playback.select(source) } } label: {
                                    if playback.selected == source { Label(source.title, systemImage: "checkmark") }
                                    else { Text(source.title) }
                                }
                            }
                        } label: { Label(playback.selected?.title ?? "Video source", systemImage: "rectangle.on.rectangle") }
                    }
                    HStack {
                        Button { workspace.toggle(video, scope: downloads.scope) } label: {
                            Label(workspace.isPinned(video, scope: downloads.scope) ? "Pinned" : "Pin lecture", systemImage: workspace.isPinned(video, scope: downloads.scope) ? "pin.fill" : "pin")
                        }
                        Button { store.toggle(video) } label: {
                            Label(store.isSaved(video) ? "Saved" : "Watch later", systemImage: store.isSaved(video) ? "bookmark.fill" : "bookmark")
                        }
                        if video.lecture.liveNow != true {
                            Button { showDownload = true } label: {
                                Label(downloads.localURL(for: video) != nil ? "Downloaded" : "Download", systemImage: downloads.localURL(for: video) != nil ? "checkmark.circle.fill" : "arrow.down.circle")
                            }
                        }
                        ShareLink(item: video.watchURL) { Label("Share", systemImage: "square.and.arrow.up") }
                    }
                    if downloads.activeVideo != nil { Text("A download is running. Cancel it from Downloads if streaming stalls.").font(.caption).foregroundStyle(.secondary) }
                    if playback.selected?.url.isFileURL == true {
                        Label("Playing offline", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                    } else { Label("Native Mac playback · TUM Live", systemImage: "play.circle").foregroundStyle(.secondary).font(.caption) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
    }
    private var customSpeedSheet: some View {
            VStack(spacing: 16) {
                Text("Custom playback speed").font(.title2.bold())
                Text(speedLabel(playback.speed)).font(.system(size: 38, weight: .semibold)).monospacedDigit()
                HStack {
                    Button { playback.changeSpeed(playback.speed - 0.05) } label: { Image(systemName: "minus.circle") }
                    Slider(value: Binding(get: { Double(playback.speed) }, set: { playback.changeSpeed(Float($0)) }), in: 0.5...2, step: 0.05)
                    Button { playback.changeSpeed(playback.speed + 0.05) } label: { Image(systemName: "plus.circle") }
                }
                Button("Reset to 1.00×") { playback.changeSpeed(1) }
                Button("Done") { showCustomSpeed = false }.keyboardShortcut(.defaultAction)
            }.padding(24).frame(width: 390)
    }
    private func speedLabel(_ value: Float) -> String { "\(value.formatted(.number.precision(.fractionLength(0...2))))×" }
}
private struct MacDownloadDialog: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var downloads: DownloadStore
    @Environment(\.dismiss) private var dismiss
    let video: Video
    @State private var choices: [DownloadOption] = []
    @State private var loading = true
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Download lecture").font(.title2.bold())
            Text(video.lecture.title).foregroundStyle(.secondary)
            if downloads.localURL(for: video) != nil {
                Label("Already available offline", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else if downloads.activeVideo?.id == video.id {
                if let progress = downloads.progress { ProgressView(value: progress) } else { ProgressView("Downloading…") }
                Button("Cancel download", role: .destructive) { downloads.cancel() }
            } else if downloads.failedVideo?.id == video.id {
                Text(downloads.message ?? "Download failed").font(.callout).foregroundStyle(.secondary)
                Button("Retry download") { downloads.retry(api: store.api) }
                Button("Choose another download") { downloads.clearFailure(); Task { await load() } }
            } else if loading {
                ProgressView("Checking availability…")
            } else if let error {
                Text(error).font(.callout).foregroundStyle(.secondary)
                Button("Retry") { Task { await load() } }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(choices) { choice in
                            Button { downloads.begin(video: video, choice: choice, api: store.api) } label: {
                                Label(choice.friendlyName.isEmpty ? "Video" : choice.friendlyName, systemImage: "arrow.down.circle")
                            }.buttonStyle(.borderedProminent).disabled(downloads.activeVideo != nil)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                Text("Keep LectureStream running until the download finishes. Only authorized files are offered.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(24).task { if downloads.localURL(for: video) == nil { await load() } else { loading = false } }
    }
    private func load() async {
        loading = true; error = nil
        defer { loading = false }
        do { choices = try await downloads.options(for: video, api: store.api) }
        catch is CancellationError { return }
        catch { self.error = "No authorized download is available, or TUM Live could not be reached. Sign in if needed and retry." }
    }
}


private struct MacCampusRoot: View {
    private enum Area: String, CaseIterable, Identifiable {
        case home = "Campus", live = "TUM Live", moodle = "TUM Moodle"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .home: return "square.grid.2x2"
            case .live: return "play.rectangle.fill"
            case .moodle: return "books.vertical.fill"
            }
        }
    }
    @State private var area: Area = .home
    @State private var openedLive = false
    @State private var openedMoodle = false
    @StateObject private var moodle = MoodleBrowserModel()
    /// "Hide bars" in the window toolbar: while reading a PDF in Moodle or
    /// watching a lecture, everything above the content is hidden.
    @AppStorage("CampusMacReaderFocus") private var readerFocus = false
    @AppStorage("CampusMacSidesHidden") private var sidesHidden = false
    @EnvironmentObject private var store: Store
    private var focusAvailable: Bool { (area == .moodle && moodle.preview != nil) || (area == .live && store.player != nil) }
    private var barHidden: Bool { readerFocus && focusAvailable }

    var body: some View {
        rootContent
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) { readerFocus.toggle() }
                    } label: {
                        Label(readerFocus ? "Show bars" : "Hide bars",
                              systemImage: readerFocus ? "rectangle.topthird.inset.filled" : "rectangle.expand.vertical")
                    }
                    .keyboardShortcut("b", modifiers: [.command, .shift])
                    .disabled(!focusAvailable)
                    .help(readerFocus ? "Show the bars again (⇧⌘B)" : "Hide the bars above the PDF or lecture (⇧⌘B)")
                }
                ToolbarItem(placement: .primaryAction) {
                    // Hides (or brings back) the top bars and the side panels together.
                    let allHidden = readerFocus && sidesHidden
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            readerFocus = !allHidden
                            sidesHidden = !allHidden
                        }
                    } label: {
                        Label(allHidden ? "Show all panels" : "Hide all panels",
                              systemImage: allHidden ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }
                    .keyboardShortcut("b", modifiers: [.command, .option])
                    .disabled(!focusAvailable)
                    .help(allHidden ? "Show the bars and side panels again (⌥⌘B)" : "Hide the bars and side panels: only the PDF or lecture stays (⌥⌘B)")
                }
            }
    }
    private var rootContent: some View {
        VStack(spacing: 0) {
            if !barHidden {
            HStack {
                Label("CampusStream", systemImage: "graduationcap.fill").font(.headline)
                Spacer()
                Picker("Service", selection: $area) {
                    ForEach(Area.allCases) { item in
                        Label(item.rawValue, systemImage: item.icon).tag(item)
                    }
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 380)
                Spacer()
                Text("TUM").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }.padding(12).background(.regularMaterial)
            Divider()
            }
            ZStack {
                if openedLive {
                    DesktopRoot(active: area == .live, onBrowseMoodle: {
                        openedMoodle = true; area = .moodle
                    }, onRestoreLecture: {
                        openedLive = true; area = .live
                    })
                        .allowsHitTesting(area == .live)
                        .accessibilityHidden(area != .live)
                        .zIndex(area == .live ? 2 : 0)
                }
                if openedMoodle {
                    MacMoodleWorkspace(model: moodle)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .opacity(area == .moodle ? 1 : 0)
                        .allowsHitTesting(area == .moodle)
                        .accessibilityHidden(area != .moodle)
                        .zIndex(area == .moodle ? 2 : 0)
                }
                if area == .home {
                    VStack(spacing: 22) {
                        Text("CampusStream").font(.system(size: 38, weight: .bold))
                        Text("Choose a university service").font(.title3).foregroundStyle(.secondary)
                        CampusUniversityAccountCard().frame(maxWidth: 560)
                        HStack(spacing: 20) {
                            service(.live, detail: "Live lectures, recordings, offline videos and native playback", color: .blue)
                            service(.moodle, detail: "Courses, folders, documents, PDF search and study materials", color: .orange)
                        }.frame(maxWidth: 820)
                        Text("Independent student app · Official university sign-in").font(.caption).foregroundStyle(.secondary)
                    }.padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .zIndex(3)
                }
            }
        }
        .onChange(of: area) { _, value in
            if value == .live { openedLive = true }
            if value == .moodle { openedMoodle = true }
        }
    }
    private func service(_ service: Area, detail: String, color: Color) -> some View {
        Button {
            if service == .live { openedLive = true }
            if service == .moodle { openedMoodle = true }
            area = service
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                Image(systemName: service.icon).font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.white).frame(width: 64, height: 64)
                    .background(color.gradient, in: RoundedRectangle(cornerRadius: 14))
                Text(service.rawValue).font(.title2.bold()).foregroundStyle(.primary)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                HStack { Spacer(); Image(systemName: "arrow.right").foregroundStyle(color) }
            }.padding(24).frame(maxWidth: .infinity, minHeight: 180, alignment: .leading)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
        }.buttonStyle(.plain)
    }
}
