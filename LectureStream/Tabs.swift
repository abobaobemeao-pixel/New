import SwiftUI

struct CoursesView: View {
    @EnvironmentObject var store: Store
    var body: some View {
        List {
            Section("My enrolled courses") {
                if store.account == nil { SignInCard().listRowInsets(EdgeInsets()) }
                else if store.enrolled.isEmpty { Text("No enrolled courses returned for this semester.").foregroundStyle(.secondary) }
                else { ForEach(store.enrolled) { course in CourseLink(course: course) } }
            }
            Section("Public courses") {
                let other = store.courses.filter { course in !store.enrolled.contains { $0.id == course.id } }
                if other.isEmpty { Text("No public courses loaded.").foregroundStyle(.secondary) }
                ForEach(other) { course in CourseLink(course: course) }
            }
            if store.account != nil {
                Section {
                    if store.earlier.isEmpty {
                        Button { Task { await store.loadEarlier(force: true) } } label: {
                            HStack {
                                Label("Show enrolled courses of earlier semesters", systemImage: "clock.arrow.circlepath")
                                if store.earlierLoading { Spacer(); ProgressView() }
                            }
                        }.disabled(store.earlierLoading)
                    }
                    if let message = store.earlierError { Text(message).font(.caption).foregroundStyle(.secondary) }
                } header: { Text("Earlier semesters") } footer: {
                    Text("Recordings of courses you were enrolled in stay available here. You can also switch the semester at the top right.")
                }
                ForEach(store.earlier) { group in
                    Section(group.semester.label) {
                        ForEach(group.courses) { course in CourseLink(course: course) }
                    }
                }
            }
            if let error = store.error { Section { ErrorBanner(message: error) } }
        }.navigationTitle("Courses").toolbar { ToolbarItem(placement: .topBarTrailing) { SemesterMenu() } }.refreshable { await store.refresh() }
    }
}
struct CourseLink: View {
    @EnvironmentObject private var downloads: DownloadStore
    @ObservedObject private var bookmarks = CampusBookmarkStore.shared
    let course: Course
    var body: some View { NavigationLink { CourseDetail(course: course) } label: { HStack(spacing: 12) { Image(systemName: "books.vertical.fill").foregroundStyle(.tint).frame(width: 40, height: 40).background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 10)); VStack(alignment: .leading) { Text(course.name).font(.subheadline.bold()); Text(course.slug).font(.caption).foregroundStyle(.secondary) } }.padding(.vertical, 4) } 
        .contextMenu {
            Button { bookmarks.toggle(course, scope: downloads.scope) } label: {
                Label(bookmarks.contains("course", id: course.id, scope: downloads.scope) ? "Unpin course" : "Pin course", systemImage: "pin")
            }
        }
    }
}
struct CourseDetail: View {
    @EnvironmentObject var store: Store
    let course: Course
    @State private var details: Course?
    @State private var failure: String?
    @State private var loading = false
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                Text(course.name).font(.title.bold()).padding(.horizontal)
                if loading { ProgressView("Loading recordings…").frame(maxWidth: .infinity) }
                if let failure { VStack(alignment: .leading) { Text(failure).font(.footnote); Button("Retry") { Task { await load() } } }.padding(.horizontal) }
                let items = (details ?? course).recordings.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
                if !loading && items.isEmpty { EmptyPanel(icon: "film", title: "No recordings", detail: "This course may not publish recordings, or your session may not have access.") }
                ForEach(items) { lecture in VideoCard(video: Video(lecture: lecture, courseName: course.name, courseSlug: course.slug)) }
            }.padding(.vertical)
        }.navigationTitle("Lectures").navigationBarTitleDisplayMode(.inline).task { await load() }.refreshable { await load() }
    }
    private func load() async { guard let term = course.semester ?? store.selectedSemester else { return }; loading = true; failure = nil; defer { loading = false }; do { details = try await store.api.details(course, fallback: term) } catch { failure = error.localizedDescription } }
}
struct SearchView: View {
    @EnvironmentObject var store: Store
    @State private var query = ""
    var body: some View {
        List {
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { EmptyPanel(icon: "magnifyingglass", title: "Find a lecture", detail: "Search the loaded courses and recordings in this semester.") }
            else {
                let courses = store.courses.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.slug.localizedCaseInsensitiveContains(query) }
                let videos = store.videos.filter { $0.lecture.title.localizedCaseInsensitiveContains(query) || $0.courseName.localizedCaseInsensitiveContains(query) }
                if courses.isEmpty && videos.isEmpty { Text("No matches. Try another semester or open a course to browse its recordings.").foregroundStyle(.secondary) }
                if !courses.isEmpty { Section("Courses") { ForEach(courses) { CourseLink(course: $0) } } }
                if !videos.isEmpty { Section("Lectures") { ForEach(videos) { VideoRow(video: $0) } } }
            }
        }.navigationTitle("Search").searchable(text: $query, prompt: "Course or lecture").toolbar { ToolbarItem(placement: .topBarTrailing) { SemesterMenu() } }
    }
}
struct VideoRow: View {
    @EnvironmentObject private var window: CampusWindow
    @EnvironmentObject var store: Store
    @EnvironmentObject private var downloads: DownloadStore
    @ObservedObject private var bookmarks = CampusBookmarkStore.shared
    let video: Video
    var body: some View {
        HStack(spacing: 8) {
            Button { store.open(video); window.player = video } label: {
                HStack(spacing: 12) {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 30)).foregroundStyle(Color.accentColor)
                        .frame(width: 40, height: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(video.lecture.title).font(.subheadline.bold()).foregroundStyle(.primary).lineLimit(3)
                        Text(video.courseName).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        if let date = video.lecture.date {
                            Text(date.formatted(date: .abbreviated, time: .omitted)).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 8)
                    if video.lecture.liveNow == true {
                        Text("LIVE").font(.caption2.bold()).foregroundStyle(.red)
                    } else if let duration = video.lecture.durationText {
                        Text(duration).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button { store.toggle(video) } label: {
                Image(systemName: store.isSaved(video) ? "bookmark.fill" : "bookmark")
                    .foregroundStyle(Color.accentColor).frame(width: 44, height: 44)
            }.buttonStyle(.borderless).accessibilityLabel(store.isSaved(video) ? "Remove saved lecture" : "Save lecture")
        }.padding(.vertical, 3)
            .contextMenu {
                Button { bookmarks.toggle(video, category: "lecture", scope: downloads.scope) } label: {
                    Label(bookmarks.contains("lecture", id: video.id, scope: downloads.scope) ? "Unpin lecture" : "Pin lecture", systemImage: "pin")
                }
            }
    }
}
struct LibraryView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject private var downloads: DownloadStore
    @ObservedObject private var bookmarks = CampusBookmarkStore.shared
    @State private var confirm = false
    var body: some View {
        List {
            Section("Offline") {
                NavigationLink { DownloadsView() } label: { Label("Downloads", systemImage: "arrow.down.circle.fill") }
                NavigationLink { CampusLectureNotesLibrary() } label: { Label("Notes", systemImage: "note.text") }
            }
            Section("Pinned courses") {
                let courses = bookmarks.courses(downloads.scope)
                if courses.isEmpty { Text("Long-press a course to pin it.").foregroundStyle(.secondary) }
                ForEach(courses) { CourseLink(course: $0) }
            }
            Section("Pinned lectures") {
                let videos = bookmarks.videos("lecture", scope: downloads.scope)
                if videos.isEmpty { Text("Long-press a lecture to pin it.").foregroundStyle(.secondary) }
                ForEach(videos) { video in
                    VideoRow(video: video).swipeActions {
                        Button(role: .destructive) { bookmarks.toggle(video, category: "lecture", scope: downloads.scope) } label: { Label("Unpin", systemImage: "pin.slash") }
                    }
                }
            }
            if let warning = bookmarks.warning { Text(warning).font(.caption).foregroundStyle(.red) }
            Section("Watch later") { if store.library.saved.isEmpty { Text("Save a lecture using its bookmark button.").foregroundStyle(.secondary) }; ForEach(store.library.saved) { video in VideoRow(video: video).swipeActions { Button(role: .destructive) { store.toggle(video) } label: { Label("Remove", systemImage: "trash") } } } }
            Section("Recently opened") { if store.library.history.isEmpty { Text("Your recently opened lectures appear here.").foregroundStyle(.secondary) }; ForEach(store.library.history) { VideoRow(video: $0) }; if !store.library.history.isEmpty { Button("Clear history", role: .destructive) { confirm = true } } }
        }.navigationTitle("Library").confirmationDialog("Clear your local lecture history?", isPresented: $confirm, titleVisibility: .visible) { Button("Clear history", role: .destructive) { store.clearHistory() } }
    }
}
struct ProfileView: View {
    @EnvironmentObject var store: Store
    @State private var confirm = false
    var body: some View {
        List {
            Section("Account") {
                if let account = store.account {
                    Label(account.displayName.isEmpty ? "TUM account" : account.displayName, systemImage: "person.crop.circle.fill").font(.headline)
                    Label("Session verified with TUM Live", systemImage: "checkmark.shield").foregroundStyle(.secondary)
                    Button("Sign out on this device", role: .destructive) { confirm = true }
                } else { SignInCard().listRowInsets(EdgeInsets()) }
                Button("Refresh account and courses") { Task { await store.refresh() } }.disabled(store.loading)
            }
            Section("About") {
                Text("LectureStream is an independent iOS client for TUM Live, not an official TUM app.")
                Text("Your password is entered on TUM's own page. Session cookies stay on this device; saved lectures and history are stored locally by account.")
                Text("Native video playback uses AVPlayer. TUM Live remains responsible for course permissions and stream availability.")
            }.font(.subheadline)
        }.navigationTitle("You").confirmationDialog("Sign out of LectureStream?", isPresented: $confirm, titleVisibility: .visible) { Button("Sign out", role: .destructive) { Task { await store.signOut() } } } message: { Text("This clears the app's web session and removes this account's offline videos. It does not sign you out of other TUM apps or Safari.") }
    }
}


// The notes library opens the same editable text as the lecture player, without
// starting playback or adding the lecture to recently opened history.
@MainActor private struct CampusLectureNotesLibrary: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var downloads: DownloadStore
    @ObservedObject private var notes = CampusLectureTextStore.shared
    private var knownVideos: [Video] {
        var seen = Set<Int>()
        return (store.videos + store.library.saved + store.library.history + downloads.items.map(\.video))
            .filter { seen.insert($0.id).inserted }.map(\.localCopy)
    }
    var body: some View {
        let known = knownVideos
        let rows = notes.summaries(scope: downloads.scope, knownVideos: known)
        List {
            if rows.isEmpty {
                ContentUnavailableView("No lecture notes", systemImage: "note.text",
                    description: Text("Write notes below a lecture video. Your saved notes will appear here."))
            } else {
                Section("Recently modified") {
                    ForEach(rows) { row in
                        NavigationLink {
                            CampusLectureNoteDetail(note: row, scope: downloads.scope, known: known.first { $0.id == row.id })
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: "note.text").font(.title2)
                                    .foregroundStyle(Color.accentColor).frame(width: 34)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(row.title).font(.subheadline.bold()).foregroundStyle(.primary)
                                    if !row.courseName.isEmpty {
                                        Text(row.courseName).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(row.preview).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                                    Text(row.modified.timeIntervalSinceReferenceDate == 0 ? "Modification time unavailable" :
                                        "Modified " + row.modified.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.padding(.vertical, 4)
                        }
                    }
                }
            }
            if let warning = notes.warning { Text(warning).font(.caption).foregroundStyle(.red) }
        }
        .navigationTitle("Notes")
        .task(id: known) { notes.register(known, scope: downloads.scope) }
    }
}

@MainActor private struct CampusLectureNoteDetail: View {
    let note: CampusLectureNoteSummary
    let scope: String
    /// The lecture as the app already knows it (history, saved, downloads).
    let known: Video?
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var downloads: DownloadStore
    @EnvironmentObject private var window: CampusWindow
    @ObservedObject private var notes = CampusLectureTextStore.shared
    /// The lecture to play: a known copy, or one built from the note's details.
    private var lecture: Video? {
        if let known { return known }
        guard let slug = note.courseSlug else { return nil }
        return Video(lecture: Lecture(id: note.id, name: note.title, start: nil, end: nil, duration: nil, liveNow: nil, ended: nil,
                                      recording: true, playlistUrl: nil, hlsUrl: nil, isPlanned: nil, isComingUp: nil),
                     courseName: note.courseName, courseSlug: slug)
    }
    var body: some View {
        if downloads.scope == scope {
            VStack(alignment: .leading, spacing: 12) {
                Text(note.title).font(.title2.bold())
                if !note.courseName.isEmpty { Text(note.courseName).foregroundStyle(.secondary) }
                if let video = lecture {
                    Button {
                        store.open(video)
                        window.player = video
                    } label: { Label("Watch lecture", systemImage: "play.circle.fill") }
                        .buttonStyle(.borderedProminent)
                } else {
                    Text("Open this lecture once from TUM Live to link it to these notes.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Text("Lecture notes").font(.headline)
                    Spacer()
                    CampusLectureNoteHistory(lectureID: note.id, scope: scope)
                }
                TextEditor(text: notes.binding(note.id, scope: scope))
                    .font(.body).padding(6)
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.25)))
                    .accessibilityLabel("Lecture notes")
                if let warning = notes.warning {
                    Text(warning).font(.caption).foregroundStyle(.red)
                } else {
                    Text("Saved automatically · USB sync when enabled").font(.caption).foregroundStyle(.secondary)
                }
            }.padding()
                .navigationTitle("Lecture notes").navigationBarTitleDisplayMode(.inline)
        } else {
            ContentUnavailableView("Account changed", systemImage: "person.crop.circle")
        }
    }
}
