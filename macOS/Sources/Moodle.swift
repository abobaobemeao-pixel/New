import SwiftUI
import WebKit
import PDFKit
import UniformTypeIdentifiers
import AppKit

// Compare semester identity rather than relying on a Moodle widget to hide rows.
private enum MoodleSemester {
    static func key(_ value: String) -> String? {
        let pattern = #"(?i)\b(wi\s*se|so\s*se|wintersemester|sommersemester|winter|summer|ws|ss)\s*(20\d{2})(?:\s*[/–-]\s*(?:20)?(\d{2}))?\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
              let seasonRange = Range(match.range(at: 1), in: value),
              let yearRange = Range(match.range(at: 2), in: value),
              let year = Int(value[yearRange]) else { return nil }
        let season = value[seasonRange].lowercased().replacingOccurrences(of: " ", with: "")
        let winter = season.hasPrefix("wi") || season == "ws"
        return winter ? "WiSe \(year)/\(year + 1)" : "SoSe \(year)"
    }
    static func sortKey(_ value: String) -> Int {
        let digits = value.split(whereSeparator: { !$0.isNumber }).first.flatMap { Int($0) } ?? 0
        return digits * 2 + (value.hasPrefix("WiSe") ? 1 : 0)
    }
}
private enum MoodleSearch {
    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
    static func words(_ text: String) -> [String] {
        normalized(text).split(separator: " ").map(String.init)
    }
}
struct MoodleNote: Codable, Equatable {
    struct Block: Codable, Equatable {
        let style: String
        let text: String
        var table: [[String]]? = nil
    }
    struct Reference: Codable, Equatable {
        let title: String
        let url: URL
    }
    let blocks: [Block]
    let references: [Reference]
    var searchText: String { blocks.map(\.text).joined(separator: " ") + " " + references.map(\.title).joined(separator: " ") }
}
struct MoodleLink: Identifiable, Equatable {
    let title: String
    let url: URL
    let section: String
    let semester: String?
    let titleKey: String
    let searchKey: String
    // nil means the current page did not expose a reliable personal visibility control.
    let hidden: Bool?
    let visibilityAction: URL?
    let note: MoodleNote?
    init(title: String, url: URL, section: String, hidden: Bool? = nil, visibilityAction: URL? = nil, note: MoodleNote? = nil) {
        self.title = title; self.url = url; self.section = section
        self.hidden = hidden
        self.visibilityAction = visibilityAction
        self.note = note
        semester = url.path == "/course/view.php" && note == nil ? MoodleSemester.key(title) : nil
        titleKey = MoodleSearch.normalized(title)
        searchKey = MoodleSearch.normalized(title + " " + section + " " + (url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent) + " " + (note?.searchText ?? ""))
    }
    var id: String { url.absoluteString }
    var isCourseTab: Bool {
        note == nil && (section == "Course tabs" || (url.path == "/course/view.php" &&
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "section" }) == true))
    }
    var isCourse: Bool { url.path == "/course/view.php" && note == nil && !isCourseTab }
    var isPersonalFolder: Bool { url.scheme == "campus-local" && url.host == "folder" }
    var isPersonalFile: Bool { url.scheme == "campus-local" && ["pdf", "file"].contains(url.host ?? "") }
    var isPageActivity: Bool { note == nil && url.path == "/mod/page/view.php" }
    var isFolder: Bool { note == nil && (isPersonalFolder || isPageActivity || isCourseTab || ["/mod/folder/view.php", "/course/section.php"].contains(url.path)) }
    var icon: String {
        if note != nil { return "text.alignleft" }
        if isCourse { return "books.vertical" }
        if url.scheme == "campus-external" { return "tray.full" }
        if url.path.contains("/mod/assign/") { return "checklist" }
        if url.path.contains("/mod/quiz/") { return "questionmark.circle" }
        if url.path.contains("/mod/forum/") { return "bubble.left.and.bubble.right" }
        if url.path.contains("/mod/folder/") { return "folder" }
        if url.pathExtension.lowercased() == "pdf" || url.path.contains("/mod/resource/") { return "doc.richtext" }
        return "doc"
    }
}

struct MoodleCourseFilter: Identifiable, Decodable, Equatable {
    struct Option: Identifiable, Decodable, Equatable {
        let index: Int
        let title: String
        var id: Int { index }
    }
    let id: String
    let title: String
    let selected: Int
    let options: [Option]
    var selectedTitle: String { options.first(where: { $0.index == selected })?.title ?? title }
}
private struct MoodlePageIndex: Decodable {
    struct Link: Decodable {
        let title: String
        let url: String
        let section: String
        let hidden: Bool?
        let visibilityAction: String?
        let note: MoodleNote?
    }
    let title: String
    let links: [Link]
    let filters: [MoodleCourseFilter]
    let authoritativeCourseList: Bool?
    let hiddenManagementURL: String?
}
struct MoodleFile: Identifiable {
    let url: URL
    let source: URL?
    let studyID: String?
    let isAnnotation: Bool
    init(url: URL, source: URL? = nil, studyID: String? = nil, isAnnotation: Bool = false) {
        self.url = url; self.source = source; self.studyID = studyID; self.isAnnotation = isAnnotation
    }
    var id: URL { url }
    var readerTitle: String {
        url.lastPathComponent + (isAnnotation ? " · Annotated" : "")
    }
}

@MainActor final class MoodleBrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    static let home = URL(string: "https://www.moodle.tum.de/my/")!
    private let dataStore = WKWebsiteDataStore(forIdentifier: UUID(uuidString: "4B283BA9-C9FC-4C72-AC16-8737D1B48195")!)
    @Published private(set) var links: [MoodleLink] = []
    @Published private(set) var title = "My courses"
    @Published private(set) var host = "www.moodle.tum.de"
    @Published private(set) var loading = false
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var downloading = false
    @Published var notice: String?
    @Published var nativeMode = true
    @Published private(set) var filters: [MoodleCourseFilter] = []
    @Published private(set) var courseTitle: String?
    @Published private(set) var indexReady = false
    @Published private(set) var signingIn = false
    @Published private(set) var automaticSignInPending = false
    private var automaticSignInSuppressed = false
    private var automaticSignInAttempted = false
    private var automaticMoodleRedirected = false
    private var automaticSignInTimeout: Task<Void, Never>?
    private func startAutomaticSignIn() {
        guard CampusUniversityAccount.shared.remembered, !automaticSignInSuppressed, !automaticSignInPending else { return }
        automaticSignInPending = true
        automaticSignInTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 35_000_000_000)
            guard !Task.isCancelled else { return }
            self?.showManualSignIn()
        }
    }
    func showManualSignIn() {
        automaticSignInPending = false
        automaticSignInSuppressed = true
        automaticSignInTimeout?.cancel(); automaticSignInTimeout = nil
    }
    private func finishAutomaticSignIn() {
        automaticSignInPending = false
        automaticSignInSuppressed = false
        automaticSignInAttempted = false
        automaticMoodleRedirected = false
        automaticSignInTimeout?.cancel(); automaticSignInTimeout = nil
    }
    private func attemptAutomaticSignIn(_ web: WKWebView) {
        guard automaticSignInPending, let url = web.url else { return }
        // This is the official TUM LOGIN link published on Moodle's login page.
        // Never submit the saved password to Moodle itself.
        if isMoodle(url), url.path == "/login/index.php", !automaticMoodleRedirected {
            automaticMoodleRedirected = true
            let target = URL(string: "https://www.moodle.tum.de/Shibboleth.sso/Login?providerId=https%3A%2F%2Ftumidp.lrz.de%2Fidp%2Fshibboleth&target=https%3A%2F%2Fwww.moodle.tum.de%2Fauth%2Fshibboleth%2Findex.php")!
            currentNavigation = web.load(URLRequest(url: target))
            return
        }
        // Shibboleth may finish an intermediate navigation before redirecting.
        // Do not permanently suppress login during that handoff.
        if isMoodle(url), url.path.hasPrefix("/Shibboleth.sso") || url.path.hasPrefix("/auth/shibboleth/") {
            return
        }
        guard CampusUniversityAccount.trustedIdentityPage(url) else {
            showManualSignIn(); return
        }
        Task { [weak self, weak web] in
            guard let self, let web, self.automaticSignInPending, web.url == url else { return }
            // An IdP can return a transient SAML response page without a password.
            // Leave it alone; the bounded timeout reveals any manual challenge.
            let hasPassword = (try? await web.evaluateJavaScript("!!document.querySelector('input[type=password]:not([disabled])')")) as? Bool
            guard self.automaticSignInPending, web.url == url else { return }
            guard hasPassword == true else { return }
            guard !self.automaticSignInAttempted else { self.showManualSignIn(); return }
            self.automaticSignInAttempted = true
            let submitted = await CampusUniversityAccount.shared.submitOfficialLogin(in: web)
            if !submitted, self.automaticSignInPending, web.url == url { self.showManualSignIn() }
        }
    }
    @Published private(set) var indexedMaterials: [MoodleLink] = []
    @Published private(set) var indexing = false
    @Published private(set) var indexIncomplete = false
    @Published private(set) var indexedFolderCount = 0
    @Published private(set) var selectedSemester: String?
    @Published private(set) var semesterChoices: [String] = []
    @Published private(set) var courseCatalog: [MoodleLink] = []
    @Published private(set) var hiddenCoursesSupported = false
    @Published private(set) var visibilityBusy = false
    private var hiddenManagementURL: URL?
    private var pendingVisibility: (id: String, hidden: Bool)?
    private var verifiedCourseList = false
    private var semesterInitialized = false
    @Published private var folderCache: [URL: [MoodleLink]] = [:]
    @Published private(set) var inlineFolderFailures = Set<URL>()
    private var inlineFolderTasks: [URL: Task<Void, Never>] = [:]
    private var inlineFolderWorkers: [URL: MoodleFolderWorker] = [:]
    func inlineChildren(_ url: URL) -> [MoodleLink]? { folderCache[url] }
    func loadInlineFolder(_ item: MoodleLink) {
        guard item.isFolder, folderCache[item.url] == nil, inlineFolderTasks[item.url] == nil,
              !resetting, !signingIn else { return }
        let url = item.url
        let worker = MoodleFolderWorker(dataStore: dataStore)
        inlineFolderFailures.remove(url)
        inlineFolderWorkers[url] = worker
        inlineFolderTasks[url] = Task { [weak self] in
            let children = await worker.read(url)
            guard let self, !Task.isCancelled else { return }
            self.inlineFolderTasks.removeValue(forKey: url)
            self.inlineFolderWorkers.removeValue(forKey: url)
            if let children {
                self.folderCache[url] = children.filter { $0.url != url }
            } else { self.inlineFolderFailures.insert(url) }
        }
    }
    private func cancelInlineFolders() {
        for task in inlineFolderTasks.values { task.cancel() }
        for worker in inlineFolderWorkers.values { worker.cancel() }
        inlineFolderTasks.removeAll(); inlineFolderWorkers.removeAll(); inlineFolderFailures.removeAll()
    }
    private var rootCache: [URL: [MoodleLink]] = [:]
    private var semesterFilter: MoodleCourseFilter?
    private var indexTicket = 0
    private var courseIndexTask: Task<Void, Never>?
    private var courseIndexes: [URL: [MoodleLink]] = [:]
    private var completeIndexes = Set<URL>()
    private var folderWorker: MoodleFolderWorker?
    private struct CachedPage {
        let links: [MoodleLink]
        let filters: [MoodleCourseFilter]
        let title: String
        let date: Date
    }
    private var pageCache: [URL: CachedPage] = [:]
    private var courseRootLinks: [MoodleLink] = []
    private var semesterDashboard: URL?
    private var scanGeneration = 0
    private var currentNavigation: WKNavigation?
    private var pendingCache: CachedPage?
    @Published var preview: MoodleFile?
    @Published private(set) var lastFile: MoodleFile?
    private var scanTask: Task<Void, Never>?
    private var webPreference = false
    private var browsingActivity = false
    private var indexURL: URL?
    private var selectedCourseURL: URL?
    private var pendingMaterial = false
    private var previousLinks: [MoodleLink] = []
    private var previousTitle = "My courses"
    private var previousFilters: [MoodleCourseFilter] = []
    private var started = false
    private var resetting = false
    private var transfers: [ObjectIdentifier: WKDownload] = [:]
    private var destinations: [ObjectIdentifier: URL] = [:]
    private var noteDownloadSources: [ObjectIdentifier: URL] = [:]
    private var requestedNoteSource: URL?
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Moodle-" + UUID().uuidString, isDirectory: true)

    lazy var webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        config.mediaTypesRequiringUserActionForPlayback = .all
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        return view
    }()

    func start() {
        guard !started else { return }
        started = true
        homePage()
    }
    func homePage() {
        indexTicket += 1
        courseIndexTask?.cancel()
        folderWorker?.cancel()
        indexing = false
        indexedMaterials = []
        courseRootLinks = []
        courseTitle = nil
        selectedCourseURL = nil
        open(semesterDashboard ?? Self.home)
    }
    func dashboard() { homePage() }
    var currentCourse: MoodleLink? {
        guard let url = selectedCourseURL else { return nil }
        return courseCatalog.first(where: { courseID($0.url) == courseID(url) }) ??
            MoodleLink(title: courseTitle ?? "Course", url: url, section: "My courses")
    }
    func syncOffline(_ course: MoodleLink, library: MoodleOfflineLibrary, includeLarge: Bool) {
        guard !resetting, !signingIn else { notice = "Finish your Moodle sign-in before synchronizing."; return }
        let worker = MoodleFolderWorker(dataStore: dataStore, fresh: true)
        library.begin(course: course, includeLarge: includeLarge, cookies: {
            await self.dataStore.httpCookieStore.allCookies()
        }, readPage: { url in
            await worker.read(url)
        }, cancelPage: { worker.cancel() })
    }
    func openOfflineFile(_ url: URL, source: URL? = nil) {
        notice = nil
        let original = MoodleFile(url: url, source: source)
        lastFile = original
        preview = CampusStudyPDF.preferred(original)
    }
    func showCachedCourse(_ course: MoodleLink, materials: [MoodleLink], loadOnline: Bool) {
        scanTask?.cancel()
        indexTicket += 1
        courseIndexTask?.cancel(); folderWorker?.cancel(); indexing = false
        webView.stopLoading()
        selectedCourseURL = course.url; courseTitle = course.title; title = course.title
        links = materials; indexedMaterials = materials
        courseRootLinks = rootCache[course.url] ?? []
        pendingMaterial = false; browsingActivity = false; webPreference = false
        nativeMode = true; indexReady = true; loading = false; notice = nil
        if loadOnline {
            pageCache[course.url] = CachedPage(links: materials, filters: [], title: course.title, date: Date())
            open(course.url)
        }
    }
    func showCachedFolder(_ folder: MoodleLink, materials: [MoodleLink]) {
        scanTask?.cancel()
        webView.stopLoading()
        links = materials; title = folder.title
        pendingMaterial = false; browsingActivity = false; webPreference = false
        nativeMode = true; indexReady = true; loading = false; notice = nil
    }
    func showCachedHome() {
        scanTask?.cancel(); indexTicket += 1
        courseIndexTask?.cancel(); folderWorker?.cancel(); indexing = false
        webView.stopLoading()
        selectedCourseURL = nil; courseTitle = nil; title = "My courses"
        pendingMaterial = false; browsingActivity = false; webPreference = false
        links = []; indexedMaterials = []; nativeMode = true; indexReady = true; loading = false; notice = nil
    }
    // Strict local filtering is independent of the site's asynchronous select widgets.
    // Unknown-term courses are visible only in All semesters.
    var semesterCourses: [MoodleLink] {
        // Never reintroduce a personally hidden course through the cache or search.
        let source = courseCatalog.filter { $0.hidden != true && (!verifiedCourseList || $0.hidden == false) }
        guard let selectedSemester else { return source }
        return source.filter { $0.semester == selectedSemester }
    }
    var hiddenCourses: [MoodleLink] {
        courseCatalog.filter { $0.hidden == true }
    }
    func manageHiddenOnWebsite() {
        guard let url = hiddenManagementURL, isMoodle(url) else {
            showPage()
            return
        }
        // This is the official manage link discovered on the signed-in dashboard.
        open(url)
        showPage()
    }
    private func courseID(_ url: URL) -> String? {
        guard url.path == "/course/view.php",
              let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value,
              let number = Int(id), number > 0 else { return nil }
        return String(number)
    }
    func setHidden(_ item: MoodleLink, hidden: Bool) {
        guard !resetting, !signingIn, !visibilityBusy, !loading,
              courseTitle == nil, hiddenCoursesSupported,
              let id = courseID(item.url),
              let current = courseCatalog.first(where: { courseID($0.url) == id }),
              current.hidden == !hidden,
              let action = current.visibilityAction, isMoodle(action),
              action.path == "/my/" || action.path == "/my/index.php" || action.path == "/my",
              let query = URLComponents(url: action, resolvingAgainstBaseURL: false)?.queryItems else { return }
        let expected = hidden ? "coc-hidecourse" : "coc-showcourse"
        let opposite = hidden ? "coc-showcourse" : "coc-hidecourse"
        guard query.contains(where: { $0.name == expected && $0.value == id }),
              !query.contains(where: { $0.name == opposite && !($0.value ?? "").isEmpty }),
              !query.contains(where: { ["delete","edit","action"].contains($0.name.lowercased()) }) else {
            notice = "The Moodle visibility control changed. Use the official management page."
            return
        }
        // Use the existing official control URL, only after an explicit user action.
        // Confirm by reading the new server-rendered visibility state, not by guessing.
        pendingVisibility = (id, hidden)
        visibilityReloaded = false
        visibilityBusy = true
        pageCache.removeAll()
        notice = nil
        nativeMode = true
        webPreference = false
        browsingActivity = false
        pendingCache = nil
        // TUM's course overview handles the eye icon with its own script
        // (it stores a user preference in the background). Clicking the real
        // control runs that script; loading its link alone did not always
        // take effect. Then load the dashboard fresh to read the result.
        var dashboard = URLComponents(url: action, resolvingAgainstBaseURL: false)
        dashboard?.query = nil
        let fresh = dashboard?.url ?? action
        let control = (hidden ? "coc-hidecourseicon-" : "coc-showcourseicon-") + id
        let script = "(() => { const el = document.getElementById('\(control)'); if (!el) return false; el.click(); return true; })()"
        webView.evaluateJavaScript(script) { [weak self] result, _ in
            guard let self, self.pendingVisibility?.id == id else { return }
            if (result as? Bool) != true {
                self.currentNavigation = self.webView.load(URLRequest(url: action, cachePolicy: .reloadIgnoringLocalCacheData))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.pendingVisibility?.id == id else { return }
                self.visibilityReloaded = true
                self.currentNavigation = self.webView.load(URLRequest(url: fresh, cachePolicy: .reloadIgnoringLocalCacheData))
            }
        }
    }
    /// Set once the dashboard was loaded again after a hide/show request.
    private var visibilityReloaded = false
    func selectSemester(_ value: String?) {
        selectedSemester = value
        semesterInitialized = true
        notice = nil
        guard let value, let filter = semesterFilter,
              let option = filter.options.first(where: { MoodleSemester.key($0.title) == value }),
              option.index != filter.selected else { return }
        Task { await choose(filter, option: option) }
    }
    private func absorbCourses(_ parsed: [MoodleLink], filters newFilters: [MoodleCourseFilter], authoritative: Bool, management: String?) {
        let terms = newFilters.filter { $0.options.contains(where: { MoodleSemester.key($0.title) != nil }) }
        if let best = terms.max(by: { a, b in
            a.options.filter { MoodleSemester.key($0.title) != nil }.count < b.options.filter { MoodleSemester.key($0.title) != nil }.count
        }) { semesterFilter = best }
        // The campus block contains the complete course overview, including the
        // per-user hidden rows. Replace the old snapshot so stale sidebar copies
        // or previously hidden/visible courses cannot survive a refresh.
        if authoritative { verifiedCourseList = true }
        if verifiedCourseList && !authoritative { return }
        var unique: [String: MoodleLink] = [:]
        for item in parsed where item.isCourse {
            guard let id = courseID(item.url) else { continue }
            if let previous = unique[id], previous.hidden != nil && item.hidden == nil { continue }
            unique[id] = item
        }
        let catalog = unique.values.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        hiddenCoursesSupported = authoritative && catalog.contains(where: { $0.hidden != nil })
        if let management, let url = URL(string: management), isMoodle(url) {
            hiddenManagementURL = url
        }
        if let pending = pendingVisibility {
            if let result = catalog.first(where: { courseID($0.url) == pending.id }), result.hidden == pending.hidden {
                notice = pending.hidden ? "Course hidden here and on Moodle." : "Course shown here and on Moodle."
                pendingVisibility = nil
                visibilityBusy = false
            } else if visibilityReloaded {
                notice = pending.hidden ? "Course hidden in CampusStream. Moodle did not confirm, so the website may still show it."
                    : "Course shown in CampusStream. Moodle did not confirm, so the website may still hide it."
                pendingVisibility = nil
                visibilityBusy = false
            }
            // Otherwise wait for the fresh dashboard load that follows.
        }
        if catalog != courseCatalog { courseCatalog = catalog }
        let choices = Set(catalog.compactMap(\.semester) + terms.flatMap { $0.options.compactMap { MoodleSemester.key($0.title) } })
            .sorted { MoodleSemester.sortKey($0) > MoodleSemester.sortKey($1) }
        if !choices.isEmpty && choices != semesterChoices { semesterChoices = choices }
        if !semesterInitialized, !semesterChoices.isEmpty {
            selectedSemester = semesterFilter.flatMap { MoodleSemester.key($0.selectedTitle) } ?? semesterChoices.first
            semesterInitialized = true
        }
    }
    func calendar() { open(URL(string: "https://www.moodle.tum.de/calendar/view.php?view=upcoming")!) }
    @discardableResult
    func openSavedAnnotation(_ url: URL) -> Bool {
        guard !resetting, allowed(url), let annotated = CampusStudyPDF.savedAnnotation(for: url) else { return false }
        lastFile = annotated
        preview = annotated
        notice = nil
        return true
    }
    func open(_ url: URL) {
        guard !resetting, allowed(url) else { notice = "This link is outside the approved TUM / LRZ domains."; return }
        if openSavedAnnotation(url) { return }
        let path = url.path
        if path == "/course/view.php" {
            if selectedCourseURL != url {
                indexTicket += 1
                courseIndexTask?.cancel()
                folderWorker?.cancel()
                indexing = false
                indexedMaterials = courseIndexes[url] ?? []
                indexIncomplete = false
                indexedFolderCount = 0
                courseRootLinks = rootCache[url] ?? []
                courseTitle = (courseCatalog + links).first(where: { $0.url == url })?.title ?? "Course"
            }
            selectedCourseURL = url
        }
        let material = path.hasPrefix("/pluginfile.php/") || path == "/mod/resource/view.php"
        requestedNoteSource = material ? url : nil
        if material {
            previousLinks = links; previousTitle = title; previousFilters = filters
        }
        pendingMaterial = material
        browsingActivity = !(path.hasPrefix("/my") || path.hasPrefix("/course/") ||
            path == "/mod/folder/view.php" || material || path == "/")
        webPreference = browsingActivity
        nativeMode = !browsingActivity
        indexReady = false
        pendingCache = pageCache[url].flatMap { Date().timeIntervalSince($0.date) < 300 ? $0 : nil }
        if !material && !browsingActivity, let cached = pendingCache {
            links = cached.links; filters = cached.filters; title = cached.title
            indexReady = true
        } else if !material && !browsingActivity {
            links = []; filters = []
        }
        currentNavigation = webView.load(URLRequest(url: url))
    }
    func back() {
        guard webView.canGoBack else { return }
        webPreference = false
        browsingActivity = false
        pendingMaterial = false
        nativeMode = true
        indexReady = false
        pendingCache = nil
        currentNavigation = webView.goBack()
    }
    func forward() {
        guard webView.canGoForward else { return }
        webPreference = false
        browsingActivity = false
        pendingMaterial = false
        nativeMode = true
        indexReady = false
        pendingCache = nil
        currentNavigation = webView.goForward()
    }
    func refresh() {
        cancelInlineFolders()
        if webView.url == nil { homePage() }
        else {
            if !signingIn && !browsingActivity { webPreference = false; nativeMode = true }
            indexReady = false
            pendingCache = nil
            if let url = webView.url { pageCache.removeValue(forKey: url) }
            if let course = selectedCourseURL {
                indexTicket += 1
                courseIndexTask?.cancel(); folderWorker?.cancel(); indexing = false
                courseIndexes.removeValue(forKey: course); completeIndexes.remove(course)
                rootCache.removeValue(forKey: course); folderCache.removeAll()
                indexedMaterials = []; courseRootLinks = []
            }
            currentNavigation = webView.reload()
        }
    }
    func showPage() { webPreference = true; nativeMode = false }
    func showList() {
        webPreference = false
        if signingIn { notice = "Finish your university sign-in first."; return }
        if browsingActivity {
            if let indexURL { open(indexURL) } else { homePage() }
            return
        }
        nativeMode = true
        scheduleScan()
    }
    func returnToCourse() {
        if let selectedCourseURL { open(selectedCourseURL) }
        else { homePage() }
    }

    // A native filter mirrors an actual, visible course-list select control.
    // The chosen index is passed as data, never interpolated into executable JS.
    func choose(_ filter: MoodleCourseFilter, option: MoodleCourseFilter.Option) async {
        guard !resetting, !signingIn, courseTitle == nil, isMoodle(webView.url),
              semesterFilter?.id == filter.id,
              filter.options.contains(where: { $0.index == option.index && $0.title == option.title }) else { return }
        let script = """
        const el = Array.from(document.querySelectorAll('select')).find(e =>
            e.dataset.campusFilterId === filterID && !e.disabled);
        if (!el || !el.options[optionIndex] ||
            el.options[optionIndex].textContent.trim() !== optionTitle) return false;
        el.selectedIndex = optionIndex;
        el.dispatchEvent(new Event('input', {bubbles:true}));
        el.dispatchEvent(new Event('change', {bubbles:true}));
        return true;
        """
        do {
            let result = try await webView.callAsyncJavaScript(script,
                arguments: ["filterID": filter.id, "optionIndex": option.index, "optionTitle": option.title],
                in: nil, contentWorld: .page)
            if result as? Bool == true {
                pageCache.removeAll()
                scheduleScan()
            }
            else { notice = "Showing matching courses already loaded. Refresh if other courses are missing." }
        } catch { notice = "Showing matching courses already loaded. Refresh if other courses are missing." }
    }

    private func isMoodle(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return false }
        let h = url.host?.lowercased()
        return h == "www.moodle.tum.de" || h == "moodle.tum.de"
    }
    private func allowed(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return false }
        let host = url.host?.lowercased() ?? ""
        return host == "tum.de" || host.hasSuffix(".tum.de") || host == "lrz.de" || host.hasSuffix(".lrz.de")
    }

    // Inspect only public-to-the-session course/resource links and visible course
    // filters on the official Moodle origin; never inspect credential inputs.
    private func authenticationPage(_ url: URL?) -> Bool {
        guard let url else { return false }
        if !isMoodle(url) { return true }
        return url.path.hasPrefix("/login") || url.path.hasPrefix("/auth/") ||
            url.path.hasPrefix("/Shibboleth.sso")
    }

    private func scheduleScan() {
        scanTask?.cancel()
        scanGeneration += 1
        let ticket = scanGeneration
        scanTask = Task { [weak self] in
            for delay: UInt64 in [0, 500_000_000, 1_400_000_000, 2_500_000_000] {
                if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
                guard let self, !Task.isCancelled, self.scanGeneration == ticket else { return }
                let done = await self.scan(finalAttempt: delay == 2_500_000_000)
                if done { return }
            }
        }
    }
    fileprivate static let indexScript = #"""
        (() => {
          const path = location.pathname;
          const isPage = path === '/mod/page/view.php';
          const inCourse = path.startsWith('/course/') && path !== '/course/index.php' ||
                           path === '/mod/folder/view.php' || path === '/mod/resource/view.php' || isPage;
          const campusList = !inCourse ? document.querySelector('#coc-courselist') : null;
          const root = campusList || document.querySelector('#region-main') || document.querySelector('main') || document.body;
          const visible = el => !el.closest('[hidden], [aria-hidden=true]') &&
                              getComputedStyle(el).display !== 'none' &&
                              getComputedStyle(el).visibility !== 'hidden';
          const clean = s => (s || '').replace(/\s+/g,' ').trim();
          const seen = new Set(), output = [];
          // Some Moodle course formats expose actual section URLs in a tab bar.
          // Keep the published order and distinguish sections of one course by number.
          const pageURL = new URL(location.href);
          const tabPage = false; // worker substitutes true only when reading a selected tab
          const selectedSection = tabPage ? document.getElementById('section-' + pageURL.searchParams.get('section')) : null;
          const tabSelector = '.nav-tabs a[href], .tabtree a[href], [role="tablist"] a[href], .onetopic a[href], .onetopic-tabs a[href], .format-onetopic .nav-link[href], .tabs a[href], .tabrow0 a[href], a[role="tab"][href], .course-tabs a[href], #onetopic-tabs a[href]';
          const tabs = [];
          const tabAnchors = new Set();
          const positions = new Map();
          const order = new Map(Array.from(root.querySelectorAll('*')).map((el,i) => [el,i]));
          const isRestricted = el => !!el.closest('.activity-hidden, .hiddenactivity, .activity.hidden, .activity.stealth, .activity.dimmed, .activity-item.dimmed, [data-availability-hidden="true"], [data-visible="0"], .availabilityinfo');
          if (path === '/course/view.php') {
            for (const a of root.querySelectorAll(tabSelector)) {
              if (a.closest('.drawer, #course-index, #courseindex, .courseindex, .breadcrumb, .activity-navigation, .section-navigation')) continue;
              let u; try { u = new URL(a.href, location.href); } catch { continue; }
              if (u.protocol !== 'https:' || !['moodle.tum.de','www.moodle.tum.de'].includes(u.hostname) || u.username || u.password || (u.port && u.port !== '443') || u.searchParams.has('sesskey') || u.searchParams.has('edit')) continue;
              const n = u.searchParams.get('section');
              const sameCourse = u.pathname === '/course/view.php' && u.searchParams.get('id') === pageURL.searchParams.get('id');
              if (sameCourse && n !== null && /^\d+$/.test(n)) {
                u.search = '?id=' + pageURL.searchParams.get('id') + '&section=' + Number(n);
              } else if (sameCourse && /^#section-\d+$/.test(u.hash)) {
                u.search = '?id=' + pageURL.searchParams.get('id') + '&section=' + Number(u.hash.slice(9));
              } else if (sameCourse && !u.hash && n === null && Array.from(u.searchParams.keys()).every(k => k === 'id')) {
                u.search = '?id=' + pageURL.searchParams.get('id') + '&section=0';
              } else if (u.pathname === '/course/section.php' && /^\d+$/.test(u.searchParams.get('id') || '')) {
                u.search = '?id=' + u.searchParams.get('id');
              } else { continue; }
              u.hash = '';
              const title = clean(a.innerText || a.textContent || a.getAttribute('aria-label')).replace(/^(?:Einklappen|Ausklappen|Collapse|Expand)\s+/i,'');
              if (!title || title.length > 200 || /^(kurs|course|einstellungen|settings|teilnehmer(?:\/innen)?|participants|bewertungen|grades|mehr|more)$/i.test(title) || tabs.some(t => t.url === u.href)) continue;
              // A single generic course navigation link is not a section tab bar.
              tabAnchors.add(a);
              tabs.push({title,url:u.href,section:'Course tabs',hidden:null,visibilityAction:null});
            }
            if (tabs.length < 2) { tabs.length = 0; tabAnchors.clear(); }
            if (!tabPage) {
              for (const tab of tabs) { output.push(tab); positions.set(tab.url,-1); seen.add(new URL(tab.url).pathname + new URL(tab.url).search); }
            }
          }
          function sectionName(a) {
            const section = a.closest('li.section, .course-section, [data-for="section"], .section.main, [id^="section-"]');
            if (!section) return 'Course materials';
            const heading = section.querySelector('.sectionname, .section-title, [data-for="section_title"], h2, h3, h4');
            const chapter = heading?.querySelector('a[href*="/course/section.php"]');
            return clean(chapter?.textContent || heading?.innerText || heading?.textContent)
              .replace(/^(?:Einklappen|Ausklappen|Collapse|Expand)\s+/i, '').replace(/^[◀◄‹«←]\s*|\s*[▶►›»→]$/g,'') || 'Course materials';
          }
          function add(a, raw, fallback) {
            if (!raw) return;
            const inFolderTree = path === '/mod/folder/view.php' &&
                !!a.closest('.foldertree, .folder-tree, .filemanager, .fp-file, [role=tree]');
            // In the campus overview, personal hidden state is distinct from
            // semester/category display filters. Read the actual per-course
            // wrapper and control icons, not the ancestor's overall visibility.
            const campusRow = campusList && a.closest('.coc-course');
            // Authorized activity links inside a collapsed Moodle section are
            // still real resources. The native browser has its own expansion.
            const inSection = !!a.closest('li.section, .course-section, [data-for="section"], .section.main, [id^="section-"], .activity, [data-for="cmitem"], .activity-item');
            if (inCourse && isRestricted(a)) return;
            if (!campusRow && !visible(a) && !inFolderTree && !(inCourse && inSection)) return;
            if (!campusRow && !inCourse && (a.closest('.coc-hidden, [hidden], [aria-hidden=true], header, nav, [role=navigation], footer, .drawer') || !a.getClientRects().length)) return;
            let u;
            try { u = new URL(raw, location.href); } catch { return; }
            if (u.protocol !== 'https:' ||
                !['moodle.tum.de','www.moodle.tum.de'].includes(u.hostname) ||
                u.username || u.password || (u.port && u.port !== '443')) return;
            const course = u.pathname === '/course/view.php' && /^\d+$/.test(u.searchParams.get('id') || '');
            const material = /^\/mod\/[a-z_]+\/view\.php$/.test(u.pathname) ||
                u.pathname.startsWith('/pluginfile.php/') || u.pathname === '/course/section.php';
            if (inCourse ? !material : !course) return;
            if (inCourse && tabAnchors.has(a)) return;
            if (selectedSection && !selectedSection.contains(a)) return;
            if (inCourse && !u.pathname.startsWith('/pluginfile.php/') && !u.searchParams.get('id')) return;
            // Course sections belong at the course root; previous/next
            // chapter links on section pages are not folder children.
            if (u.pathname === '/course/section.php') {
              if (path !== '/course/view.php' || tabPage) return;
              if (a.closest('nav, [role=navigation], .section-navigation, .sectionnavigation, .activity-navigation, #course-index, #courseindex, .courseindex, .drawer, .breadcrumb, .pagination')) return;
              const caption = clean(a.innerText || a.textContent || '');
              if (/^[◀◄‹«←]|[▶►›»→]$/.test(caption)) return;
            }
            if (inCourse && a.closest('nav, [role=navigation], .section-navigation, .sectionnavigation, .activity-navigation, .breadcrumb, .pagination, #course-index, #courseindex, .courseindex, .drawer')) return;
            // Do not surface navigation/sidebar copies, edit actions, or session-key links.
            if (u.searchParams.has('sesskey') || u.searchParams.has('edit')) return;
            const activity = a.querySelector('.instancename, .activityname, .aalink, .coursename');
            let title = clean(activity?.textContent || a.innerText || a.getAttribute('aria-label') ||
                                a.getAttribute('title') || a.textContent || fallback);
            if (course && !/\b(?:wise|sose|wintersemester|sommersemester|ws|ss)\s*20\d{2}/i.test(title)) {
              const card = a.closest('[data-course-id], .coursebox, .course-listitem, .course-card, li, tr');
              const term = clean(card?.innerText || '').match(/\b(?:wise|sose|wintersemester|sommersemester|ws|ss)\s*20\d{2}(?:\s*[/–-]\s*(?:20)?\d{2})?/i);
              if (term) title += ' (' + term[0] + ')';
            }
            if (!title || title.length > 1000) return;
            u.hash = '';
            const key = u.pathname + (u.searchParams.get('id') ? '?id=' + u.searchParams.get('id') : u.search);
            if (seen.has(key)) return;
            seen.add(key);
            let hidden = null, visibilityAction = null;
            if (course && campusRow) {
              const id = u.searchParams.get('id');
              const wrapper = campusRow.querySelector('.hidecoursediv');
              const hide = document.getElementById('coc-hidecourseicon-' + id);
              const show = document.getElementById('coc-showcourseicon-' + id);
              if (wrapper) hidden = wrapper.classList.contains('coc-hidden');
              else if (hide && show && campusRow.contains(hide) && campusRow.contains(show)) {
                if (hide.classList.contains('coc-hidden') !== show.classList.contains('coc-hidden')) {
                  hidden = hide.classList.contains('coc-hidden');
                }
              }
              const control = hidden === true ? show : hidden === false ? hide : null;
              if (control && campusRow.contains(control)) {
                try {
                  const link = new URL(control.getAttribute('href'), location.href);
                  if (link.origin === location.origin && link.protocol === 'https:') visibilityAction = link.href;
                } catch {}
              }
            }
            positions.set(u.href, order.get(a) ?? Number.MAX_SAFE_INTEGER);
            output.push({title, url:u.href, section: inCourse ? sectionName(a) : 'My courses', hidden, visibilityAction});
          }
          // TUM's custom course overview is not necessarily inside region-main.
          // Search the main area first, then the rest of the document on dashboards.
          if (!isPage) for (const a of root.querySelectorAll('a[href]')) {
            if (output.length >= 1000) break;
            add(a, a.getAttribute('href'), '');
          }
          // Do not scan unrelated dashboard blocks or the navigation drawer
          // when the official campus course list exists.
          if (!inCourse && !campusList && root === document.body) {
            // The body scan above already excludes navigation and hidden rows.
          }
          if (path === '/mod/resource/view.php') {
            for (const a of root.querySelectorAll('iframe[src], object[data], embed[src]')) {
              const raw = a.getAttribute('src') || a.getAttribute('data');
              if (!raw) continue;
              let u; try { u = new URL(raw, location.href); } catch { continue; }
              if (!u.pathname.startsWith('/pluginfile.php/')) continue;
              let name = u.pathname.split('/').pop() || 'Open document';
              try { name = decodeURIComponent(name); } catch {}
              add(a, raw, name);
            }
          }
          // Moodle course section descriptions and label/text-area activities.
          // Convert DOM into a bounded, inert representation, never execute stored HTML.

          if (isPage) {
            const box = root.querySelector('.generalbox .no-overflow, .generalbox .content, .page-content .no-overflow') ||
                        root.querySelector('.generalbox, [role="main"] .no-overflow, .page-content') || root;
            const excluded = 'nav,header,footer,script,style,form,button,.activity-navigation,.section-navigation,.breadcrumb,.activity-information,.completion-info,.availabilityinfo,.editing,.drawer,.courseindex,#course-index,#courseindex,.errorbox,[data-rel=fatalerror]';
            const blocks = [], references = [], refSeen = new Set();
            const tags = 'h1,h2,h3,h4,h5,h6,p,li,pre,blockquote,table';
            for (const el of Array.from(box.querySelectorAll(tags)).slice(0,600)) {
              if (el.closest(excluded) || !visible(el)) continue;
              if (el.tagName !== 'TABLE' && el.closest('table')) continue;
              if (el.tagName === 'TABLE') {
                const rows = Array.from(el.rows).slice(0,200).map(row =>
                  Array.from(row.cells).slice(0,16).map(cell => clean(cell.innerText || cell.textContent).slice(0,2000)));
                if (rows.length) blocks.push({style:'table',text:rows.map(row=>row.join(' | ')).join('\n'),table:rows});
                continue;
              }
              if (el.tagName !== 'LI' && (el.closest('li') || el.querySelector(tags))) continue;
              const clone = el.cloneNode(true);
              if (el.tagName === 'LI') clone.querySelectorAll('ol,ul').forEach(x=>x.remove());
              clone.querySelectorAll('script,style,button,form').forEach(x=>x.remove());
              const text = clean(clone.textContent).slice(0,10000);
              if (!text) continue;
              let style = /^H[1-6]$/.test(el.tagName) ? 'heading' : el.tagName === 'LI' ? 'bullet' : el.tagName === 'PRE' ? 'code' : 'paragraph';
              let prefix = '';
              if (el.tagName === 'LI' && el.parentElement?.tagName === 'OL') {
                const start = Number(el.parentElement.getAttribute('start') || 1);
                const offset = Array.from(el.parentElement.children).filter(x=>x.tagName==='LI').indexOf(el);
                prefix = (Number.isFinite(start) ? start+offset : offset+1) + '. ';
                style = 'paragraph';
              }
              blocks.push({style,text:prefix+text});
            }
            if (!blocks.length && box !== root) {
              const clone = box.cloneNode(true);
              clone.querySelectorAll(excluded).forEach(x=>x.remove());
              const text = clean(clone.textContent).slice(0,30000);
              if (text) blocks.push({style:'paragraph',text});
            }
            for (const anchor of Array.from(box.querySelectorAll('a[href]')).slice(0,400)) {
              if (anchor.closest(excluded) || !visible(anchor)) continue;
              let u; try { u = new URL(anchor.getAttribute('href'), location.href); } catch { continue; }
              if (u.protocol !== 'https:' || u.username || u.password ||
                  [...u.searchParams.keys()].some(k=>/^(sesskey|token|wstoken|password|auth|code|edit|delete|action)$/i.test(k))) continue;
              if (u.pathname === location.pathname && u.searchParams.get('id') === new URL(location.href).searchParams.get('id') && u.origin === location.origin) continue;
              const label = clean(anchor.innerText || anchor.textContent || anchor.getAttribute('title') || anchor.querySelector('img')?.alt || u.hostname);
              if (!label || refSeen.has(u.href)) continue;
              refSeen.add(u.href);
              const moodle = ['moodle.tum.de','www.moodle.tum.de'].includes(u.hostname);
              if (moodle && (u.pathname.startsWith('/pluginfile.php/') || u.pathname === '/mod/resource/view.php' || u.pathname === '/mod/page/view.php')) {
                add(anchor, u.href, label);
              } else {
                references.push({title:label.slice(0,500),url:u.href});
              }
            }
            if (blocks.length || references.length) {
              const url = new URL(location.href); url.hash = 'campus-note-page';
              output.unshift({title:'Page contents',url:url.href,section:'Page contents',hidden:null,visibilityAction:null,note:{blocks,references}});
            }
          }
          if (inCourse && !isPage && path !== '/mod/folder/view.php' && path !== '/mod/resource/view.php') {
            const candidates = Array.from(root.querySelectorAll(
              '.section-summary, .summary, .sectiondescription, .section-description, [data-for="section_description"], [data-region="section-description"], .modtype_label, [data-modname="label"], [data-modtype="label"], .activity-label, .activity-altcontent, .contentwithoutlink, .course-description-item, .description-inner, .activity-description, .section .no-overflow, .course-section .no-overflow, [data-for="section"] .no-overflow'
            )).filter(el => !el.closest('nav, [role=navigation], .drawer, #course-index, .courseindex, .availabilityinfo, .editing, .activity-hidden, .hiddenactivity'));
            // Themes differ: a label may be wrapped in description-inner or
            // have no Moodle-specific class at all. Find rich prose in the
            // content section, excluding activity controls and navigation.
            for (const section of root.querySelectorAll('li.section, .course-section, [data-for="section"], .section.main')) {
              for (const el of section.querySelectorAll('p, h3, h4, h5, ul, ol, blockquote, pre')) {
                if (el.closest('nav, [role=navigation], .activityname, .activity-information, .availabilityinfo, .sectionname, .section-title, [data-for="section_title"], .editing, .activity-hidden, .hiddenactivity, .drawer')) continue;
                if (candidates.some(other => other.contains(el))) continue;
                if (clean(el.textContent).length < 12) continue;
                const parent = el.parentElement;
                if (parent && !parent.querySelector('a.aalink, .activityname, [data-action], button, form') &&
                    parent.querySelectorAll('p,h3,h4,h5,li,pre,blockquote').length > 1) candidates.push(parent);
                else candidates.push(el);
              }
            }
            // Real course activity lists are not description blocks. Keep their
            // material links as independent native rows instead of flattening them.
            const activityLink = 'a[href*="/mod/"][href*="/view.php"], a[href*="/pluginfile.php/"]';
            const usable = [...new Set(candidates)].filter(el => {
              if (el.closest('.activity:not(.modtype_label):not([data-modname="label"]):not([data-modtype="label"])')) return false;
              if (el.matches('.section, .course-section, [data-for="section"], .section.main, ul.section, .activity-list')) return false;
              if (el.querySelector('.activity, [data-for="cmitem"], .activity-item')) return false;
              // A link-only paragraph/list is already represented by the native row.
              if (el.querySelector(activityLink)) {
                const copy = el.cloneNode(true);
                copy.querySelectorAll(activityLink).forEach(a => a.remove());
                if (clean(copy.textContent).length < 12 || el.matches('ul, ol')) return false;
              }
              return true;
            });
            const boxes = usable.filter(el => !usable.some(other => other !== el && other.contains(el)));
            let n = 0;
            for (const box of boxes) {
              if (output.length >= 1000 || n >= 150) break;
              // Collapsed sections often have display:none or aria-hidden set by
              // the course UI. Their authorized text is still present in DOM.
              // Never include explicitly hidden/restricted activities.
              if (box.closest('.editing, .availabilityinfo, .activity-hidden, .hiddenactivity, .activity.hidden, .activity.stealth')) continue;
              if (selectedSection && !selectedSection.contains(box)) continue;
              const blocks = [];
              const tags = 'h1,h2,h3,h4,h5,h6,p,li,pre,blockquote';
              const elements = (box.matches(tags) ? [box] : Array.from(box.querySelectorAll(tags)))
                .filter(el => !el.closest('script,style,form,nav,.activityname,.availabilityinfo,.activity-information,.section-title,[data-for="section_title"],.activity-hidden,.hiddenactivity') &&
                  !el.querySelector(tags));
              for (const el of elements.slice(0,200)) {
                if (el.querySelector(activityLink)) {
                  const copy = el.cloneNode(true);
                  copy.querySelectorAll(activityLink).forEach(a => a.remove());
                  if (clean(copy.textContent).length < 12) continue;
                }
                const text = (el.innerText || el.textContent || '').trim().slice(0,10000);
                if (!text) continue;
                blocks.push({style:/^H[1-6]$/.test(el.tagName) ? 'heading' : el.tagName === 'LI' ? 'bullet' : el.tagName === 'PRE' ? 'code' : 'paragraph',text});
              }
              if (!blocks.length) {
                const clone = box.cloneNode(true);
                clone.querySelectorAll('script,style,form,nav,button,.activityname,.availabilityinfo,.activity-information,.section-title,[data-for="section_title"]').forEach(el => el.remove());
                const text = (clone.textContent || '').trim().slice(0,30000);
                if (text) blocks.push({style:'paragraph',text});
              }
              if (!blocks.length) continue;
              const references = [], refSeen = new Set();
              for (const a of Array.from(box.querySelectorAll('a[href]')).slice(0,100)) {
                if (a.closest('nav, .activityname, .availabilityinfo, .activity-hidden, .hiddenactivity')) continue;
                let u; try { u = new URL(a.href, location.href); } catch { continue; }
                if (u.protocol !== 'https:' || u.username || u.password ||
                    [...u.searchParams.keys()].some(k=>/^(sesskey|token|wstoken|password|auth|code)$/i.test(k)) ||
                    refSeen.has(u.href)) continue;
                if (['moodle.tum.de','www.moodle.tum.de'].includes(u.hostname) &&
                    u.pathname === '/course/section.php' &&
                    (path !== '/course/view.php' || a.closest('.section-navigation, .sectionnavigation, nav, [role=navigation]'))) continue;
                const label = clean(a.innerText || a.textContent || a.getAttribute('title') || u.hostname);
                if (!label) continue;
                if (['moodle.tum.de','www.moodle.tum.de'].includes(u.hostname) &&
                    (/^\/mod\/[a-z_]+\/view\.php$/.test(u.pathname) || u.pathname.startsWith('/pluginfile.php/'))) {
                  add(a, u.href, label);
                  continue;
                }
                refSeen.add(u.href); references.push({title:label.slice(0,500),url:u.href});
              }
              const sec = box.closest('li.section, .course-section, [data-for="section"], [id^="section-"]');
              const cm = box.closest('[data-cmid], [id^="module-"]');
              const stable = (cm?.getAttribute('data-cmid') || cm?.id || sec?.id || 'section') + '-' + n++;
              const u = new URL(location.href); u.hash = 'campus-note-' + stable;
              const title = blocks.find(b=>b.style==='heading')?.text || blocks[0].text.split('\n')[0].slice(0,100) || 'Course information';
              // Do not duplicate the heading inside its own expandable note.
              if (blocks.length === 1 && clean(blocks[0].text) === clean(title) && !references.length) {
                blocks[0].style = 'heading';
              }
              positions.set(u.href, order.get(box) ?? Number.MAX_SAFE_INTEGER);
              output.push({title,url:u.href,section:sectionName(box),hidden:null,visibilityAction:null,note:{blocks,references}});
            }
          }
          if (inCourse && !isPage) {
            output.sort((a,b) => (positions.get(a.url) ?? Number.MAX_SAFE_INTEGER) - (positions.get(b.url) ?? Number.MAX_SAFE_INTEGER));
          }
          const filters = [];
          if (!inCourse) {
            for (const [i,el] of Array.from(document.querySelectorAll('select')).entries()) {
              if (el.disabled || el.multiple) continue;
              const label = clean(Array.from(el.labels || []).map(x => x.innerText || x.textContent).join(' ') ||
                                  el.getAttribute('aria-label') || el.getAttribute('title') || el.name || el.id || el.parentElement?.innerText);
              const optionText = Array.from(el.options).map(x => clean(x.textContent)).join(' ');
              const semester = Array.from(el.options).some(o =>
                /\b(?:wi\s*se|so\s*se|wintersemester|sommersemester|winter|summer|ws|ss)\s*20\d{2}/i.test(o.textContent || ''));
              const institution = /einrichtung|institution|department|faculty|fakultät|organisation/i.test(label);
              if (!semester && !institution) continue;
              const id = 'campus-filter-' + i;
              el.dataset.campusFilterId = id;
              const options = Array.from(el.options).map((o,index) => ({index,title:o.textContent.trim(),disabled:o.disabled}))
                  .filter(o => o.title && !o.disabled).map(({index,title}) => ({index,title}));
              if (options.length) filters.push({id,title: semester ? 'Semester' : 'Institution',selected:el.selectedIndex,options});
            }
          }
          const heading = root.querySelector('h1') || document.querySelector('h1');
          const manage = document.querySelector('#coc-hiddencoursesmanagement-bottom a[href*="coc-manage=1"], #coc-hiddencoursesmanagement-top a[href*="coc-manage=1"]');
          return JSON.stringify({ title: clean(heading?.innerText || document.title) || 'Moodle', links: output, filters,
              authoritativeCourseList: !!campusList, hiddenManagementURL: manage?.href || null });
        })()
        """#
    private func scan(finalAttempt: Bool = false) async -> Bool {
        guard !resetting, let page = webView.url, isMoodle(page), !authenticationPage(page), !browsingActivity else { return true }
        guard let raw = try? await webView.evaluateJavaScript(Self.indexScript) as? String,
              let data = raw.data(using: .utf8),
              let index = try? JSONDecoder().decode(MoodlePageIndex.self, from: data),
              !Task.isCancelled, webView.url == page else {
            if finalAttempt && !Task.isCancelled && webView.url == page {
                indexReady = true
                if visibilityBusy && visibilityReloaded { pendingVisibility = nil; visibilityBusy = false; notice = "Changed in CampusStream. Moodle could not verify the change." }
            }
            return finalAttempt
        }
        var seen = Set<URL>()
        let parsed = index.links.compactMap { entry -> MoodleLink? in
            guard let url = URL(string: entry.url), isMoodle(url), seen.insert(url).inserted else { return nil }
            if url.path == "/course/section.php", url.fragment?.hasPrefix("campus-note-") != true, page.path != "/course/view.php" { return nil }
            let action = entry.visibilityAction.flatMap { URL(string: $0) }.flatMap { isMoodle($0) ? $0 : nil }
            return MoodleLink(title: entry.title, url: url, section: entry.section, hidden: entry.hidden, visibilityAction: action, note: entry.note)
        }
        if links != parsed { links = parsed }
        if filters != index.filters { filters = index.filters }
        let path = page.path
        if path == "/course/view.php" {
            var root = URLComponents(url: page, resolvingAgainstBaseURL: false)
            let courseQuery = root?.queryItems?.filter { $0.name == "id" }
            root?.queryItems = courseQuery
            root?.fragment = nil
            let courseURL = root?.url ?? page
            selectedCourseURL = courseURL
            if !index.title.isEmpty { courseTitle = index.title }
            courseRootLinks = parsed
            rootCache[courseURL] = parsed
            if let cached = courseIndexes[courseURL], indexedMaterials != cached { indexedMaterials = cached }
            // Warm the folder index once a course has loaded, before the user types.
            if !parsed.isEmpty { searchCourse() }
        } else if path.hasPrefix("/my") || (path == "/" && parsed.contains(where: \.isCourse)) {
            if selectedCourseURL != nil {
                indexTicket += 1
                courseIndexTask?.cancel(); folderWorker?.cancel(); indexing = false
                indexedMaterials = []; courseRootLinks = []
            }
            courseTitle = nil
            selectedCourseURL = nil
            absorbCourses(parsed, filters: index.filters, authoritative: index.authoritativeCourseList == true, management: index.hiddenManagementURL)
            if index.filters.contains(where: { $0.title == "Semester" }) { semesterDashboard = page }
        }
        title = courseTitle ?? "My courses"
        if path == "/course/section.php" || path == "/mod/folder/view.php" || path == "/mod/resource/view.php" {
            title = index.title
        }
        if !parsed.isEmpty || finalAttempt {
            indexReady = true
            indexURL = page
        }
        if !webPreference { nativeMode = true }
        if !parsed.isEmpty || finalAttempt {
            pageCache[page] = CachedPage(links: parsed, filters: index.filters, title: title, date: Date())
            if pageCache.count > 40, let oldest = pageCache.min(by: { $0.value.date < $1.value.date })?.key {
                pageCache.removeValue(forKey: oldest)
            }
        }
        // Stop repeated DOM scans after data is present; allow delayed semester controls.
        if finalAttempt && visibilityBusy {
            pendingVisibility = nil; visibilityBusy = false
            notice = "Moodle could not verify the visibility change."
        }
        return finalAttempt || (!parsed.isEmpty && (courseTitle != nil || index.filters.contains(where: { $0.title == "Semester" })))
    }

    func searchCourse() {
        guard let course = selectedCourseURL, !indexing, !completeIndexes.contains(course),
              !courseRootLinks.isEmpty, !resetting, !signingIn else { return }
        let roots = courseRootLinks
        if !roots.contains(where: Self.isFolder) {
            indexedMaterials = roots
            courseIndexes[course] = roots
            completeIndexes.insert(course)
            return
        }
        indexing = true
        indexTicket += 1
        let ticket = indexTicket
        indexIncomplete = false
        indexedFolderCount = 0
        let worker = MoodleFolderWorker(dataStore: dataStore)
        folderWorker = worker
        courseIndexTask = Task { [weak self] in
            guard let self else { return }
            var queue = roots.filter(Self.isFolder)
            var seenFolders = Set<URL>()
            var seenLinks = Set(roots.map(\.url))
            var found = roots
            var failures = 0
            var lastPublish = Date.distantPast
            if self.indexedMaterials.isEmpty { self.indexedMaterials = roots }
            // Only follow read-only, authorized folder and course-section links.
            // Bound requests, nesting and total result size.
            while !queue.isEmpty && seenFolders.count < 80 && found.count < 5000 && !Task.isCancelled {
                let parent = queue.removeFirst()
                guard seenFolders.insert(parent.url).inserted else { continue }
                let children: [MoodleLink]?
                if let cached = self.folderCache[parent.url] {
                    children = cached
                } else {
                    children = await worker.read(parent.url)
                    guard !Task.isCancelled, self.indexTicket == ticket, self.selectedCourseURL == course else { return }
                    if let children { self.folderCache[parent.url] = children }
                    // Avoid bursts of requests, but don't delay cached folder reads.
                    try? await Task.sleep(nanoseconds: 120_000_000)
                }
                if let children {
                    for child in children {
                        let group = parent.section == "Course materials" ? parent.title : parent.section + " / " + parent.title
                        let item = MoodleLink(title: child.title, url: child.url, section: group, note: child.note)
                        if seenLinks.insert(item.url).inserted { found.append(item) }
                        if Self.isFolder(item) && !seenFolders.contains(item.url) { queue.append(item) }
                        if found.count >= 5000 { break }
                    }
                } else { failures += 1 }
                guard !Task.isCancelled, self.indexTicket == ticket, self.selectedCourseURL == course else { return }
                if Date().timeIntervalSince(lastPublish) > 0.30 || queue.isEmpty {
                    self.indexedFolderCount = seenFolders.count
                    if self.indexedMaterials != found { self.indexedMaterials = found }
                    lastPublish = Date()
                    await Task.yield()
                }
            }
            guard !Task.isCancelled, self.indexTicket == ticket, self.selectedCourseURL == course else { return }
            if self.indexedMaterials != found { self.indexedMaterials = found }
            self.indexedFolderCount = seenFolders.count
            self.courseIndexes[course] = found
            self.indexIncomplete = failures > 0 || !queue.isEmpty
            if !self.indexIncomplete { self.completeIndexes.insert(course) }
            self.indexing = false
            self.folderWorker = nil
        }
    }
    private static func isFolder(_ item: MoodleLink) -> Bool {
        item.isFolder
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard !resetting, let url = action.request.url else { decisionHandler(.cancel); return }
        if action.targetFrame?.isMainFrame != false {
            guard allowed(url) else {
                notice = "External link blocked. Only official TUM / LRZ pages are opened inside Moodle."
                decisionHandler(.cancel); return
            }
            // File links activated in a Moodle activity use the same persistent identity.
            if action.navigationType == .linkActivated, isMoodle(url),
               url.path.hasPrefix("/pluginfile.php/") || url.path == "/mod/resource/view.php" {
                if openSavedAnnotation(url) { decisionHandler(.cancel); return }
                requestedNoteSource = url
            } else if action.navigationType == .linkActivated {
                requestedNoteSource = nil
            }
            if action.shouldPerformDownload && isMoodle(url) { decisionHandler(.download); return }
        }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard !resetting else { decisionHandler(.cancel); return }
        if navigationResponse.isForMainFrame, let response = navigationResponse.response as? HTTPURLResponse {
            let mime = (response.mimeType ?? "").lowercased()
            let attachment = (response.value(forHTTPHeaderField: "Content-Disposition") ?? "").lowercased().contains("attachment")
            if response.statusCode == 200 && isMoodle(response.url) && (mime == "application/pdf" || attachment || !navigationResponse.canShowMIMEType) {
                decisionHandler(.download); return
            }
        }
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url, allowed(url) {
            webView.load(navigationAction.request)
        }
        return nil
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        currentNavigation = navigation
        scanTask?.cancel()
        scanGeneration += 1
        loading = true
        notice = nil
        indexReady = pendingCache != nil
        if !pendingMaterial && pendingCache == nil { links = []; filters = [] }
        pendingCache = nil
        if !webPreference && !browsingActivity { nativeMode = true }
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        updateNavigation()
        if authenticationPage(webView.url) {
            startAutomaticSignIn()
            indexTicket += 1
            courseIndexTask?.cancel(); folderWorker?.cancel(); indexing = false
            pageCache.removeAll(); courseIndexes.removeAll(); completeIndexes.removeAll()
            rootCache.removeAll(); folderCache.removeAll()
            courseCatalog = []; semesterChoices = []; selectedSemester = nil; semesterInitialized = false; semesterFilter = nil
            hiddenCoursesSupported = false; verifiedCourseList = false; hiddenManagementURL = nil
            pendingVisibility = nil; visibilityBusy = false
            indexedMaterials = []; courseRootLinks = []; links = []; filters = []
            signingIn = true
            nativeMode = false
            title = "University sign-in"
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard currentNavigation == nil || navigation === currentNavigation else { return }
        loading = false
        updateNavigation()
        signingIn = authenticationPage(webView.url)
        if signingIn {
            title = "University sign-in"
            nativeMode = false
            attemptAutomaticSignIn(webView)
            return
        }
        finishAutomaticSignIn()
        if isMoodle(webView.url) {
            if !downloading { requestedNoteSource = nil }
            if browsingActivity {
                title = webView.title ?? "Moodle activity"
                nativeMode = false
            } else {
                if !webPreference { nativeMode = true }
                pendingMaterial = false
                scheduleScan()
            }
        }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loading = false; nativeMode = true; links = []; filters = []; indexReady = true
        notice = "Moodle page closed by iOS. Tap Reload to reopen it."
    }
    private func failed(_ error: Error) {
        // WebKit can report an interrupted navigation when handing off a PDF.
        // Do not turn a successful download into a visible connection error.
        let ns = error as NSError
        if downloading || (ns.domain == "WebKitErrorDomain" && ns.code == 102) || ns.code == NSURLErrorCancelled { return }
        loading = false
        if automaticSignInPending { showManualSignIn() }
        updateNavigation()
        if (error as NSError).code != NSURLErrorCancelled && (error as NSError).code != 102 {
            pendingVisibility = nil; visibilityBusy = false
            indexReady = true
            notice = "Moodle could not open this page. Check your connection or sign in again."
        }
    }
    private func updateNavigation() {
        host = webView.url?.host ?? "www.moodle.tum.de"
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        noteDownloadSources[ObjectIdentifier(download)] = requestedNoteSource ?? navigationAction.request.url
        attach(download)
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        noteDownloadSources[ObjectIdentifier(download)] = requestedNoteSource ?? navigationResponse.response.url
        attach(download)
    }
    private func attach(_ download: WKDownload) {
        guard !resetting else { download.cancel { _ in }; return }
        download.delegate = self
        transfers[ObjectIdentifier(download)] = download
        downloading = true
        loading = false
        updateNavigation()
    }
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        guard !resetting, isMoodle(response.url), (response as? HTTPURLResponse)?.statusCode == 200 else { completionHandler(nil); return }
        var safeName = URL(fileURLWithPath: suggestedFilename).lastPathComponent
        guard !safeName.isEmpty, safeName != ".", safeName != ".." else { completionHandler(nil); return }
        if response.mimeType?.lowercased() == "application/pdf", URL(fileURLWithPath: safeName).pathExtension.lowercased() != "pdf" {
            safeName += ".pdf"
        }
        let unique = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: unique, withIntermediateDirectories: true)
            let file = unique.appendingPathComponent(safeName, isDirectory: false)
            destinations[ObjectIdentifier(download)] = file
            completionHandler(file)
        } catch { completionHandler(nil) }
    }
    func downloadDidFinish(_ download: WKDownload) {
        let key = ObjectIdentifier(download)
        let file = destinations.removeValue(forKey: key)
        transfers.removeValue(forKey: key)
        downloading = !transfers.isEmpty
        guard !resetting, let file else { return }
        let item = MoodleFile(url: file, source: noteDownloadSources.removeValue(forKey: key))
        requestedNoteSource = nil
        lastFile = item
        if pendingMaterial {
            links = previousLinks; title = previousTitle; filters = previousFilters
            pendingMaterial = false; indexReady = true; nativeMode = true
        }
        preview = CampusStudyPDF.preferred(item)
        notice = nil
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let key = ObjectIdentifier(download)
        noteDownloadSources.removeValue(forKey: key)
        requestedNoteSource = nil
        if let file = destinations.removeValue(forKey: key) { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        transfers.removeValue(forKey: key)
        downloading = !transfers.isEmpty
        if pendingMaterial {
            links = previousLinks; title = previousTitle; filters = previousFilters
            pendingMaterial = false; indexReady = true; nativeMode = true
        }
        if !resetting { notice = "File download failed. Try opening the material again." }
    }
    func resetSession() async {
        guard !resetting else { return }
        resetting = true
        showManualSignIn()
        // Explicit sign-out must not silently sign the user back in.
        try? CampusUniversityAccount.shared.forget()
        cancelInlineFolders()
        scanTask?.cancel()
        scanGeneration += 1
        indexTicket += 1
        courseIndexTask?.cancel(); folderWorker?.cancel(); folderWorker = nil
        indexing = false; indexedMaterials = []; courseRootLinks = []
        pageCache.removeAll(); courseIndexes.removeAll(); completeIndexes.removeAll()
        rootCache.removeAll(); folderCache.removeAll()
        courseCatalog = []; semesterChoices = []; selectedSemester = nil; semesterInitialized = false; semesterFilter = nil
        hiddenCoursesSupported = false; verifiedCourseList = false; hiddenManagementURL = nil
        pendingVisibility = nil; visibilityBusy = false
        semesterDashboard = nil
        webView.stopLoading()
        for download in Array(transfers.values) { download.cancel { _ in } }
        transfers = [:]; destinations = [:]; noteDownloadSources = [:]; requestedNoteSource = nil; downloading = false
        links = []; filters = []; courseTitle = nil; selectedCourseURL = nil; indexURL = nil
        previousLinks = []; previousFilters = []; pendingMaterial = false
        signingIn = false; browsingActivity = false; nativeMode = true; indexReady = false
        preview = nil; lastFile = nil
        try? FileManager.default.removeItem(at: folder)
        await dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        resetting = false
        homePage()
    }
}


private struct MoodleWebSurface: NSViewRepresentable {
    let model: MoodleBrowserModel
    func makeNSView(context: Context) -> WKWebView { model.webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

// A desktop-specific workspace; the native course list and reader stay separate.
struct MacMoodleWorkspace: View {
    @ObservedObject var model: MoodleBrowserModel
    @State private var search = ""
    @State private var expandedFolders = Set<URL>()
    @ObservedObject private var readingProgress = CampusProgress.shared
    @ObservedObject private var importedPDFs = CampusImportedPDFs.shared
    @ObservedObject private var courseFlags = CampusCourseFlags.shared
    @State private var newFolderName = ""
    @State private var newFolderParent: MoodleLink?
    @State private var newFolderCourse: URL?
    @State private var creatingFolder = false
    @State private var importTarget: MoodleLink?
    @State private var importCourseURL: URL?
    @State private var pickingPDFs = false
    @State private var selectedCourseTab: URL?
    private var courseTabs: [MoodleLink] {
        guard model.courseTitle != nil else { return [] }
        let tabs = courseRoots.filter { $0.isCourseTab && !["kurs", "course"].contains($0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
        return tabs.count >= 2 ? tabs : []
    }
    private var selectedTab: MoodleLink? { courseTabs.first { $0.url == selectedCourseTab } }
    @ViewBuilder private var courseTabBar: some View {
        if !courseTabs.isEmpty {
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 6) {
                    Button("All") { selectedCourseTab = nil }
                        .buttonStyle(.bordered).tint(selectedTab == nil ? .accentColor : .secondary)
                    ForEach(courseTabs) { tab in
                        Button {
                            selectedCourseTab = tab.url
                            search = ""
                            expandedFolders.insert(tab.url)
                            if offline.online { model.loadInlineFolder(tab) }
                        } label: { Text(displayName(tab)).lineLimit(1) }
                            .buttonStyle(.bordered).tint(selectedTab?.url == tab.url ? .accentColor : .secondary)
                    }
                }.padding(.vertical, 4)
            }.accessibilityLabel("Moodle course tabs")
        }
    }
    @State private var importingDirectory = false
    private struct MaterialRename: Identifiable {
        let id = UUID()
        let item: MoodleLink
        let course: URL
    }
    @State private var renameRequest: MaterialRename?
    @State private var renameText = ""
    @State private var renameError: String?
    @State private var originalNameRequest: MaterialRename?
    @State private var showHidden = false
    @State private var confirmReset = false
    @State private var showNoteLibrary = false
    @State private var notesContext: MoodleFile?
    @StateObject private var offline = MoodleOfflineLibrary()
    @State private var studySheet: CampusStudySheet?
    @State private var studyGroups: [CampusMarkGroup]?
    @State private var studyFiles: [String: MoodleFile] = [:]
    @State private var offlineMode = false
    @State private var showExternal = false
    @State private var externalStart: UUID?
    /// Set by the window toolbar's "Hide bars" button: while a PDF is open,
    /// the CampusStream bar, the Moodle toolbar and the PDF header are hidden.
    @AppStorage("CampusMacReaderFocus") private var readerFocus = false
    /// "Hide all" in the title bar also hides the course sidebar while a PDF is open.
    @AppStorage("CampusMacSidesHidden") private var sidesHidden = false
    @State private var materialQuery = ""
    @State private var materialEverywhere = false
    @State private var offlineCourseID: String?
    @State private var syncChoice: MoodleLink?
    @State private var includeLarge = false
    @State private var removeCourse: OfflineMoodleCourse?
    @State private var materialError: String?
    @State private var movingMaterial: MoodleLink?
    private struct MaterialDeletion: Identifiable {
        let id = UUID()
        let item: MoodleLink
        let course: OfflineMoodleCourse?
        var personal: Bool { item.url.scheme == "campus-local" }
    }
    @State private var materialDeletion: MaterialDeletion?
    @State private var deletionError: String?
    @State private var checkboxSession: CampusMarkupSession?
    @State private var checkboxDocument: PDFDocument?
    @State private var checkboxMarkMode = true
    @State private var checkboxSize = 12.0
    @State private var checkboxError: String?
    @State private var checkboxDiscard = false
    @State private var checkboxReaderAnchor: URL?
    @State private var checkboxSavedURL: URL?
    @State private var markQueue: [CampusTextMarkupEdit] = []
    @State private var markSaving = false
    @State private var adoptedURL: URL?
    private var checkboxEditing: Bool { checkboxSession != nil }
    @State private var hideMaterialSidebar = false
    private let compactSidebarWidth: CGFloat = 300
    @State private var materialSidebarWidth: CGFloat = 300
    @State private var sidebarDragStart: CGFloat?
    @State private var expandedNotes: Set<String> = []
    @FocusState private var searchFocused: Bool

    private var hiddenCourseCount: Int {
        courseFlags.arrange(model.hiddenCourses, known: model.courseCatalog + offline.courses.map { MoodleLink(title: $0.title, url: $0.url, section: "My courses") }, showingHidden: true).count
    }
    /// Hidden in Moodle or in CampusStream.
    private func courseHidden(_ item: MoodleLink) -> Bool {
        item.hidden == true || courseFlags.isHidden(CampusCourseFlags.key(moodle: item.url))
    }
    /// Hides or shows a course in CampusStream at once, and on Moodle too
    /// where its course overview offers the control.
    private func setCourseHidden(_ item: MoodleLink, _ hide: Bool) {
        guard let key = CampusCourseFlags.key(moodle: item.url) else { return }
        courseFlags.setHidden(key, hide)
        if hide { courseFlags.setFeatured(key, false) }
        if item.visibilityAction != nil, let onMoodle = item.hidden, onMoodle != hide, offline.online {
            model.setHidden(item, hidden: hide)
        }
    }
    private func toggleFeatured(_ item: MoodleLink) {
        guard let key = CampusCourseFlags.key(moodle: item.url) else { return }
        let on = !courseFlags.isFeatured(key)
        courseFlags.setFeatured(key, on)
        if on { courseFlags.setHidden(key, false) }
    }
    private var currentSaved: OfflineMoodleCourse? {
        model.currentCourse.flatMap { offline.course(for: $0.url) }
    }
    private func openStudySheet(_ sheet: CampusStudySheet) {
        studyGroups = nil
        switch sheet {
        case .search:
            studyFiles = Dictionary(CampusStudyMaterials.all(offline: offline).map { ($0.source.url.path, $0.file) }, uniquingKeysWith: { a, _ in a })
        case .marks(let course):
            let items = CampusStudyMaterials.moodle(course: course.url, offline: offline)
            studyFiles = Dictionary(items.map { ($0.file.url.path, $0.file) }, uniquingKeysWith: { a, _ in a })
            Task { studyGroups = await CampusStudyScan.scan(CampusStudyMaterials.pdfs(items)) }
        case .storage: break
        }
        studySheet = sheet
    }
    private func openStudyFile(_ url: URL, page: Int?) {
        let file = studyFiles[url.path] ?? CampusStudyPDF.file(at: url)
        if let page { CampusPageRequest.request(file.url, page: page) }
        studySheet = nil
        showExternal = false
        model.preview = file
    }
    @ViewBuilder private func studySheetContent(_ sheet: CampusStudySheet) -> some View {
        switch sheet {
        case .search:
            CampusSearchAllView(sources: CampusStudyMaterials.all(offline: offline).map(\.source)) { hit in
                openStudyFile(hit.source.url, page: hit.page)
            } close: { studySheet = nil }
        case .marks(let course):
            CampusMarksView(title: course.title, groups: studyGroups) { group, entry in
                openStudyFile(group.url, page: entry.page)
            } close: { studySheet = nil }
        case .storage:
            CampusStorageView(entries: {
                CampusStudyMaterials.storage(offline: offline, lectures: [
                    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LectureDownloads", isDirectory: true),
                    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LectureStreamMac/Downloads", isDirectory: true)])
            }, note: "Removing downloads keeps your annotated PDFs, your own files and your notes.",
               close: { studySheet = nil })
        }
    }
    private var filtered: [MoodleLink] {
        let tokens = MoodleSearch.words(search)
        let baseSource: [MoodleLink]
        if model.courseTitle == nil {
            if showHidden { baseSource = model.hiddenCourses }
            else if offline.online && !model.courseCatalog.isEmpty { baseSource = model.semesterCourses }
            else {
                var seen = Set<String>()
                let cached = offline.courses.map { MoodleLink(title: $0.title, url: $0.url, section: "My courses") }
                    .filter { model.selectedSemester == nil || $0.semester == model.selectedSemester }
                let hiddenIDs = Set(model.hiddenCourses.map { offline.id(for: $0.url) })
                baseSource = (model.semesterCourses + cached).filter {
                    !hiddenIDs.contains(offline.id(for: $0.url)) && seen.insert(offline.id(for: $0.url)).inserted
                }
            }
        } else {
            let saved = currentSaved.map { offline.materialsForDisplay(in: $0) } ?? []
            var seen = Set<String>()
            let candidates: [MoodleLink]
            if !tokens.isEmpty {
                let personal = model.currentCourse.map { importedPDFs.links(course: $0.url) + importedPDFs.folders(course: $0.url, all: true) } ?? []
                candidates = model.links + model.indexedMaterials + saved + personal
            }
            else if !offline.online || model.links.isEmpty {
                // Older downloads lack page snapshots; use their grouped manifest until re-synced.
                candidates = model.links.isEmpty || currentSaved?.pages == nil ? model.links + saved : model.links
            }
            else { candidates = model.links }
            let personalRoots = tokens.isEmpty ? (model.currentCourse.map { importedPDFs.folders(course: $0.url) } ?? []) : []
            // Include received personal PDFs even when the cached Moodle folder
            // hierarchy differs between devices. grouped removes those already
            // represented inside their original expandable folder.
            let personalPDFs = tokens.isEmpty ? (model.currentCourse.map { importedPDFs.links(course: $0.url) } ?? []) : []
            baseSource = (candidates + personalRoots + personalPDFs).filter { seen.insert(offline.materialKey($0.url)).inserted }
        }
        // Featured courses first; courses hidden in CampusStream are left out
        // (or listed under Hidden courses).
        let source = model.courseTitle == nil
            ? courseFlags.arrange(baseSource, known: model.courseCatalog + offline.courses.map { MoodleLink(title: $0.title, url: $0.url, section: "My courses") },
                                  showingHidden: showHidden)
            : baseSource
        guard !tokens.isEmpty else { return source }
        return source.filter { item in
            let alias = MoodleSearch.normalized(displayName(item))
            return tokens.allSatisfy { item.searchKey.contains($0) || alias.contains($0) }
        }
            .sorted { a, b in
                let aScore = tokens.reduce(0) { $0 + (a.titleKey.contains($1) ? 1 : 0) }
                let bScore = tokens.reduce(0) { $0 + (b.titleKey.contains($1) ? 1 : 0) }
                return aScore == bScore ? a.title.localizedStandardCompare(b.title) == .orderedAscending : aScore > bScore
            }
    }
    private struct InlineRow: Identifiable {
        let item: MoodleLink
        let depth: Int
        let route: String
        var id: String { route }
    }
    private func visibleRows(_ roots: [MoodleLink]) -> [InlineRow] {
        var rows: [InlineRow] = []
        func visit(_ item: MoodleLink, depth: Int, route: String, ancestors: Set<URL>) {
            guard rows.count < 5000, depth <= 16, !ancestors.contains(item.url) else { return }
            rows.append(InlineRow(item: item, depth: depth, route: route))
            guard search.isEmpty, item.isFolder, expandedFolders.contains(item.url),
                  let children = folderChildren(item) else { return }
            var seen = Set<String>()
            for child in children where seen.insert(presentationKey(child)).inserted {
                // Older cached indexes can still contain sibling section links.
                if child.isFolder && child.url.path == "/course/section.php" { continue }
                visit(child, depth: depth + 1, route: route + "|" + child.id, ancestors: ancestors.union([item.url]))
            }
        }
        for item in roots { visit(item, depth: 0, route: item.id, ancestors: []) }
        return rows
    }
    private func toggleFolder(_ item: MoodleLink) {
        if expandedFolders.contains(item.url) { expandedFolders.remove(item.url) }
        else {
            search = ""
            expandedFolders.insert(item.url)
            if item.isPersonalFolder, let course = model.currentCourse {
                for ancestor in importedPDFs.ancestors(of: item.url, course: course.url) {
                    // Match real Moodle section URL variants already present in the course.
                    let matches = courseRoots.filter { offline.materialKey($0.url) == offline.materialKey(ancestor) }
                    expandedFolders.formUnion(matches.map(\.url))
                    expandedFolders.insert(ancestor)
                }
            }
            if !item.isPersonalFolder && offline.online && model.inlineChildren(item.url) == nil { model.loadInlineFolder(item) }
        }
    }
    private func folderChildren(_ item: MoodleLink) -> [MoodleLink]? {
        if item.isPersonalFolder {
            guard let course = model.currentCourse else { return [] }
            return importedPDFs.folders(course: course.url, parent: item.url) + importedPDFs.links(course: course.url, folder: item.url)
        }
        let local = item.isCourseTab ? [] : ownedSectionItems(item)
        let remote: [MoodleLink]?
        if let saved = currentSaved, let page = offline.page(item.url, in: saved), !offline.online { remote = page }
        else if let children = model.inlineChildren(item.url) { remote = children }
        else if let saved = currentSaved { remote = offline.page(item.url, in: saved) }
        else { remote = nil }
        let personal = model.currentCourse.map { importedPDFs.folders(course: $0.url, parent: item.url) + importedPDFs.links(course: $0.url, folder: item.url) } ?? []
        guard !local.isEmpty || remote != nil || !personal.isEmpty else { return nil }
        var seen = Set<String>()
        // Your own files first, then your own folders, then Moodle's
        // materials in Moodle's order.
        let moodle = (remote ?? local) + (remote == nil ? [] : local.filter { item in !(remote ?? []).contains(where: { presentationKey($0) == presentationKey(item) }) && item.note == nil })
        let children = personal.filter { !$0.isPersonalFolder } + personal.filter(\.isPersonalFolder) + moodle
        return children.filter { seen.insert(presentationKey($0)).inserted }
    }
    private func sectionKey(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: #"(?i)^(Einklappen|Ausklappen|Collapse|Expand)\s+"#, with: "", options: .regularExpression)
        return MoodleSearch.normalized(cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "◀◄‹«←▶►›»→ ").union(.whitespacesAndNewlines)))
    }
    /// Where one of your own files or folders can go: the course's Moodle
    /// sections and folders and your own folders, never into itself.
    private func moveTargets(for item: MoodleLink, course: MoodleLink) -> [CampusMoveTarget] {
        let personal = importedPDFs.folders(course: course.url, all: true)
        var excluded: Set<URL> = []
        if item.isPersonalFolder {
            excluded.insert(item.url)
            for folder in personal where importedPDFs.ancestors(of: folder.url, course: course.url).contains(item.url) { excluded.insert(folder.url) }
        }
        var result: [CampusMoveTarget] = []
        var seen = Set<URL>()
        func add(_ folder: MoodleLink, depth: Int) {
            guard !excluded.contains(folder.url), seen.insert(folder.url).inserted, result.count < 3000 else { return }
            result.append(CampusMoveTarget(id: folder.url.absoluteString, name: folder.title, depth: depth,
                                           symbol: folder.isPersonalFolder ? "folder.fill" : "books.vertical"))
            for child in importedPDFs.folders(course: course.url, parent: folder.url) { add(child, depth: depth + 1) }
        }
        if item.isPersonalFolder {
            result.append(CampusMoveTarget(id: "", name: "Course top level", depth: 0, symbol: "tray.full"))
        }
        for root in courseRoots where importedPDFs.canHold(root, course: course.url) { add(root, depth: 0) }
        for folder in importedPDFs.folders(course: course.url) { add(folder, depth: 0) }
        for folder in personal { add(folder, depth: 0) }
        return result
    }
    private func move(_ item: MoodleLink, to target: CampusMoveTarget, course: MoodleLink, undoable: Bool = true) {
        movingMaterial = nil
        let targets = moveTargets(for: item, course: course)
        let originID = importedPDFs.containerID(of: item.url, course: course.url, among: targets.map(\.id))
        let origin = originID.flatMap { id in id.isEmpty ? CampusMoveTarget(id: "", name: "Course top level", depth: 0, symbol: "tray.full") : targets.first { $0.id == id } }
        let folders = importedPDFs.folders(course: course.url, all: true) + courseRoots
        let destination = target.id.isEmpty ? nil : folders.first { $0.url.absoluteString == target.id }
        guard target.id.isEmpty || destination != nil else { materialError = "That folder is no longer available."; return }
        do {
            let moved = try importedPDFs.move(item, to: destination, course: course.url)
            // Keep the viewed mark with the file at its new address.
            if moved != item.url, offline.isViewed(item.url, course: course.url), !offline.isViewed(moved, course: course.url) {
                offline.toggleViewed(moved, course: course.url)
            }
            if undoable, let origin, origin.id != target.id {
                let back = MoodleLink(title: item.title, url: moved, section: item.section)
                CampusUndo.shared.offer("Moved \u{201C}" + item.title + "\u{201D}") {
                    move(back, to: origin, course: course, undoable: false)
                }
            }
            if let destination {
                search = ""
                expandedFolders.insert(destination.url)
                for ancestor in importedPDFs.ancestors(of: destination.url, course: course.url) { expandedFolders.insert(ancestor) }
            }
        } catch {
            materialError = "Could not move \u{201C}" + item.title + "\u{201D}: " + error.localizedDescription
        }
    }
    private var courseRoots: [MoodleLink] {
        let roots = model.links
        if let saved = currentSaved, roots.isEmpty {
            return offline.page(saved.url, in: saved) ?? offline.materialsForDisplay(in: saved)
        }
        return roots
    }
    private func ownedSectionItems(_ folder: MoodleLink) -> [MoodleLink] {
        guard (folder.url.path == "/course/section.php" || folder.isCourseTab), folder.isFolder else { return [] }
        let name = sectionKey(folder.title)
        guard !name.isEmpty else { return [] }
        return courseRoots.filter { item in
            !item.isCourseTab && !(item.isFolder && item.url.path == "/course/section.php") && sectionKey(item.section) == name
        }
    }
    private func renameKey(_ item: MoodleLink) -> String {
        item.url.scheme == "campus-local" ? item.url.absoluteString : offline.materialKey(item.url)
    }
    private func displayName(_ item: MoodleLink, course: URL? = nil) -> String {
        guard let course = course ?? model.currentCourse?.url, !item.isCourse, item.note == nil else { return item.title }
        return CampusMaterialNames.shared.name(renameKey(item), course: course) ?? item.title
    }
    private func requestRename(_ item: MoodleLink, course: URL) {
        renameText = displayName(item, course: course)
        renameError = nil
        renameRequest = MaterialRename(item: item, course: course)
    }
    private func saveRename(_ request: MaterialRename, reset: Bool = false) {
        do {
            try CampusMaterialNames.shared.rename(renameKey(request.item), course: request.course, name: reset ? nil : renameText)
            renameRequest = nil
        } catch { renameError = error.localizedDescription }
    }
    @ViewBuilder private func renameActions(_ item: MoodleLink, course: URL) -> some View {
        Button { requestRename(item, course: course) } label: { Label("Rename", systemImage: "pencil") }
        if displayName(item, course: course) != item.title {
            Button { originalNameRequest = MaterialRename(item: item, course: course) } label: { Label("Show original name", systemImage: "info.circle") }
            Button {
                do { try CampusMaterialNames.shared.rename(renameKey(item), course: course, name: nil) }
                catch { materialError = error.localizedDescription }
            } label: { Label("Restore original name", systemImage: "arrow.uturn.backward") }
        }
    }
    private func presentationKey(_ item: MoodleLink) -> String {
        if let note = item.note {
            return "text:" + MoodleSearch.normalized(note.searchText)
        }
        return offline.materialKey(item.url)
    }
    private var grouped: [(name: String, items: [MoodleLink])] {
        let validTabs = Set(courseTabs.map(\.url))
        var values = filtered.filter { !$0.isCourseTab || validTabs.contains($0.url) }
        if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let tab = selectedTab {
            // Keep the root row for import, rename, delete and offline controls.
            return [(name: displayName(tab), items: [tab])]
        }
        if model.courseTitle != nil && search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let folders = values.filter { $0.isFolder }
            // A material shown inside an expandable chapter must never be
            // rendered a second time at the root, even for legacy snapshots.
            let owned = Set(folders.flatMap { folder in
                (ownedSectionItems(folder) + (folderChildren(folder) ?? [])).map { presentationKey($0) }
            })
            values = values.filter { $0.isFolder || !owned.contains(presentationKey($0)) }
        }
        var seen = Set<String>()
        let names = values.map(\.section).filter { seen.insert($0).inserted }
        let groups = Dictionary(grouping: values, by: \.section)
        let ordered = names.sorted { a, b in
            if model.courseTitle != nil {
                // Your own files first, then your own folders, then Moodle's sections.
                func rank(_ name: String) -> Int {
                    let items = groups[name] ?? []
                    if items.contains(where: { $0.isPersonalFile }) { return 0 }
                    if items.contains(where: { $0.isPersonalFolder }) { return 1 }
                    return 2
                }
                let ra = rank(a), rb = rank(b)
                if ra != rb { return ra < rb }
            }
            let general = ["allgemeines", "general", "course information"]
            let ai = general.contains(a.lowercased()), bi = general.contains(b.lowercased())
            if ai != bi { return ai }
            return (names.firstIndex(of: a) ?? 0) < (names.firstIndex(of: b) ?? 0)
        }
        return ordered.map { name in
            let items = groups[name] ?? []
            let files = items.filter(\.isPersonalFile)
            let folders = items.filter(\.isPersonalFolder)
            let remaining = items.filter { !$0.isPersonalFolder && !$0.isPersonalFile }
            return (name, files + folders + remaining)
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            // Hidden while reading a PDF with "Hide bars" on.
            if !(readerFocus && model.preview != nil) {
            HStack(spacing: 10) {
                Button { showExternal = false; search = ""; offlineMode = false; offlineCourseID = nil; if offline.online { model.homePage() } else { model.showCachedHome() }; showHidden = false } label: { Label("My courses", systemImage: "books.vertical") }
                Button { showExternal.toggle(); model.preview = nil } label: {
                    Label(showExternal ? "Return to Moodle" : "External courses", systemImage: "folder")
                }
                Button {
                    showExternal = false; search = ""; offlineMode.toggle(); offlineCourseID = nil
                    if offlineMode { model.preview = nil }
                } label: { Label("Offline courses", systemImage: "arrow.down.circle") }
                if !offlineMode, let course = model.currentCourse {
                    Button { configureSync(course) } label: {
                        Label(offline.course(for: course.url) == nil ? "Download course" : "Sync course", systemImage: "arrow.triangle.2.circlepath")
                    }.disabled(offline.busy || !offline.online)
                }
                if !offlineMode && (model.courseTitle != nil || !model.nativeMode) {
                    Button {
                        search = ""
                        if !offline.online {
                            if model.title != model.courseTitle, let course = model.currentCourse, let saved = currentSaved {
                                model.showCachedCourse(course, materials: offline.page(course.url, in: saved) ?? offline.materialsForDisplay(in: saved), loadOnline: false)
                            } else { model.showCachedHome() }
                        } else if model.nativeMode { model.back() } else { model.showList() }
                    } label: { Label("Back", systemImage: "chevron.left") }
                }
                if !offlineMode && model.courseTitle == nil && model.nativeMode {
                    Menu {
                        Button("All semesters") { model.selectSemester(nil) }
                        ForEach(model.semesterChoices, id: \.self) { semester in
                            Button { model.selectSemester(semester) } label: {
                                if model.selectedSemester == semester { Label(semester, systemImage: "checkmark") }
                                else { Text(semester) }
                            }
                        }
                    } label: { Label(model.selectedSemester ?? "All semesters", systemImage: "calendar") }
                    Button {
                        search = ""; showHidden.toggle()
                    } label: {
                        Label(showHidden ? "Visible courses" : "Hidden courses (\(hiddenCourseCount))",
                              systemImage: showHidden ? "eye" : "eye.slash")
                    }
                }
                Spacer()
                if model.loading || model.visibilityBusy || model.downloading { ProgressView().controlSize(.small) }
                Button {
                    if offlineMode, let saved = offline.selected(offlineCourseID) { startSync(saved) }
                    else if !offlineMode && offline.online {
                        if let saved = currentSaved, !offline.busy { startSync(saved) }
                        model.refresh()
                    }
                } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(offlineMode && (offlineCourseID == nil || offline.busy || !offline.online))
                    .keyboardShortcut("r", modifiers: .command).help("Refresh Moodle")
                Menu {
                    Button("GoodNotes & USB sync") { notesContext = nil; showNoteLibrary = true }
                    Button("Search all materials") { openStudySheet(.search) }.keyboardShortcut("f", modifiers: [.command, .shift])
                    Button("Storage") { openStudySheet(.storage) }
                    Button("Official Moodle page") { model.showPage() }
                    Button("Manage hidden courses on Moodle") { model.manageHiddenOnWebsite() }
                    Button("Calendar") { model.calendar() }
                    if let file = model.lastFile { Button("Last opened document") { model.preview = CampusStudyPDF.preferred(file) } }
                    Divider()
                    Button("Clear Moodle session", role: .destructive) { confirmReset = true }
                } label: { Image(systemName: "ellipsis.circle") }
            }.padding(12).disabled(checkboxEditing)
            Divider()
            }
            ZStack {
                MoodleWebSurface(model: model)
                    .opacity(model.nativeMode || offlineMode || showExternal || model.automaticSignInPending ? 0 : 1)
                    .allowsHitTesting(!model.nativeMode && !offlineMode && !showExternal && !model.automaticSignInPending)
                    .accessibilityHidden(model.nativeMode || offlineMode || showExternal || model.automaticSignInPending)
                if model.automaticSignInPending && !offlineMode && !showExternal {
                    VStack(spacing: 16) {
                        ProgressView()
                        Text("Signing in securely…")
                        Button("Use manual sign-in") { model.showManualSignIn() }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if model.nativeMode || offlineMode || showExternal {
                    GeometryReader { geometry in
                        let showSidebar = !(hideMaterialSidebar || sidesHidden) || model.preview == nil
                        let maxSidebarWidth = max(220, min(520, geometry.size.width - 420))
                        HStack(spacing: 0) {
                            if showSidebar {
                                Group {
                                    if showExternal {
                                        ExternalCoursesView(onOpen: { model.preview = $0 }, onClose: { showExternal = false; externalStart = nil; model.preview = nil }, initialCourse: externalStart)
                                    } else if offlineMode { offlineBrowser }
                                    else { browser }
                                }
                                .frame(width: min(materialSidebarWidth, maxSidebarWidth))
                                .disabled(checkboxEditing)
                                Rectangle()
                                    .fill(Color.secondary.opacity(0.25))
                                    .frame(width: 1)
                                    .frame(width: 6)
                                    .contentShape(Rectangle())
                                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                        .onChanged { value in
                                            if sidebarDragStart == nil {
                                                sidebarDragStart = min(materialSidebarWidth, maxSidebarWidth)
                                            }
                                            let start = sidebarDragStart ?? compactSidebarWidth
                                            materialSidebarWidth = min(maxSidebarWidth, max(220, start + value.translation.width))
                                        }
                                        .onEnded { _ in sidebarDragStart = nil })
                                    .help("Drag to resize course sidebar")
                                    .disabled(checkboxEditing)
                            }
                            // The reader remains in one structural position across sidebar toggles.
                            reader.frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .background(Color(nsColor: .windowBackgroundColor))
                    }
                }
            }
            if !model.nativeMode && !offlineMode {
                HStack {
                    Label(model.host, systemImage: "lock.fill").foregroundStyle(.secondary)
                    Spacer()
                    Button("Return to native courses") { model.showList() }.disabled(model.signingIn)
                }.padding(10).background(.regularMaterial)
            }
        }
        .task { model.start() }
        .onChange(of: search) { _, value in
            if !offlineMode && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { model.searchCourse() }
        }
        .onChange(of: model.indexReady) { _, ready in
            if ready && !offlineMode && !search.isEmpty { model.searchCourse() }
        }
        .onChange(of: offline.online) { wasOnline, isOnline in
            if !wasOnline && isOnline && !offline.busy,
               let saved = offlineMode ? offline.selected(offlineCourseID) : currentSaved {
                startSync(saved)
            }
        }
        .alert("New personal folder", isPresented: $creatingFolder) {
            TextField("Folder name", text: $newFolderName)
            Button("Create") { createFolder() }.disabled(newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { newFolderParent = nil; newFolderCourse = nil }
        } message: { Text("This folder is private to CampusStream.") }
        .fileImporter(isPresented: $pickingPDFs, allowedContentTypes: importingDirectory ? [.folder] : [.item], allowsMultipleSelection: true) { result in
            defer { importTarget = nil; importCourseURL = nil; importingDirectory = false }
            do {
                guard let course = importCourseURL else { return }
                let files = try result.get()
                if importingDirectory {
                    try importedPDFs.importDirectories(files, course: course, parent: importTarget?.url)
                } else if let target = importTarget {
                    try importedPDFs.add(files, course: course, folder: target)
                }
                if model.currentCourse?.url == course {
                    search = ""
                    if let target = importTarget { expandedFolders.insert(target.url) }
                }
            } catch { materialError = "Import stopped: " + error.localizedDescription + " Previously imported items are retained." }
        }
        .sheet(item: $renameRequest) { request in
            VStack(alignment: .leading, spacing: 16) {
                Label(request.item.isFolder ? "Rename folder" : "Rename file", systemImage: "pencil").font(.title2.bold())
                TextField("Display name", text: $renameText).textFieldStyle(.roundedBorder)
                Text("Original name: " + request.item.title).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if request.item.url.scheme != "campus-local" {
                    Text("This changes only your personal display name. The Moodle resource and its original name remain unchanged.").font(.caption).foregroundStyle(.secondary)
                }
                if let renameError { Text(renameError).foregroundStyle(.red).font(.callout) }
                HStack {
                    Button("Cancel") { renameRequest = nil }
                    if displayName(request.item, course: request.course) != request.item.title {
                        Button("Restore original") { saveRename(request, reset: true) }
                    }
                    Spacer()
                    Button("Save") { saveRename(request) }.buttonStyle(.borderedProminent)
                        .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(24).frame(minWidth: 430)
        }
        .sheet(item: $originalNameRequest) { request in
            VStack(alignment: .leading, spacing: 16) {
                Label("Original name", systemImage: "info.circle").font(.title2.bold())
                Text(request.item.title).textSelection(.enabled)
                Text("Displayed as: " + displayName(request.item, course: request.course)).foregroundStyle(.secondary)
                Button("Done") { originalNameRequest = nil }.buttonStyle(.borderedProminent)
            }.padding(24).frame(minWidth: 380)
        }
        .sheet(item: $materialDeletion) { request in
            VStack(alignment: .leading, spacing: 16) {
                Label(request.personal ? "Delete permanently?" : "Remove local downloads?", systemImage: "trash")
                    .font(.title2.bold())
                Text(request.item.title).font(.headline)
                Text(request.personal
                    ? "This deletes the personal material, including any nested personal files and annotations, and propagates the deletion to your other updated device."
                    : "Only local Moodle downloads are removed. Moodle synchronization can restore them. Personal files and saved annotations are kept.")
                    .foregroundStyle(.secondary)
                if let deletionError { Text(deletionError).foregroundStyle(.red).font(.callout) }
                HStack {
                    Button("Cancel") { materialDeletion = nil }
                    Spacer()
                    Button(request.personal ? "Delete permanently" : "Remove downloads", role: .destructive) {
                        do {
                            if request.personal { try importedPDFs.deleteOfferingUndo(request.item.url, title: request.item.title) }
                            else if let course = request.course { try offline.removeDownloads(request.item, in: course) }
                            else { throw NSError(domain: "CampusStream.Deletion", code: 1, userInfo: [NSLocalizedDescriptionKey: "The downloaded course is no longer available."]) }
                            expandedFolders.remove(request.item.url)
                            model.preview = nil
                            materialDeletion = nil
                        } catch { deletionError = error.localizedDescription }
                    }.buttonStyle(.borderedProminent).tint(.red)
                }
            }.padding(24).frame(minWidth: 420, idealWidth: 480)
        }
        .onReceive(NotificationCenter.default.publisher(for: .campusPersonalFileMoved)) { note in
            guard let course = model.currentCourse, let old = note.userInfo?["old"] as? URL, let new = note.userInfo?["new"] as? URL,
                  offline.isViewed(old, course: course.url), !offline.isViewed(new, course: course.url) else { return }
            offline.toggleViewed(new, course: course.url)
        }
        .sheet(item: $movingMaterial) { item in
            if let course = model.currentCourse {
                CampusMoveSheet(itemName: item.title,
                                footer: item.isPersonalFolder ? "The folder moves with everything inside it, also on your other devices."
                                                              : "Choose a Moodle section or folder, or one of your own folders.",
                                targets: moveTargets(for: item, course: course)) { target in
                    move(item, to: target, course: course)
                } cancel: { movingMaterial = nil }
            }
        }
        .alert("Material unavailable", isPresented: Binding(get: { materialError != nil }, set: { if !$0 { materialError = nil } })) {
            Button("OK") { materialError = nil }
        } message: { Text(materialError ?? "") }
        .onDisappear { endCheckboxEditing() }
        .alert("Discard unsaved PDF edits?", isPresented: $checkboxDiscard) {
            Button("Discard", role: .destructive) { endCheckboxEditing() }
            Button("Keep editing", role: .cancel) {}
        } message: { Text("Your last saved PDF will remain unchanged.") }
        .alert("PDF editing", isPresented: Binding(get: { checkboxError != nil }, set: { if !$0 { checkboxError = nil } })) {
            Button("OK") { checkboxError = nil }
        } message: { Text(checkboxError ?? "") }
        .campusUndoBanner()
        .sheet(item: $studySheet) { sheet in studySheetContent(sheet) }
        .sheet(isPresented: $showNoteLibrary) {
            CampusNotesPanel(file: notesContext, onViewPDF: { chosen in
                model.preview = chosen
                showNoteLibrary = false
            }).frame(minWidth: 680, minHeight: 540)
        }
        .confirmationDialog("Clear Moodle sign-in and all local Moodle downloads?", isPresented: $confirmReset) {
            Button("Clear Moodle session", role: .destructive) {
                offline.clear(); offlineCourseID = nil; offlineMode = false
                Task { await model.resetSession() }
            }
        }
        .sheet(item: $syncChoice) { course in
            VStack(alignment: .leading, spacing: 16) {
                Text("Synchronize course").font(.title2.bold())
                Text(course.title).foregroundStyle(.secondary)
                Toggle("Include files larger than 20 MB", isOn: $includeLarge)
                Text("When disabled, large files stay listed as online-only placeholders. Files already downloaded are retained. Moodle activities that are not downloadable files also remain online-only.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Cancel") { syncChoice = nil }
                    Button("Synchronize") {
                        let large = includeLarge
                        syncChoice = nil
                        model.syncOffline(course, library: offline, includeLarge: large)
                        offlineMode = false
                        offlineCourseID = nil
                        search = ""
                        if model.currentCourse.map({ offline.id(for: $0.url) }) != offline.id(for: course.url) {
                            openItem(course)
                        }
                    }.buttonStyle(.borderedProminent).disabled(offline.busy || !offline.online)
                }
            }.padding(24).frame(width: 470)
        }
        .confirmationDialog("Remove this downloaded course and its local files?", isPresented: Binding(get: { removeCourse != nil }, set: { if !$0 { removeCourse = nil } })) {
            Button("Remove offline course", role: .destructive) {
                if let removeCourse {
                    model.preview = nil
                    offline.remove(removeCourse)
                    if offlineCourseID == removeCourse.id { offlineCourseID = nil }
                }
                removeCourse = nil
            }
        }
    }
    private func requestFolder(in parent: MoodleLink? = nil) {
        guard let course = model.currentCourse else { return }
        newFolderParent = parent; newFolderCourse = course.url; newFolderName = ""; creatingFolder = true
    }
    private func createFolder() {
        guard let course = newFolderCourse else { return }
        do {
            let folder = try importedPDFs.createFolder(newFolderName, course: course, parent: newFolderParent?.url)
            if model.currentCourse?.url == course {
                search = ""
                if let parent = newFolderParent { expandedFolders.insert(parent.url) }
                expandedFolders.insert(folder.url)
            }
        } catch { materialError = error.localizedDescription }
        newFolderParent = nil; newFolderCourse = nil
    }
    /// ••• menu of a course: downloading and updates.
    @ViewBuilder private func courseActionsMenu(_ course: MoodleLink) -> some View {
        Menu {
            Button { configureSync(course) } label: { Label(currentSaved == nil ? "Download course" : "Sync settings", systemImage: "arrow.down.circle") }
                .disabled(offline.busy || !offline.online)
            if let saved = currentSaved {
                Button { startSync(saved) } label: { Label("Check for updates", systemImage: "arrow.triangle.2.circlepath") }
                    .disabled(offline.busy || !offline.online)
            }
        } label: { Label("More", systemImage: "ellipsis.circle") }
            .menuStyle(.borderlessButton).fixedSize()
            .help("Download course, sync settings, check for updates")
    }
    private func insertSample(_ kind: CampusSampleKind, course: MoodleLink) {
        do { try importedPDFs.insertSample(kind, course: course.url) }
        catch { materialError = "Could not add the sample: " + error.localizedDescription }
    }
    /// Files the course's search bar looks through.
    private func materialSources(_ course: MoodleLink) -> [(source: CampusSearchSource, file: MoodleFile)] {
        if materialEverywhere { return CampusStudyMaterials.all(offline: offline) }
        return CampusStudyMaterials.moodle(course: course.url, offline: offline).map {
            (CampusSearchSource(title: $0.title, place: $0.place, url: $0.file.url), $0.file)
        }
    }
    /// Dropped files and folders: onto a folder row, or anywhere else in a
    /// course for its top level.
    private func importDroppedDirectories(_ urls: [URL], into folder: MoodleLink?) -> Bool {
        guard let course = model.currentCourse, !urls.isEmpty, urls.allSatisfy({ $0.isFileURL }) else { return false }
        do {
            try importedPDFs.importDropped(urls, course: course.url, folder: folder)
            search = ""
            if let folder { expandedFolders.insert(folder.url) }
            return true
        } catch {
            materialError = "Import stopped: " + error.localizedDescription + " Previously imported items are retained."
            return false
        }
    }
    private func importDirectory(into folder: MoodleLink?) {
        guard let course = model.currentCourse else { return }
        importTarget = folder
        importCourseURL = course.url
        importingDirectory = true
        pickingPDFs = true
    }
    private func importPDFs(into folder: MoodleLink) {
        guard folder.isFolder, let course = model.currentCourse else { return }
        importTarget = folder
        importCourseURL = course.url
        importingDirectory = false
        pickingPDFs = true
    }
    private func requestMaterialDeletion(_ item: MoodleLink, course: OfflineMoodleCourse?) {
        deletionError = nil
        materialDeletion = MaterialDeletion(item: item, course: course)
    }
    private func openItem(_ item: MoodleLink) {
        if let course = CampusCourseFlags.externalCourse(item.url) {
            externalStart = course
            showExternal = true
            model.preview = nil
            return
        }
        if item.url.scheme == "campus-local" {
            if let file = importedPDFs.file(item.url) { model.preview = file }
            else { materialError = "This imported file is not available on this device." }
            return
        }
        if item.isCourse {
            selectedCourseTab = nil
            search = ""; expandedNotes = []; expandedFolders = []; offlineMode = false; offlineCourseID = nil
            if let saved = offline.course(for: item.url) {
                model.showCachedCourse(item, materials: offline.page(item.url, in: saved) ?? offline.materialsForDisplay(in: saved), loadOnline: offline.online)
            } else if offline.online { model.open(item.url) }
            else { materialError = "This course has not been downloaded. Connect to the internet to open it." }
            return
        }
        if item.note != nil { return }
        if model.openSavedAnnotation(item.url) { return }
        if item.isFolder && !offline.online, let saved = currentSaved {
            if let children = offline.page(item.url, in: saved) {
                search = ""; model.showCachedFolder(item, materials: children)
                return
            }
            let prefix = item.section + " / " + item.title
            let children = saved.entries.filter { $0.section == prefix || $0.section.hasPrefix(prefix + " / ") }
            if !children.isEmpty {
                search = ""; model.showCachedFolder(item, materials: children.map { $0.link })
                return
            }
        }
        if let saved = currentSaved, let entry = offline.entry(item.url, in: saved),
           let local = offline.localURL(entry, course: saved) {
            model.openOfflineFile(local, source: item.url)
            return
        }
        guard offline.online else {
            materialError = "“\(item.title)” is not synchronized on this Mac. Connect to the internet to open it."
            return
        }
        if item.isFolder { search = "" }
        model.open(item.url)
    }
    private func openReference(_ reference: MoodleNote.Reference) {
        guard reference.url.scheme == "https", reference.url.user == nil, reference.url.password == nil else { return }
        if ["moodle.tum.de", "www.moodle.tum.de"].contains(reference.url.host?.lowercased() ?? ""),
           (reference.url.path.hasPrefix("/pluginfile.php/") || reference.url.path == "/mod/resource/view.php") {
            openItem(MoodleLink(title: reference.title, url: reference.url, section: "Course information"))
        } else {
            guard offline.online else { materialError = "This link requires an internet connection."; return }
            NSWorkspace.shared.open(reference.url)
        }
    }
    private func viewedButton(_ item: MoodleLink, course: MoodleLink) -> some View {
        let marked = offline.isViewed(item.url, course: course.url)
        return Button { offline.toggleViewed(item.url, course: course.url) } label: {
            Image(systemName: marked ? "checkmark.circle.fill" : "circle")
                .font(.title3).foregroundStyle(marked ? Color.green : Color.secondary)
        }.buttonStyle(.borderless).help(marked ? "Mark as not viewed" : "Mark as viewed")
            .accessibilityLabel(marked ? "Mark as not viewed" : "Mark as viewed")
    }
    private func noteRow(_ item: MoodleLink, note: MoodleNote) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button {
                    if expandedNotes.contains(item.id) { expandedNotes.remove(item.id) }
                    else { expandedNotes.insert(item.id) }
                } label: {
                    Label(item.title, systemImage: expandedNotes.contains(item.id) ? "chevron.right" : "chevron.down")
                        .font(.headline).foregroundStyle(.primary)
                }.buttonStyle(.plain)
                Spacer()
                if let course = model.currentCourse { viewedButton(item, course: course) }
            }
            if !expandedNotes.contains(item.id) {
                ForEach(Array(note.blocks.enumerated()), id: \.offset) { index, block in
                    if index != 0 || note.blocks.count != 1 || MoodleSearch.normalized(block.text) != MoodleSearch.normalized(item.title) {
                    if let rows = block.table, !rows.isEmpty {
                        MoodleNativeTable(rows: rows)
                    } else {
                        Text((block.style == "bullet" ? "•  " : "") + block.text)
                            .font(block.style == "heading" ? .headline : block.style == "code" ? .system(.body, design: .monospaced) : .body)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    }
                }
                ForEach(Array(note.references.enumerated()), id: \.offset) { _, reference in
                    Button { openReference(reference) } label: {
                        Label(reference.title, systemImage: "link").foregroundStyle(Color.accentColor)
                    }.buttonStyle(.plain).help(reference.url.host ?? "Open link")
                }
            }
        }.padding(.vertical, 8)
    }
    private func configureSync(_ course: MoodleLink) {
        includeLarge = offline.course(for: course.url)?.includeLarge ?? false
        syncChoice = course
    }
    private func startSync(_ saved: OfflineMoodleCourse) {
        model.syncOffline(MoodleLink(title: saved.title, url: saved.url, section: "My courses"),
                          library: offline, includeLarge: saved.includeLarge)
    }
    private func offlineCourseRow(_ saved: OfflineMoodleCourse) -> some View {
        let key = CampusCourseFlags.key(moodle: saved.url)
        let featured = courseFlags.isFeatured(key)
        return HStack {
            Button { openItem(MoodleLink(title: saved.title, url: saved.url, section: "My courses")) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(saved.title).font(.headline)
                    Text("Version \(saved.version) · \(saved.entries.filter { $0.filename != nil }.count) downloaded").font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain)
            Button { if let key { courseFlags.setFeatured(key, !featured) } } label: {
                Image(systemName: featured ? "star.fill" : "star").foregroundStyle(featured ? Color.yellow : Color.secondary)
            }.buttonStyle(.borderless).help(featured ? "Remove from Featured" : "Feature course")
            Button { removeCourse = saved } label: { Image(systemName: "trash") }.buttonStyle(.borderless).disabled(offline.busy)
        }.padding(.vertical, 5)
    }
    private var offlineBrowser: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    if offlineCourseID != nil {
                        Button { offlineCourseID = nil; search = "" } label: { Image(systemName: "chevron.left") }
                    }
                    Text(offline.selected(offlineCourseID)?.title ?? "Offline courses").font(.title2.bold())
                    Spacer()
                    Image(systemName: offline.online ? "wifi" : "wifi.slash").foregroundStyle(offline.online ? Color.secondary : Color.orange)
                }
                if let saved = offline.selected(offlineCourseID) {
                    Text("Version \(saved.version) · \(saved.entries.filter { offline.isViewed($0.url, course: saved.url) }.count)/\(saved.entries.count) viewed")
                        .font(.caption).foregroundStyle(.secondary)
                    if let checked = saved.lastChecked { Text("Last checked: \(checked.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary) }
                    HStack {
                        Button("Check for updates") { startSync(saved) }.disabled(offline.busy || !offline.online)
                        Button("Sync settings") {
                            configureSync(MoodleLink(title: saved.title, url: saved.url, section: "My courses"))
                        }.disabled(offline.busy || !offline.online)
                    }
                }
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search offline materials", text: $search).textFieldStyle(.plain)
                }.padding(9).background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                if offline.busy {
                    ProgressView(value: offline.progress)
                    Text(offline.status).font(.caption).foregroundStyle(.secondary)
                    Button("Cancel sync", role: .destructive) { offline.cancel() }
                } else if !offline.status.isEmpty {
                    Text(offline.status).font(.caption).foregroundStyle(.secondary)
                }
            }.padding(16)
            Divider()
            if let saved = offline.selected(offlineCourseID) {
                List {
                    let tokens = MoodleSearch.words(search)
                    ForEach(saved.entries.filter { item in tokens.allSatisfy { MoodleSearch.normalized(item.title + " " + item.section).contains($0) } }) { item in
                        HStack(spacing: 10) {
                            Button {
                                if let local = offline.localURL(item, course: saved) {
                                    model.openOfflineFile(local, source: item.url)
                                } else if offline.online {
                                    offlineMode = false; model.open(item.url)
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(displayName(item.link, course: saved.url)).foregroundStyle(.primary)
                                    if displayName(item.link, course: saved.url) != item.title {
                                        Label("Renamed Moodle item", systemImage: "pencil").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(item.section).font(.caption).foregroundStyle(.secondary)
                                    HStack {
                                        Image(systemName: item.filename == nil ? "icloud" : "arrow.down.circle.fill")
                                            .foregroundStyle(item.filename == nil ? Color.secondary : Color.green)
                                        Text(item.filename == nil ? (item.large ? "Large file · online only" : "Online only") : "Downloaded")
                                        if let bytes = item.bytes { Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) }
                                    }.font(.caption).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(.plain).disabled(offline.localURL(item, course: saved) == nil && !offline.online)
                            Button { offline.toggleViewed(item, in: saved) } label: {
                                Image(systemName: offline.isViewed(item.url, course: saved.url) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3).foregroundStyle(offline.isViewed(item.url, course: saved.url) ? Color.green : Color.secondary)
                            }.buttonStyle(.borderless).help(item.viewed ? "Mark as not viewed" : "Mark as viewed")
                        }.padding(.vertical, 5)
                        .contextMenu {
                            renameActions(item.link, course: saved.url)
                            if offline.localURL(item, course: saved) != nil {
                                Button("Remove download", role: .destructive) {
                                    requestMaterialDeletion(item.link, course: saved)
                                }.disabled(offline.busy)
                            }
                        }
                    }
                }.listStyle(.inset)
            } else if offline.courses.isEmpty {
                ContentUnavailableView("No downloaded courses", systemImage: "arrow.down.circle",
                    description: Text("Open a Moodle course and choose Download course."))
            } else {
                List {
                    let matching = offline.courses.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }
                    let featured = courseFlags.featuredKeys(among: matching.compactMap { CampusCourseFlags.key(moodle: $0.url) })
                        .compactMap { key in matching.first { CampusCourseFlags.key(moodle: $0.url) == key } }
                    if !featured.isEmpty {
                        Section(CampusCourseFlags.featuredSection) {
                            ForEach(featured) { saved in offlineCourseRow(saved) }
                        }
                    }
                    Section("Downloaded courses") {
                        ForEach(matching.filter { !courseFlags.isFeatured(CampusCourseFlags.key(moodle: $0.url)) }) { saved in offlineCourseRow(saved) }
                    }
                }.listStyle(.inset)
            }
        }.frame(maxHeight: .infinity)
    }

    private var browser: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                Text(model.courseTitle ?? (showHidden ? "Hidden courses" : "My courses"))
                    .font(.title2.bold()).textSelection(.enabled)
                if model.courseTitle != nil && model.title != model.courseTitle {
                    Text(model.title).font(.subheadline).foregroundStyle(.secondary)
                } else if model.courseTitle == nil {
                    Text(showHidden ? "\(hiddenCourseCount) hidden across all semesters" : "\(model.semesterCourses.count) visible courses")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if model.courseTitle == nil {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search courses", text: $search)
                            .textFieldStyle(.plain).focused($searchFocused)
                        if !search.isEmpty {
                            Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                        }
                    }.padding(9).background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                } else {
                    // The main bar searches inside the materials (full text);
                    // searching names and folders is in the ••• menu.
                    HStack {
                        Image(systemName: "doc.text.magnifyingglass").foregroundStyle(.secondary)
                        TextField(materialEverywhere ? "Search in all materials" : "Search in this course's materials", text: $materialQuery)
                            .textFieldStyle(.plain).focused($searchFocused)
                        if !materialQuery.isEmpty {
                            Button { materialQuery = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                        }
                    }.padding(9).background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    if !materialQuery.isEmpty {
                        Picker("Search in", selection: $materialEverywhere) {
                            Text("This course").tag(false)
                            Text("All materials").tag(true)
                        }.pickerStyle(.segmented).labelsHidden()
                    }
                }
                if let course = model.currentCourse {
                    courseTabBar
                    HStack(spacing: 14) {
                        Button { openStudySheet(.marks(course)) } label: { Label("Highlights", systemImage: "highlighter") }
                        Spacer()
                        courseActionsMenu(course)
                    }.buttonStyle(.borderless)
                    Button { requestFolder() } label: { Label("New folder", systemImage: "folder.badge.plus") }
                        .buttonStyle(.borderless)
                    Button { importDirectory(into: nil) } label: { Label("Import folder", systemImage: "folder.badge.plus") }
                        .buttonStyle(.borderless)
                    Menu {
                        ForEach(CampusSampleKind.allCases) { kind in
                            Button { insertSample(kind, course: course) } label: { Label(kind.title, systemImage: kind.symbol) }
                        }
                    } label: { Label("Insert sample", systemImage: "doc.badge.plus") }
                        .menuStyle(.borderlessButton).fixedSize()
                }
                // ⌘F focuses the search bar; the button itself stays out of sight.
                Button("Focus search") { searchFocused = true }
                    .keyboardShortcut("f", modifiers: .command).buttonStyle(.borderless)
                    .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
                if let saved = currentSaved {
                    HStack {
                        Label("Version \(saved.version) · \(saved.entries.filter { !$0.link.isFolder && offline.isViewed($0.url, course: saved.url) }.count)/\(saved.entries.filter { !$0.link.isFolder }.count) viewed", systemImage: "arrow.down.circle.fill")
                            .foregroundStyle(.secondary)
                        Spacer()
                    }.font(.caption)
                }
                if offline.busy {
                    ProgressView(value: offline.progress)
                    HStack {
                        Text(offline.status).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel") { offline.cancel() }
                    }
                } else if !offline.status.isEmpty && currentSaved != nil {
                    Text(offline.status).font(.caption).foregroundStyle(.secondary)
                }
                if model.indexing && offline.online {
                    HStack { ProgressView().controlSize(.small); Text("Indexing folders · \(model.indexedFolderCount) scanned") }
                        .font(.caption).foregroundStyle(.secondary)
                } else if model.indexIncomplete && model.courseTitle != nil {
                    Text("Some folder results may be incomplete.").font(.caption).foregroundStyle(.secondary)
                    Button("Retry folder indexing") { model.searchCourse() }
                }
                if let notice = model.notice, offline.online { Text(notice).font(.caption).foregroundStyle(.secondary) }
                if !offline.online { Label("Offline · downloaded files remain available", systemImage: "wifi.slash").font(.caption).foregroundStyle(.secondary) }
                if showHidden && model.courseTitle == nil {
                    Button("Manage on Moodle") { model.manageHiddenOnWebsite() }
                }
            }.padding(16)
            Divider()
            if let course = model.currentCourse, !materialQuery.isEmpty {
                List {
                    CampusMaterialSearchResults(query: materialQuery, scope: (materialEverywhere ? "all" : course.url.absoluteString),
                                                sources: { materialSources(course) }) { file, page in
                        if let page { CampusPageRequest.request(file.url, page: page) }
                        model.preview = file
                    }
                }.listStyle(.inset)
            } else if filtered.isEmpty && !model.loading && !model.indexing {
                ContentUnavailableView(search.isEmpty ? "No items" : "No results", systemImage: "books.vertical",
                    description: Text("Refresh, change the semester, or finish your university sign-in."))
            } else {
                List {
                    ForEach(grouped, id: \.name) { group in
                        Section(group.name) {
                            ForEach(visibleRows(group.items)) { row in
                                let item = row.item
                                if let note = item.note {
                                    noteRow(item, note: note).padding(.leading, CGFloat(min(row.depth, 8)) * 16)
                                } else {
                                HStack(spacing: 10) {
                                    Button { if item.isFolder { toggleFolder(item) } else { openItem(item) } } label: {
                                        HStack(spacing: 10) {
                                            if item.isFolder {
                                                Image(systemName: expandedFolders.contains(item.url) ? "chevron.down" : "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                                            }
                                            Image(systemName: item.isFolder ? "folder.fill" : item.icon)
                                                .font(.title3).foregroundStyle(item.isCourse || item.isFolder ? Color.blue : Color.orange)
                                                .frame(width: 30)
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(displayName(item)).font(.body.weight(.medium)).foregroundStyle(.primary)
                                                    .lineLimit(4)
                                    if displayName(item) != item.title && item.url.scheme != "campus-local" {
                                        Label("Renamed Moodle item", systemImage: "pencil").font(.caption).foregroundStyle(.secondary)
                                    }
                                                if item.url.scheme == "campus-local" {
                                                    Label(item.isPersonalFolder ? "Personal folder · Available offline" : "Personal file · Available offline", systemImage: item.isPersonalFolder ? "folder" : "doc.badge.plus").font(.caption).foregroundStyle(.secondary)
                                                }
                                                if courseHidden(item) { Text("Hidden course").font(.caption).foregroundStyle(.secondary) }
                                                if let saved = currentSaved, let entry = offline.entry(item.url, in: saved) {
                                                    if offline.localURL(entry, course: saved) != nil {
                                                        Label("Downloaded", systemImage: "arrow.down.circle.fill").font(.caption).foregroundStyle(.green)
                                                    } else if !item.isFolder {
                                                        Label(entry.large ? "Large file · online only" : "Online only", systemImage: "icloud").font(.caption).foregroundStyle(.secondary)
                                                    }
                                                } else if item.isCourse && offline.course(for: item.url) != nil {
                                                    Label("Available offline", systemImage: "arrow.down.circle.fill").font(.caption).foregroundStyle(.green)
                                                }
                                            }
                                            Spacer()
                                            if !item.isFolder { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary) }
                                        }.padding(.vertical, 7).contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                    if !item.isCourse, !item.isFolder, let course = model.currentCourse { viewedButton(item, course: course) }
                                    if item.isCourse && model.courseTitle == nil {
                                        let featured = courseFlags.isFeatured(CampusCourseFlags.key(moodle: item.url))
                                        let hidden = courseHidden(item)
                                        Button { toggleFeatured(item) } label: {
                                            Image(systemName: featured ? "star.fill" : "star").foregroundStyle(featured ? Color.yellow : Color.secondary)
                                        }.buttonStyle(.borderless)
                                            .help(featured ? "Remove from Featured" : "Feature course")
                                        Button { setCourseHidden(item, !hidden) } label: {
                                            Image(systemName: hidden ? "eye" : "eye.slash")
                                        }.buttonStyle(.borderless)
                                            .help(hidden ? "Show course" : "Hide course")
                                            .disabled(model.visibilityBusy)
                                    }
                                }
                                .padding(.leading, CGFloat(min(row.depth, 8)) * 16)
                                .dropDestination(for: URL.self) { urls, _ in
                                    guard model.currentCourse != nil else { return false }
                                    // Onto a folder: into it. Onto anything else: the course's top level.
                                    if item.isFolder && !item.isPageActivity && !item.isCourseTab { return importDroppedDirectories(urls, into: item) }
                                    return importDroppedDirectories(urls, into: nil)
                                }
                                .contextMenu {
                                    if !item.isCourse, item.note == nil, let course = model.currentCourse {
                                        renameActions(item, course: course.url)
                                    }
                                    if item.url.scheme == "campus-local" && (["pdf", "file"].contains(item.url.host ?? "") || item.isPersonalFolder) {
                                        if model.currentCourse != nil {
                                            Button { movingMaterial = item } label: { Label("Move to…", systemImage: "folder") }
                                        }
                                        Button(role: .destructive) {
                                            requestMaterialDeletion(item, course: nil)
                                        } label: { Label(item.isFolder ? "Delete personal folder" : "Delete personal file", systemImage: "trash") }
                                    } else if !item.isCourse, item.note == nil, let saved = currentSaved, item.url.scheme == "https",
                                              item.isFolder || offline.entry(item.url, in: saved).flatMap({ offline.localURL($0, course: saved) }) != nil {
                                        Button(role: .destructive) {
                                            requestMaterialDeletion(item, course: saved)
                                        } label: { Label(item.isFolder ? "Remove folder downloads" : "Remove download", systemImage: "trash") }
                                        .disabled(offline.busy)
                                    }
                                    if item.isFolder {
                                    if item.isPageActivity {
                                        Button("Open activity on Moodle") { model.open(item.url) }.disabled(!offline.online)
                                    } else {
                                        Button { requestFolder(in: item) } label: { Label("New folder here", systemImage: "folder.badge.plus") }
                                        Button { importPDFs(into: item) } label: { Label("Import files into folder", systemImage: "doc.badge.plus") }
                                        Button { importDirectory(into: item) } label: { Label("Import folder here", systemImage: "folder.badge.plus") }
                                    }
                                }
                                if item.isCourse {
                                        Button(offline.course(for: item.url) == nil ? "Download course" : "Synchronize course") { configureSync(item) }
                                            .disabled(offline.busy || !offline.online)
                                    }
                                    if item.isCourse && model.courseTitle == nil {
                                        let hidden = courseHidden(item)
                                        Button(courseFlags.isFeatured(CampusCourseFlags.key(moodle: item.url)) ? "Remove from Featured" : "Feature course") { toggleFeatured(item) }
                                        Button(hidden ? "Show course" : "Hide course") { setCourseHidden(item, !hidden) }
                                            .disabled(model.visibilityBusy)
                                    }
                                }
                                }
                                if item.isFolder && expandedFolders.contains(item.url) {
                            if item.isPageActivity {
                                Button { model.open(item.url) } label: { Label("Open activity on Moodle", systemImage: "globe").font(.caption) }
                                    .buttonStyle(.borderless).disabled(!offline.online)
                            } else {
                            Button { requestFolder(in: item) } label: {
                                Label("New folder here", systemImage: "folder.badge.plus").font(.caption)
                            }.buttonStyle(.borderless).padding(.leading, CGFloat(min(row.depth + 1, 8)) * 18)
                                    Button { importPDFs(into: item) } label: {
                                    Label("Import files here", systemImage: "doc.badge.plus").font(.caption)
                                }.buttonStyle(.borderless).padding(.leading, CGFloat(min(row.depth + 1, 8)) * 18)
                                Button { importDirectory(into: item) } label: {
                                    Label("Import folder here", systemImage: "folder.badge.plus").font(.caption)
                                }.buttonStyle(.borderless).padding(.leading, CGFloat(min(row.depth + 1, 8)) * 18)
                                                            }
                            if let children = folderChildren(item) {
                                        if children.isEmpty { Text("Empty folder").font(.caption).foregroundStyle(.secondary).padding(.leading, CGFloat(min(row.depth + 1, 9)) * 16) }
                                    } else if !offline.online {
                                        Text("Folder not synchronized").font(.caption).foregroundStyle(.secondary).padding(.leading, CGFloat(min(row.depth + 1, 9)) * 16)
                                    } else if model.inlineFolderFailures.contains(item.url) {
                                        Button("Retry loading folder") { model.loadInlineFolder(item) }.padding(.leading, CGFloat(min(row.depth + 1, 9)) * 16)
                                    } else {
                                        ProgressView("Loading folder…").controlSize(.small).padding(.leading, CGFloat(min(row.depth + 1, 9)) * 16)
                                    }
                                }
                            }
                        }
                    }
                }.listStyle(.inset)
                // Drops on empty space in a course go to its top level.
                .dropDestination(for: URL.self) { urls, _ in
                    guard model.currentCourse != nil else { return false }
                    return importDroppedDirectories(urls, into: nil)
                }
            }
        }.frame(maxHeight: .infinity)
        .onChange(of: model.courseTitle) { _, _ in materialQuery = "" }
    }
    private func beginCheckboxEditing(_ file: MoodleFile) {
        do {
            let session = try CampusMarkupSession.begin(file)
            guard let doc = PDFDocument(url: session.url), !doc.isLocked, doc.pageCount > 0 else {
                session.cleanUp()
                throw NSError(domain: "CampusStream.PDFForm", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not open the working PDF."])
            }
            checkboxReaderAnchor = checkboxSavedURL == file.id ? checkboxReaderAnchor ?? file.id : file.id
            checkboxDocument = doc
            checkboxSession = session
            checkboxMarkMode = true
        } catch { checkboxError = error.localizedDescription }
    }
    private func endCheckboxEditing() {
        checkboxDocument = nil
        checkboxSession?.cleanUp()
        checkboxSession = nil
    }
    private func saveCheckboxEditing() {
        guard let session = checkboxSession, let doc = checkboxDocument else { return }
        do {
            NSApp.keyWindow?.makeFirstResponder(nil)
            let edited = session.url.deletingLastPathComponent().appendingPathComponent("Filled.pdf")
            guard doc.write(to: edited) else {
                throw NSError(domain: "CampusStream.PDFForm", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not write the edited PDF."])
            }
            let saved = try session.save(edited)
            checkboxSavedURL = saved.id
            model.preview = saved
            endCheckboxEditing()
        } catch { checkboxError = error.localizedDescription }
    }
    /// Saves highlights into the annotated version in the background while
    /// the reader stays where it is. Marks made during a save are batched.
    private func saveTextMarkup(_ edits: [CampusTextMarkupEdit]) {
        markQueue.append(contentsOf: edits)
        flushTextMarkup()
    }
    private func flushTextMarkup() {
        guard !markSaving, !markQueue.isEmpty, checkboxSession == nil, let source = model.preview else { return }
        let edits = markQueue
        markQueue = []
        markSaving = true
        Task { @MainActor in
            defer { markSaving = false; flushTextMarkup() }
            do {
                let session = try CampusMarkupSession.begin(source)
                defer { session.cleanUp() }
                let input = session.url
                let output = input.deletingLastPathComponent().appendingPathComponent("Highlighted.pdf")
                try await Task.detached(priority: .userInitiated) {
                    try CampusTextMarkupEdit.apply(edits, source: input, target: output)
                }.value
                let saved = try session.save(output)
                adoptedURL = saved.url
                // Keep the same reader so the page and zoom stay where they are.
                checkboxReaderAnchor = checkboxSavedURL == source.id ? checkboxReaderAnchor ?? source.id : source.id
                checkboxSavedURL = saved.id
                if model.preview?.id == source.id { model.preview = saved }
            } catch {
                checkboxError = "The highlight could not be saved: " + error.localizedDescription
            }
        }
    }
    private var reader: some View {
        VStack(spacing: 0) {
            if let file = model.preview {
                if !readerFocus {
                HStack {
                    Button {
                        if sidesHidden { sidesHidden = false; hideMaterialSidebar = false; return }
                        if hideMaterialSidebar {
                            materialSidebarWidth = compactSidebarWidth
                            sidebarDragStart = nil
                        }
                        hideMaterialSidebar.toggle()
                    } label: {
                        Image(systemName: "sidebar.left")
                    }.help(hideMaterialSidebar ? "Show course sidebar" : "Hide course sidebar").disabled(checkboxEditing)
                    Image(systemName: "doc.richtext").foregroundStyle(.secondary)
                    Text(file.readerTitle).font(.headline).lineLimit(1).textSelection(.enabled)
                    Spacer()
                    if checkboxEditing {
                        Picker("Mode", selection: $checkboxMarkMode) {
                            Text("PDF form").tag(false)
                            Text("Checkmarks").tag(true)
                        }.pickerStyle(.segmented).frame(maxWidth: 200)
                        if checkboxMarkMode {
                            Slider(value: $checkboxSize, in: 8...30, step: 1)
                                .frame(width: 80).help("Checkmark size")
                        }
                        Button("Cancel") { checkboxDiscard = true }
                        Button("Save") { saveCheckboxEditing() }.buttonStyle(.borderedProminent)
                    } else if file.url.pathExtension.lowercased() == "pdf" {
                        let alternate = CampusStudyPDF.alternate(file)
                        Button {
                            if let alternate { model.preview = alternate }
                        } label: {
                            Label(file.isAnnotation ? "View original" : "View annotated",
                                  systemImage: file.isAnnotation ? "doc" : "doc.badge.ellipsis")
                        }
                        .disabled(alternate == nil)
                        .help(alternate == nil ? "The other PDF version is not available on this Mac yet." : "Switch PDF version")
                        .id(importedPDFs.revision)
                        Button { beginCheckboxEditing(file) } label: { Label("Fill / tick", systemImage: "checkmark.square") }
                        Button { notesContext = file; showNoteLibrary = true } label: { Label("GoodNotes", systemImage: "square.and.pencil") }
                    }
                    if !checkboxEditing {
                        ShareLink(item: file.url)
                        Button { NSWorkspace.shared.open(file.url) } label: { Image(systemName: "arrow.up.right.square") }.help("Open in default Mac application")
                        Button { model.preview = nil } label: { Image(systemName: "xmark.circle.fill") }.help("Close document")
                    }
                }.padding(12)
                Divider()
                }
                if file.url.pathExtension.lowercased() == "pdf" {
                    MoodlePDFReader(url: file.url, editingDocument: checkboxDocument,
                                    markMode: checkboxEditing && checkboxMarkMode, markSize: CGFloat(checkboxSize),
                                    onTextMarkup: checkboxEditing ? nil : { saveTextMarkup($0) },
                                    adoptedURL: adoptedURL)
                        .id(checkboxSavedURL == file.id ? checkboxReaderAnchor ?? file.id : file.id)
                } else if CampusNoteFormat.isNote(file.url) {
                    CampusNoteDocumentView(url: file.url).id(file.id)
                } else if CampusTextFile.isText(file.url) {
                    CampusTextDocumentView(url: file.url).id(file.id)
                } else {
                    VStack(spacing: 16) {
                        Image(systemName: "doc").font(.system(size: 48)).foregroundStyle(.secondary)
                        Text(file.url.lastPathComponent).font(.headline).textSelection(.enabled)
                        Button("Open in default app") { NSWorkspace.shared.open(file.url) }.buttonStyle(.borderedProminent)
                        ShareLink(item: file.url) { Label("Save or share file", systemImage: "square.and.arrow.up") }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "doc.richtext").font(.system(size: 58, weight: .light)).foregroundStyle(.secondary)
                    Text("Study materials").font(.title2.bold())
                    Text("Choose a course and open a PDF to read it here.").foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

// The indexer has its own WebKit surface and the same authenticated session.
// It never replaces the visible course page or opens files, submits forms or signs in.
@MainActor private final class MoodleFolderWorker: NSObject, WKNavigationDelegate {
    private let web: WKWebView
    private let fresh: Bool
    private var pending: CheckedContinuation<Bool, Never>?
    private var timeout: Task<Void, Never>?
    private var expected: WKNavigation?
    init(dataStore: WKWebsiteDataStore, fresh: Bool = false) {
        self.fresh = fresh
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        config.mediaTypesRequiringUserActionForPlayback = .all
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        super.init()
        web.navigationDelegate = self
    }
    private func allowed(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              ["moodle.tum.de", "www.moodle.tum.de"].contains(url.host?.lowercased() ?? "") else { return false }
        let allowedPaths = fresh ? ["/course/view.php", "/mod/folder/view.php", "/course/section.php", "/mod/resource/view.php", "/mod/page/view.php"] : ["/course/view.php", "/mod/folder/view.php", "/course/section.php", "/mod/page/view.php"]
        guard allowedPaths.contains(url.path),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.contains(where: { $0.name == "id" && Int($0.value ?? "") != nil }),
              !items.contains(where: { ["sesskey", "edit", "action", "delete"].contains($0.name.lowercased()) }) else { return false }
        return true
    }
    func read(_ url: URL) async -> [MoodleLink]? {
        guard allowed(url), !Task.isCancelled else { return nil }
        let loaded = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            pending = continuation
            expected = web.load(URLRequest(url: url, cachePolicy: fresh ? .reloadIgnoringLocalCacheData : .returnCacheDataElseLoad, timeoutInterval: 20))
            timeout = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
                self?.cancel()
            }
        }
        guard loaded, !Task.isCancelled, allowed(web.url) else { return nil }
        if fresh || url.path == "/mod/page/view.php" {
            // Avoid treating a sign-in or permission error page as an empty course.
            let valid = try? await web.evaluateJavaScript("!document.querySelector('form#login, input[type=password], .errorbox, [data-rel=fatalerror]') && !!document.querySelector('#region-main, main')") as? Bool
            guard valid == true else { return nil }
        }
        let readingTab = url.path == "/course/view.php" &&
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "section" }) == true
        let script = readingTab ? MoodleBrowserModel.indexScript.replacingOccurrences(of: "const tabPage = false;", with: "const tabPage = true;") : MoodleBrowserModel.indexScript
        // Moodle folder trees can be created shortly after navigation completes.
        for delay: UInt64 in [0, 350_000_000] {
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard !Task.isCancelled else { return nil }
            if let raw = try? await web.evaluateJavaScript(script) as? String,
               let data = raw.data(using: .utf8),
               let index = try? JSONDecoder().decode(MoodlePageIndex.self, from: data) {
                let children = index.links.compactMap { link -> MoodleLink? in
                    guard let u = URL(string: link.url), u.scheme == "https",
                          ["moodle.tum.de", "www.moodle.tum.de"].contains(u.host?.lowercased() ?? ""),
                          u.user == nil, u.password == nil, u.port == nil || u.port == 443 else { return nil }
                    if link.section == "Course tabs" && readingTab { return nil }
                    if u.path == "/course/section.php", u.fragment?.hasPrefix("campus-note-") != true, url.path != "/course/view.php" || readingTab { return nil }
                    return MoodleLink(title: link.title, url: u, section: link.section, note: link.note)
                }
                if !children.isEmpty { return children }
                if delay > 0 { return url.path == "/mod/page/view.php" ? nil : children }
            }
        }
        return nil
    }
    func cancel() {
        web.stopLoading()
        finish(false)
    }
    private func finish(_ success: Bool) {
        timeout?.cancel(); timeout = nil
        let continuation = pending; pending = nil; expected = nil
        continuation?.resume(returning: success)
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.targetFrame?.isMainFrame == false { decisionHandler(.cancel); return }
        decisionHandler(allowed(action.request.url) && action.request.httpMethod == "GET" ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard response.isForMainFrame, allowed(response.response.url),
              (response.response as? HTTPURLResponse)?.statusCode == 200,
              response.response.mimeType == "text/html" else { decisionHandler(.cancel); return }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if navigation === expected { finish(true) }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if navigation === expected { finish(false) }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if navigation === expected { finish(false) }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(false) }
}


private struct MoodlePDFReader: View {
    let url: URL
    let editingDocument: PDFDocument?
    let markMode: Bool
    let markSize: CGFloat
    var onTextMarkup: (([CampusTextMarkupEdit]) -> Void)? = nil
    /// A file saved from this very view (highlights); not reloaded, so the
    /// position stays where it is.
    var adoptedURL: URL? = nil
    @StateObject private var marker = CampusSelectionMarker()
    @State private var markGroups: [CampusMarkGroup]?
    @State private var showingMarks = false
    @State private var document: PDFDocument?
    @State private var page = 1
    @State private var count = 0
    @State private var showSearch = false
    @State private var query = ""
    @State private var matches: [PDFSelection] = []
    @State private var selectedMatch = 0
    @State private var searching = false
    @State private var limited = false
    @State private var target: PDFSelection?
    @State private var targetRevision = 0
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let document = editingDocument ?? document, document.pageCount > 0 {
                if showSearch {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Find in document", text: $query)
                            .textFieldStyle(.roundedBorder)
                            .focused($searchFocused)
                            
                            .onSubmit { searchFocused = false; if !matches.isEmpty { jump(0) } }
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.accessibilityLabel("Clear search")
                        }
                        Button("Cancel") {
                            searchFocused = false
                            query = ""; showSearch = false; matches = []; target = nil
                            targetRevision += 1
                        }
                    }.padding(12).background(.regularMaterial)
                }
                MoodlePDFSurface(document: document, page: $page, selection: target, revision: targetRevision,
                                 markMode: markMode, markSize: markSize,
                                 marker: marker, onTextMarkup: editingDocument == nil ? onTextMarkup : nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack(spacing: 16) {
                    if showSearch {
                        Button { jump(selectedMatch - 1) } label: { Image(systemName: "chevron.up") }
                            .disabled(matches.isEmpty).accessibilityLabel("Previous match")
                        Spacer()
                        if searching { ProgressView().controlSize(.small); Text("Searching…").font(.caption) }
                        else if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { Text("Find text").font(.subheadline) }
                        else if matches.isEmpty { Text("No matches").font(.subheadline) }
                        else { Text("\(selectedMatch + 1) of \(matches.count)\(limited ? "+" : "") matches").font(.subheadline.monospacedDigit()) }
                        Spacer()
                        Button { jump(selectedMatch + 1) } label: { Image(systemName: "chevron.down") }
                            .disabled(matches.isEmpty).accessibilityLabel("Next match")
                    } else if marker.hasSelection {
                        // Text is selected: mark it without leaving reading mode.
                        // ⌃A highlight, ⌃S underline, ⌃D strike through, ⌃Q remove:
                        // the same keys on English and German keyboards.
                        ForEach(CampusTextMarkupKind.allCases, id: \.self) { kind in
                            let key: KeyEquivalent = kind == .highlight ? "a" : kind == .underline ? "s" : "d"
                            Button { marker.mark(kind) } label: { Label(kind.title, systemImage: kind.symbol) }
                                .keyboardShortcut(key, modifiers: .control)
                                .help(kind.title + " (⌃" + String(key.character).uppercased() + ")")
                        }
                        Button(role: .destructive) { marker.removeMarksInSelection() } label: { Label("Remove marks", systemImage: "eraser") }
                            .keyboardShortcut("q", modifiers: .control)
                            .help("Remove marks (⌃Q)")
                            .opacity(marker.selectionHasMarks ? 1 : 0)
                            .disabled(!marker.selectionHasMarks)
                            .accessibilityHidden(!marker.selectionHasMarks)
                        Spacer()
                        Picker("Colour", selection: $marker.colorName) {
                            ForEach(CampusMarkerColor.all) { value in Text(value.name).tag(value.name) }
                        }.frame(maxWidth: 160)
                    } else {
                        Text("Page \(page) of \(count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
                        CampusReaderStudyButtons(marker: marker, page: page) {
                            markGroups = [CampusMarkGroup(title: url.deletingPathExtension().lastPathComponent, url: url,
                                                          entries: CampusStudyScan.entries(in: document))]
                            showingMarks = true
                        }
                        Button {
                            showSearch = true
                            searchFocused = true
                        } label: { Label("Find", systemImage: "magnifyingglass") }.accessibilityLabel("Find in document")
                    }
                }.padding().background(.bar)
            } else {
                ContentUnavailableView("Unable to display PDF", systemImage: "doc.badge.ellipsis",
                    description: Text("Use Share to open the file in another PDF reader."))
            }
        }
        .task(id: url) {
            if let requested = CampusPageRequest.take(url) { marker.pendingPage = requested }
            if url == adoptedURL, document != nil { marker.applyPendingPage(); return }
            let loaded = PDFDocument(url: url)
            document = loaded
            count = loaded?.pageCount ?? 0
            matches = []; target = nil; targetRevision += 1
        }
        .modifier(CampusReaderStudySheets(url: url, page: page, marker: marker, groups: $markGroups, showingMarks: $showingMarks))
        .task(id: query) { await find(query) }
    }

    private func jump(_ index: Int) {
        guard !matches.isEmpty else { return }
        selectedMatch = (index % matches.count + matches.count) % matches.count
        target = matches[selectedMatch]
        targetRevision += 1
    }
    // Search page-by-page, yielding between pages; cancel stale queries.
    // This uses the PDF's text layer, never uploads or OCRs lecture material.
    @MainActor private func find(_ text: String) async {
        matches = []; target = nil; targetRevision += 1; selectedMatch = 0; limited = false
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard showSearch, !needle.isEmpty, let document else { searching = false; return }
        searching = true
        do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
        var found: [PDFSelection] = []
        var hitLimit = false
        for index in 0..<document.pageCount {
            guard !Task.isCancelled else { return }
            if let pdfPage = document.page(at: index), let string = pdfPage.string as NSString? {
                var location = 0
                while location < string.length {
                    let range = string.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive],
                        range: NSRange(location: location, length: string.length - location))
                    if range.location == NSNotFound || range.length == 0 { break }
                    if let selection = pdfPage.selection(for: range) { found.append(selection) }
                    location = NSMaxRange(range)
                    if found.count >= 3000 { hitLimit = true; break }
                }
            }
            if hitLimit { break }
            if index % 4 == 0 { await Task.yield() }
        }
        guard !Task.isCancelled, query == text else { return }
        matches = found; limited = hitLimit; searching = false
        if !found.isEmpty { jump(0) }
    }
}

/// Runs a closure from an AppKit menu item.
private final class CampusMenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func perform(_ sender: Any?) { run() }
    static func item(_ title: String, symbol: String? = nil, _ run: @escaping () -> Void) -> NSMenuItem {
        let action = CampusMenuAction(run)
        let item = NSMenuItem(title: title, action: #selector(perform(_:)), keyEquivalent: "")
        item.target = action
        item.representedObject = action   // keeps the target alive
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }
}

/// Adds Highlight, Underline, Strike through and Remove to the right-click menu.
private final class CampusReadingPDFView: PDFView {
    weak var marker: CampusSelectionMarker?
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        guard let marker, marker.enabled else { return menu }
        var items: [NSMenuItem] = []
        let point = convert(event.locationInWindow, from: nil)
        if let text = currentSelection?.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            for kind in CampusTextMarkupKind.allCases {
                items.append(CampusMenuAction.item(kind.title, symbol: kind.symbol) { [weak marker] in marker?.mark(kind) })
            }
            let colors = NSMenu()
            for value in CampusMarkerColor.all {
                let item = CampusMenuAction.item(value.name) { [weak marker] in marker?.colorName = value.name }
                item.state = value.name == marker.colorName ? .on : .off
                colors.addItem(item)
            }
            let colorItem = NSMenuItem(title: "Marker colour", action: nil, keyEquivalent: "")
            colorItem.submenu = colors
            items.append(colorItem)
            if !marker.marksInSelection().isEmpty {
                items.append(CampusMenuAction.item("Remove marks", symbol: "eraser") { [weak marker] in marker?.removeMarksInSelection() })
            }
        } else if let hit = marker.mark(at: point), let kind = CampusTextMarkupKind.of(hit.0) {
            let mark = hit.0, page = hit.1
            items.append(CampusMenuAction.item((mark.contents ?? "").isEmpty ? "Add note…" : "Edit note…", symbol: "text.bubble") { [weak marker] in
                marker?.beginNote(mark, on: page)
            })
            items.append(CampusMenuAction.item(kind.removeTitle, symbol: "eraser") { [weak marker] in marker?.remove(mark, on: page) })
        }
        guard !items.isEmpty else { return menu }
        items.append(.separator())
        for (offset, item) in items.enumerated() { menu.insertItem(item, at: offset) }
        return menu
    }
}

private struct MoodlePDFSurface: NSViewRepresentable {
    let document: PDFDocument
    @Binding var page: Int
    let selection: PDFSelection?
    let revision: Int
    let markMode: Bool
    let markSize: CGFloat
    let marker: CampusSelectionMarker
    let onTextMarkup: (([CampusTextMarkupEdit]) -> Void)?
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeNSView(context: Context) -> PDFView {
        let view = CampusReadingPDFView()
        view.marker = marker
        marker.view = view
        marker.onEdits = markMode ? nil : onTextMarkup
        context.coordinator.selectionObserver = NotificationCenter.default.addObserver(
            forName: .PDFViewSelectionChanged, object: view, queue: .main
        ) { [weak marker] _ in
            MainActor.assumeIsolated { marker?.selectionChanged() }
        }
        view.backgroundColor = .windowBackgroundColor
        view.document = document
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.autoScales = true
        let tick = NSClickGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tick(_:)))
        tick.isEnabled = markMode
        view.addGestureRecognizer(tick)
        context.coordinator.tickGesture = tick
        context.coordinator.pdfView = view
        context.coordinator.observer = NotificationCenter.default.addObserver(
            forName: .PDFViewPageChanged, object: view, queue: .main
        ) { [weak view, weak coordinator = context.coordinator] _ in
            guard let view, let current = view.currentPage, let doc = view.document else { return }
            let number = doc.index(for: current) + 1
            DispatchQueue.main.async { if coordinator?.parent.page != number { coordinator?.parent.page = number } }
        }
        return view
    }
    func updateNSView(_ view: PDFView, context: Context) {
        context.coordinator.parent = self
        marker.view = view
        marker.onEdits = markMode ? nil : onTextMarkup
        (view as? CampusReadingPDFView)?.marker = marker
        context.coordinator.tickGesture?.isEnabled = markMode
        if view.document !== document {
            let oldIndex = view.currentPage.flatMap { view.document?.index(for: $0) } ?? max(0, page - 1)
            let position = view.currentDestination?.point
            let zoom = view.scaleFactor
            let automatic = view.autoScales
            view.document = document
            view.autoScales = automatic
            if !automatic && zoom.isFinite { view.scaleFactor = min(view.maxScaleFactor, max(view.minScaleFactor, zoom)) }
            if let newPage = document.page(at: min(max(0, oldIndex), max(0, document.pageCount - 1))) {
                if let position, position.x.isFinite, position.y.isFinite {
                    view.go(to: PDFDestination(page: newPage, at: position))
                } else { view.go(to: newPage) }
            }
            marker.refreshBookmarks()
        }
        marker.applyPendingPage()
        guard context.coordinator.appliedRevision != revision else { return }
        context.coordinator.appliedRevision = revision
        if let selection {
            selection.color = NSColor.systemYellow.withAlphaComponent(0.65)
            view.highlightedSelections = [selection]
            view.setCurrentSelection(selection, animate: false)
            view.go(to: selection)
        } else {
            view.highlightedSelections = nil
            view.clearSelection()
        }
    }
    static func dismantleNSView(_ view: PDFView, coordinator: Coordinator) {
        if let observer = coordinator.observer { NotificationCenter.default.removeObserver(observer) }
        coordinator.observer = nil
        if let observer = coordinator.selectionObserver { NotificationCenter.default.removeObserver(observer) }
        coordinator.selectionObserver = nil
    }
    @MainActor final class Coordinator: NSObject {
        var parent: MoodlePDFSurface
        var observer: NSObjectProtocol?
        var selectionObserver: NSObjectProtocol?
        var appliedRevision = -1
        weak var pdfView: PDFView?
        weak var tickGesture: NSClickGestureRecognizer?
        init(parent: MoodlePDFSurface) { self.parent = parent; super.init() }
        @objc func tick(_ gesture: NSClickGestureRecognizer) {
            guard gesture.state == .ended, parent.markMode, let pdfView else { return }
            CampusPDFCheckInk.toggle(in: pdfView, at: gesture.location(in: pdfView), size: parent.markSize)
        }
    }
}

private struct MoodleNativeTable: View {
    let rows: [[String]]
    private var columns: Int { min(16, rows.map(\.count).max() ?? 0) }
    var body: some View {
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(0..<columns, id: \.self) { col in
                            Text(col < row.count ? row[col] : "")
                                .font(index == 0 ? .subheadline.bold() : .subheadline)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(width: col == 0 ? 105 : 230, alignment: .leading)
                                .padding(8)
                                .background(index == 0 ? Color.secondary.opacity(0.13) : Color.clear)
                                .overlay(alignment: .trailing) { Rectangle().fill(Color.secondary.opacity(0.2)).frame(width: 1) }
                        }
                    }
                    Divider()
                }
            }.overlay(Rectangle().stroke(Color.secondary.opacity(0.2), lineWidth: 1))
        }
    }
}


@MainActor private enum CampusPDFCheckInk {
    static let marker = "CampusStream vector checkmark v1"
    static func toggle(in view: PDFView, at point: CGPoint, size: CGFloat) {
        guard let page = view.page(for: point, nearest: false) else { return }
        let p = view.convert(point, to: page)
        if let old = page.annotations.reversed().first(where: {
            $0.contents == marker && $0.bounds.insetBy(dx: -3, dy: -3).contains(p)
        }) {
            page.removeAnnotation(old)
            view.annotationsChanged(on: page)
            return
        }
        // Do not cover a native widget with ink; use PDF form mode for those.
        guard !page.annotations.contains(where: { $0.type == "Widget" && $0.bounds.contains(p) }) else { return }
        let r = CGRect(x: p.x - size / 2, y: p.y - size / 2, width: size, height: size)
        guard page.bounds(for: .cropBox).contains(r) else { return }
        let mark = PDFAnnotation(bounds: r, forType: .ink, withProperties: nil)
        mark.contents = marker
        mark.shouldPrint = true
        let border = PDFBorder()
        border.lineWidth = max(1.2, size * 0.13)
        mark.border = border
        #if os(macOS)
        mark.color = NSColor(red: 0.03, green: 0.30, blue: 0.80, alpha: 1)
        let path = NSBezierPath()
        #else
        mark.color = UIColor(red: 0.03, green: 0.30, blue: 0.80, alpha: 1)
        let path = UIBezierPath()
        #endif
        path.move(to: CGPoint(x: size * 0.16, y: size * 0.47))
        #if os(macOS)
        path.line(to: CGPoint(x: size * 0.40, y: size * 0.23))
        path.line(to: CGPoint(x: size * 0.84, y: size * 0.77))
        #else
        path.addLine(to: CGPoint(x: size * 0.40, y: size * 0.23))
        path.addLine(to: CGPoint(x: size * 0.84, y: size * 0.77))
        #endif
        mark.add(path)
        page.addAnnotation(mark)
        view.annotationsChanged(on: page)
    }
}



enum CampusStudySheet: Identifiable {
    case search, storage
    case marks(MoodleLink)
    var id: String {
        switch self {
        case .search: return "search"
        case .storage: return "storage"
        case .marks(let course): return "marks." + course.url.absoluteString
        }
    }
}


/// Bookmark and overview buttons in the reader's bottom bar (kept apart so
/// the reader's body stays small enough for the type checker).
private struct CampusReaderStudyButtons: View {
    @ObservedObject var marker: CampusSelectionMarker
    let page: Int
    let showOverview: () -> Void
    var body: some View {
        if marker.enabled {
            // ⌘Z / ⇧⌘Z undo and redo marks, notes and bookmarks. Disabled
            // when there is nothing to undo, so text fields keep their own undo.
            Button("Undo mark") { marker.undo() }.keyboardShortcut("z", modifiers: .command)
                .disabled(!marker.canUndo).frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            Button("Redo mark") { marker.redo() }.keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!marker.canRedo).frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            let marked = marker.bookmarkedPages.contains(page - 1)
            Button { marker.toggleBookmark(page: page - 1) } label: {
                Label(marked ? "Remove bookmark" : "Bookmark page", systemImage: marked ? "bookmark.fill" : "bookmark")
            }.labelStyle(.iconOnly).accessibilityLabel(marked ? "Remove bookmark" : "Bookmark this page")
            .contextMenu {
                Button { marker.beginBookmarkName(page: page - 1) } label: {
                    Label(marked ? "Rename bookmark…" : "Bookmark with a name…", systemImage: "pencil")
                }
                if marked {
                    Button(role: .destructive) { marker.toggleBookmark(page: page - 1) } label: { Label("Remove bookmark", systemImage: "bookmark.slash") }
                }
            }
            Button(action: showOverview) { Label("Highlights and bookmarks", systemImage: "list.bullet.rectangle") }
                .labelStyle(.iconOnly).accessibilityLabel("Highlights and bookmarks")
        }
    }
}

/// Reading position, the overview sheet and the note editor of the reader.
private struct CampusReaderStudySheets: ViewModifier {
    let url: URL
    let page: Int
    @ObservedObject var marker: CampusSelectionMarker
    @Binding var groups: [CampusMarkGroup]?
    @Binding var showingMarks: Bool
    private var namingBookmark: Binding<Bool> {
        Binding(get: { marker.bookmarkNamePage != nil }, set: { if !$0 { marker.bookmarkNamePage = nil } })
    }
    private var editingNote: Binding<Bool> {
        Binding(get: { marker.noteTarget != nil }, set: { if !$0 { marker.noteTarget = nil } })
    }
    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showingMarks) {
                CampusMarksView(title: url.deletingPathExtension().lastPathComponent, groups: groups, renameBookmark: { entry, name in
                    marker.renameBookmark(page: entry.page, title: name)
                    // Show the new name in the open list.
                    if let document = marker.view?.document, let current = groups {
                        groups = current.map { CampusMarkGroup(title: $0.title, url: $0.url, entries: CampusStudyScan.entries(in: document)) }
                    }
                }) { _, entry in
                    showingMarks = false
                    marker.go(toPage: entry.page)
                } close: { showingMarks = false }
            }
            .alert("Bookmark name", isPresented: namingBookmark) {
                TextField("Name", text: $marker.bookmarkName)
                Button("Save") { marker.saveBookmarkName() }
                Button("Cancel", role: .cancel) { marker.bookmarkNamePage = nil }
            } message: { Text("The name is saved in the PDF and shown in the highlights list.") }
            .alert("Note", isPresented: editingNote) {
                TextField("Note for this mark", text: $marker.noteText)
                Button("Save") { marker.saveNote() }
                Button("Cancel", role: .cancel) { marker.noteTarget = nil }
            } message: { Text("Notes appear in the highlights overview and are saved in the PDF.") }
    }
}
