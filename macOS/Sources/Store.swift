import SwiftUI
import Combine

@MainActor final class Store: ObservableObject {
    let api = TUMAPI()
    let downloads = DownloadStore()
    @Published var account: Account?
    @Published var semesters: [Semester] = []
    @Published var selectedSemester: Semester?
    @Published var currentSemester: Semester?
    /// Enrolled courses of earlier semesters, newest first.
    @Published var earlier: [EarlierSemester] = []
    @Published var earlierLoading = false
    @Published var earlierError: String?
    private var earlierAccount: Int?
    @Published var courses: [Course] = []
    @Published var enrolled: [Course] = []
    @Published var liveVideos: [Video] = []
    @Published var loading = false
    @Published var error: String?
    @Published var library = LibraryData()
    @Published var showLogin = false
    @Published var player: Video?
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
    func start() async {
        guard !loaded else { return }
        loaded = true
        loadLibrary()
        await refresh()
        if Task.isCancelled { loaded = false }
    }
    private func cancelled(_ error: Error) -> Bool {
        let ns = error as NSError
        return error is CancellationError || (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled)
    }
    func refresh() async {
        generation += 1; let ticket = generation
        loading = true; error = nil
        defer { if ticket == generation { loading = false } }
        do {
            let nextAccount: Account?
            do { nextAccount = try await api.account() }
            catch APIError.status(let n) where [401, 403, 404].contains(n) { nextAccount = nil }
            try Task.checkCancellation()
            guard ticket == generation else { return }
            let changedAccount = account?.id != nextAccount?.id || downloads.scope != (nextAccount.map { String($0.id) } ?? "guest")
            if changedAccount { courses = []; enrolled = []; liveVideos = []; player = nil; earlier = [] }
            account = nextAccount
            downloads.setAccount(nextAccount?.id)
            if changedAccount { loadLibrary() }
            let terms = try await api.semesters()
            guard ticket == generation else { return }
            semesters = Semester.cleaned(terms.semesters ?? [], current: terms.current)
            currentSemester = terms.current
            let term = selectedSemester ?? terms.current
            selectedSemester = term
            let publicCourses = try await api.courses(term, enrolled: false)
            var myCourses: [Course] = []
            var warning: String?
            if account != nil {
                do { myCourses = try await api.courses(term, enrolled: true) }
                catch {
                    if cancelled(error) { throw error }
                    warning = "Could not load enrolled courses: \(error.localizedDescription)"
                }
            }
            let live = term == terms.current ? ((try? await api.live()) ?? []) : []
            try Task.checkCancellation()
            guard ticket == generation else { return }
            liveVideos = live.map { Video(lecture: $0.stream, courseName: $0.course.name, courseSlug: $0.course.slug) }
            enrolled = myCourses
            var seen = Set<Int>()
            courses = (myCourses + publicCourses).filter { seen.insert($0.id).inserted }
            CampusLectureTextStore.shared.register(videos + library.saved + library.history + downloads.items.map(\.video), scope: downloads.scope)
            error = warning
        } catch {
            guard ticket == generation else { return }
            if cancelled(error) {
                // A disappearing view or superseded request is not a failed password.
                if !Task.isCancelled {
                    self.error = "Course loading was interrupted. Use Refresh to try again."
                }
                return
            }
            self.error = error.localizedDescription
        }
    }
    /// Loads your enrolled courses of earlier semesters (up to six years back).
    func loadEarlier(force: Bool = false) async {
        guard let account, !earlierLoading else { return }
        if !force && earlierAccount == account.id && !earlier.isEmpty { return }
        let reference = currentSemester ?? selectedSemester
        let terms = semesters.filter { term in reference.map { term.order < $0.order } ?? true }.prefix(12)
        earlierLoading = true; earlierError = nil
        defer { earlierLoading = false }
        var result: [EarlierSemester] = []
        var failures = 0
        for term in terms {
            do {
                let found = try await api.courses(term, enrolled: true)
                guard self.account?.id == account.id else { return }
                let courses = found.map { Course(id: $0.id, name: $0.name, slug: $0.slug, semester: $0.semester ?? term,
                                                 streams: $0.streams, lastRecording: $0.lastRecording, visibility: $0.visibility) }
                if !courses.isEmpty { result.append(EarlierSemester(semester: term, courses: courses.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending })) }
            } catch { failures += 1 }
        }
        earlier = result
        earlierAccount = account.id
        if failures > 0 { earlierError = failures == terms.count ? "Earlier semesters could not be loaded." : "Some earlier semesters could not be loaded." }
    }
    func select(_ semester: Semester) async { selectedSemester = semester; courses = []; enrolled = []; liveVideos = []; await refresh() }
    func signOut() async {
        // Explicit sign-out must also disable saved automatic sign-in.
        do { try CampusUniversityAccount.shared.forget() }
        catch { self.error = error.localizedDescription; return }
        showLogin = false
        generation += 1; loading = true; player = nil; downloads.signOut(); account = nil; courses = []; enrolled = []; liveVideos = []; library = LibraryData(); await api.clearSession(); await refresh() }
    var videos: [Video] {
        var seen = Set<Int>()
        return (liveVideos + courses.flatMap { course in course.recordings.map { Video(lecture: $0, courseName: course.name, courseSlug: course.slug) } }).filter { seen.insert($0.id).inserted }.sorted { a,b in
        if (a.lecture.liveNow == true) != (b.lecture.liveNow == true) { return a.lecture.liveNow == true }
        return (a.lecture.date ?? .distantPast) > (b.lecture.date ?? .distantPast)
    } }
    func open(_ video: Video) { library.history.removeAll { $0.id == video.id }; library.history.insert(video.localCopy, at: 0); library.history = Array(library.history.prefix(150)); persist(); player = video }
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
