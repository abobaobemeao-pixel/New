import SwiftUI
import Combine

@MainActor final class Store: ObservableObject {
    let api = TUMAPI()
    let downloads = DownloadStore()
    @Published var account: Account?
    @Published var semesters: [Semester] = []
    @Published var selectedSemester: Semester?
    @Published var courses: [Course] = []
    @Published var enrolled: [Course] = []
    @Published var liveVideos: [Video] = []
    @Published var loading = false
    @Published var error: String?
    @Published var library = LibraryData()
    // The open video and the sign-in sheet belong to a window, not the
    // app: see CampusWindow. Otherwise every window would show them.
    private var bookmarkObserver: AnyCancellable?
    init() {
        bookmarkObserver = NotificationCenter.default.publisher(for: CampusBookmarkStore.didChange).sink { [weak self] _ in
            Task { @MainActor in self?.refreshBookmarks() }
        }
    }
    private func refreshBookmarks() {
        let saved = CampusBookmarkStore.shared.videos(scope: downloads.scope)
        guard saved != library.saved else { return }
        library.saved = saved
        persist()
    }
    private var generation = 0
    private var loaded = false
    private var libraryKey: String { "library.\(downloads.scope)" }
    func start() async { guard !loading else { return }; loaded = true; loadLibrary(); await refresh() }
    func refresh() async {
        generation += 1; let ticket = generation
        loading = true; error = nil
        defer { if ticket == generation { loading = false } }
        do {
            let nextAccount: Account?
            do { nextAccount = try await api.account() }
            catch APIError.status(let n) where [401, 403, 404].contains(n) { nextAccount = nil }
            guard ticket == generation else { return }
            if account?.id != nextAccount?.id { courses = []; enrolled = []; liveVideos = [] }; account = nextAccount; downloads.setAccount(nextAccount?.id); loadLibrary()
            let terms = try await api.semesters()
            guard ticket == generation else { return }
            semesters = terms.semesters ?? [terms.current]
            if !semesters.contains(terms.current) { semesters.insert(terms.current, at: 0) }
            let term = selectedSemester ?? terms.current
            selectedSemester = term
            let publicCourses = try await api.courses(term, enrolled: false)
            var myCourses: [Course] = []
            var warning: String?
            if account != nil {
                do { myCourses = try await api.courses(term, enrolled: true) }
                catch { warning = "Could not load enrolled courses: \(error.localizedDescription)" }
            }
            let live = term == terms.current ? ((try? await api.live()) ?? []) : []
            guard ticket == generation else { return }
            liveVideos = live.map { Video(lecture: $0.stream, courseName: $0.course.name, courseSlug: $0.course.slug) }
            enrolled = myCourses
            var seen = Set<Int>()
            courses = (myCourses + publicCourses).filter { seen.insert($0.id).inserted }
            error = warning
        } catch { if ticket == generation { self.error = error.localizedDescription } }
    }
    func select(_ semester: Semester) async { selectedSemester = semester; courses = []; enrolled = []; liveVideos = []; await refresh() }
    func signOut() async {
        // Explicit sign-out must also disable saved automatic sign-in.
        do { try CampusUniversityAccount.shared.forget() }
        catch { self.error = error.localizedDescription; return }
        generation += 1; loading = true; downloads.signOut(); account = nil; courses = []; enrolled = []; liveVideos = []; library = LibraryData(); await api.clearSession(); await refresh() }
    var videos: [Video] {
        var seen = Set<Int>()
        return (liveVideos + courses.flatMap { course in course.recordings.map { Video(lecture: $0, courseName: course.name, courseSlug: course.slug) } }).filter { seen.insert($0.id).inserted }.sorted { a,b in
        if (a.lecture.liveNow == true) != (b.lecture.liveNow == true) { return a.lecture.liveNow == true }
        return (a.lecture.date ?? .distantPast) > (b.lecture.date ?? .distantPast)
    } }
    func open(_ video: Video) { library.history.removeAll { $0.id == video.id }; library.history.insert(video.localCopy, at: 0); library.history = Array(library.history.prefix(150)); persist() }
    func toggle(_ video: Video) {
        CampusBookmarkStore.shared.toggle(video, scope: downloads.scope)
        refreshBookmarks()
    }
    func isSaved(_ video: Video) -> Bool { library.saved.contains { $0.id == video.id } }
    func clearHistory() { library.history = []; persist() }
    private func persist() { if let data = try? JSONEncoder().encode(library) { UserDefaults.standard.set(data, forKey: libraryKey) } }
    private func loadLibrary() {
        library = UserDefaults.standard.data(forKey: libraryKey).flatMap { try? JSONDecoder().decode(LibraryData.self, from: $0) } ?? LibraryData()
        CampusBookmarkStore.shared.migrate(library.saved, scope: downloads.scope)
        refreshBookmarks()
    }
}
