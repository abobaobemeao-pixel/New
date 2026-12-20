import SwiftUI
import WebKit
import PDFKit
import PencilKit
import UniformTypeIdentifiers
import UIKit
import QuickLook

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
    private let dataStore = WKWebsiteDataStore.default()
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
    let offlineLibrary = MoodleOfflineLibrary()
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
        config.allowsInlineMediaPlayback = true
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


private struct MoodleWebSurface: UIViewRepresentable {
    let model: MoodleBrowserModel
    func makeUIView(context: Context) -> WKWebView { model.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct MoodleScreen: View {
    @ObservedObject var model: MoodleBrowserModel
    let onCampus: () -> Void
    @ObservedObject private var offline: MoodleOfflineLibrary
    @State private var showDownloaded = false
    @State private var showExternal = false
    @State private var externalStart: UUID?
    @State private var materialQuery = ""
    @State private var materialEverywhere = false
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
    @State private var expandedNotes: Set<String> = []
    init(model: MoodleBrowserModel, onCampus: @escaping () -> Void) {
        self.model = model
        self.onCampus = onCampus
        self._offline = ObservedObject(wrappedValue: model.offlineLibrary)
    }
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
    @State private var confirmReset = false
    @State private var showNoteLibrary = false
    @State private var pendingStudyPDF: MoodleFile?
    @State private var studySheet: CampusStudySheet?
    @State private var studyGroups: [CampusMarkGroup]?
    @State private var studyFiles: [String: MoodleFile] = [:]
    @State private var showHidden = false

    private var hiddenCourseCount: Int {
        courseFlags.arrange(model.hiddenCourses, known: model.courseCatalog + offline.courses.map { MoodleLink(title: $0.title, url: $0.url, section: "My courses") }, showingHidden: true).count
    }
    /// Adds a blank PDF, a checkered PDF or "thoughts.txt" at the course's top level.
    @ViewBuilder private func insertSampleMenu(_ course: MoodleLink) -> some View {
        Menu {
            ForEach(CampusSampleKind.allCases) { kind in
                Button { insertSample(kind, course: course) } label: { Label(kind.title, systemImage: kind.symbol) }
            }
        } label: { Label("Insert sample", systemImage: "doc.badge.plus") }
    }
    private func insertSample(_ kind: CampusSampleKind, course: MoodleLink) {
        do { try importedPDFs.insertSample(kind, course: course.url) }
        catch { materialError = "Could not add the sample: " + error.localizedDescription }
    }
    private func materialSources(_ course: MoodleLink) -> [(source: CampusSearchSource, file: MoodleFile)] {
        if materialEverywhere { return CampusStudyMaterials.all(offline: offline) }
        return CampusStudyMaterials.moodle(course: course.url, offline: offline).map {
            (CampusSearchSource(title: $0.title, place: $0.place, url: $0.file.url), $0.file)
        }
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
    /// Closes the sheet, then opens the file at a page once it is gone.
    private func openStudyFile(_ url: URL, page: Int?) {
        let file = studyFiles[url.path] ?? CampusStudyPDF.file(at: url)
        if let page { CampusPageRequest.request(file.url, page: page) }
        pendingStudyPDF = file
        studySheet = nil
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
                CampusStudyMaterials.storage(offline: offline, lectures: [FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("LectureDownloads", isDirectory: true)])
            }, note: "Removing downloads keeps your annotated PDFs, your own files and your notes.",
               close: { studySheet = nil })
        }
    }
    private var filtered: [MoodleLink] {
        let tokens = MoodleSearch.words(search)
        let baseSource: [MoodleLink]
        if model.courseTitle == nil {
            if showDownloaded {
                baseSource = offline.courses.map { MoodleLink(title: $0.title, url: $0.url, section: "Downloaded courses") }
            } else if showHidden { baseSource = model.hiddenCourses }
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
            // Your own files, including those at the course's top level;
            // grouped drops the ones already shown inside their folder.
            let personalFiles = tokens.isEmpty ? (model.currentCourse.map { importedPDFs.links(course: $0.url) } ?? []) : []
            baseSource = (candidates + personalRoots + personalFiles).filter { seen.insert(offline.materialKey($0.url)).inserted }
        }
        // Featured courses first; courses hidden in CampusStream are left out
        // (or listed under Hidden courses).
        let source = model.courseTitle == nil
            ? courseFlags.arrange(baseSource, known: (showDownloaded ? [] : model.courseCatalog) + offline.courses.map { MoodleLink(title: $0.title, url: $0.url, section: "My courses") },
                                  showingHidden: showHidden, includeExternal: !showDownloaded)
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
        NavigationStack {
            ZStack {
                // The official page is used for authentication and data access.
                // The normal course browser is composed of native SwiftUI views.
                MoodleWebSurface(model: model)
                    .opacity(model.nativeMode || showExternal || model.automaticSignInPending ? 0 : 1)
                    .allowsHitTesting(!model.nativeMode && !showExternal && !model.automaticSignInPending)
                    .accessibilityHidden(model.nativeMode || showExternal || model.automaticSignInPending)
                if model.automaticSignInPending && !showExternal {
                    VStack(spacing: 16) {
                        ProgressView()
                        Text("Signing in securely…")
                        Button("Use manual sign-in") { model.showManualSignIn() }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if showExternal {
                    ExternalCoursesView(onOpen: { model.preview = $0 }, onClose: { showExternal = false; externalStart = nil }, initialCourse: externalStart)
                        .background(Color(uiColor: .systemGroupedBackground))
                } else if model.nativeMode { nativeContent }
            }
            .navigationTitle(showExternal ? "External courses" : model.nativeMode ? (model.courseTitle == nil ? (showHidden ? "Hidden courses" : "My courses") : "Course materials") : (model.signingIn ? "TUM sign-in" : "Moodle activity"))
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !model.nativeMode && !showExternal {
                    HStack {
                        Button { model.back() } label: { Image(systemName: "chevron.left") }.disabled(!model.canGoBack)
                        Button { model.forward() } label: { Image(systemName: "chevron.right") }.disabled(!model.canGoForward)
                        Spacer()
                        Label(model.host, systemImage: "lock.fill").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    }.padding().background(.bar)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if showExternal {
                        Button { showExternal = false } label: { Label("My courses", systemImage: "chevron.left") }
                    } else if !model.signingIn && (!model.nativeMode || model.courseTitle != nil) {
                        Button { search = ""; expandedFolders = []; if model.nativeMode { goHome() } else { model.showList() } } label: {
                            Label(model.nativeMode ? "Back" : "Courses", systemImage: "chevron.left")
                        }
                    } else { Button(action: onCampus) { Label("Campus", systemImage: "square.grid.2x2") } }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { showExternal = false; goHome() } label: { Label("My courses", systemImage: "books.vertical") }
                        Button { showExternal.toggle() } label: { Label(showExternal ? "Return to Moodle" : "External courses", systemImage: "folder") }
                        Button { search = ""; showHidden = false; showDownloaded = true; model.showCachedHome() } label: { Label("Downloaded courses", systemImage: "arrow.down.circle") }
                        if let course = model.currentCourse {
                            Button { configureSync(course) } label: { Label(currentSaved == nil ? "Download course" : "Sync settings", systemImage: "arrow.down.circle") }
                                .disabled(offline.busy || !offline.online)
                            if let saved = currentSaved {
                                Button { startSync(saved) } label: { Label("Check for updates", systemImage: "arrow.triangle.2.circlepath") }
                                    .disabled(offline.busy || !offline.online)
                            }
                        }
                        if model.courseTitle == nil {
                            Button { search = ""; showDownloaded = false; showHidden.toggle() } label: {
                                Label(showHidden ? "Show visible courses" : "Hidden courses", systemImage: showHidden ? "eye" : "eye.slash")
                            }
                            Button { model.manageHiddenOnWebsite() } label: { Label("Manage hidden courses on Moodle", systemImage: "globe") }
                        }
                        Button(action: onCampus) { Label("Campus home", systemImage: "square.grid.2x2") }
                        Button { refreshCourse() } label: { Label("Refresh", systemImage: "arrow.clockwise") }.disabled(!offline.online)
                        if let file = model.lastFile {
                            Button { model.preview = CampusStudyPDF.preferred(file) } label: { Label("Last opened document", systemImage: "doc") }
                        }
                        Button { model.calendar() } label: { Label("Moodle calendar", systemImage: "calendar") }
                        Button { showNoteLibrary = true } label: { Label("GoodNotes & USB sync", systemImage: "square.and.pencil") }
                        Button { openStudySheet(.search) } label: { Label("Search all materials", systemImage: "doc.text.magnifyingglass") }
                        Button { openStudySheet(.storage) } label: { Label("Storage", systemImage: "internaldrive") }
                        Button { model.showPage() } label: { Label("Official Moodle page", systemImage: "globe") }
                        Button(role: .destructive) { confirmReset = true } label: { Label("Clear Moodle session", systemImage: "person.crop.circle.badge.xmark") }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .task {
                if !offline.online && model.courseTitle == nil { model.showCachedHome() }
                else { model.start() }
            }
            .onChange(of: offline.online) { wasOnline, isOnline in
                if !wasOnline && isOnline {
                    if let saved = currentSaved, !offline.busy { startSync(saved) }
                    else if model.courseTitle == nil && !showDownloaded { model.homePage() }
                } else if model.courseTitle == nil {
                    model.showCachedHome()
                }
            }
            .onChange(of: search) { _, value in
                if offline.online && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { model.searchCourse() }
            }
            .onChange(of: model.indexReady) { _, ready in
                if ready && offline.online && !search.isEmpty { model.searchCourse() }
            }
            // Centred alerts: on iPad a confirmation dialog attached to the
            // whole screen shows as an empty popover.
            .alert("Clear Moodle session?", isPresented: $confirmReset) {
                Button("Clear Moodle session", role: .destructive) {
                    offline.clear()
                    showDownloaded = false
                    Task { await model.resetSession() }
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text("This signs you out of Moodle and removes Moodle downloads and viewed marks from this device. Your own files and annotations stay.") }
            .sheet(item: $syncChoice) { course in
                NavigationStack {
                    Form {
                        Section(course.title) {
                            Toggle("Include files larger than 20 MB", isOn: $includeLarge)
                            Text("Excluded large files stay visible as online-only placeholders. Previously downloaded files are retained.").font(.caption).foregroundStyle(.secondary)
                        }
                        Section {
                            Button("Synchronize course") {
                                let large = includeLarge
                                syncChoice = nil
                                model.syncOffline(course, library: offline, includeLarge: large)
                            }.disabled(!offline.online || offline.busy)
                        }
                    }.navigationTitle("Course download").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { syncChoice = nil } } }
                }.presentationDetents([.medium, .large])
            }
            .alert("Remove downloaded course?", isPresented: Binding(get: { removeCourse != nil }, set: { if !$0 { removeCourse = nil } })) {
                Button("Remove local downloads", role: .destructive) {
                    if let saved = removeCourse { offline.remove(saved) }
                    removeCourse = nil
                }
                Button("Cancel", role: .cancel) { removeCourse = nil }
            } message: { Text("Your own files and annotations stay.") }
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
            }.padding(24).presentationDetents([.medium, .large])
        }
        .sheet(item: $originalNameRequest) { request in
            VStack(alignment: .leading, spacing: 16) {
                Label("Original name", systemImage: "info.circle").font(.title2.bold())
                Text(request.item.title).textSelection(.enabled)
                Text("Displayed as: " + displayName(request.item, course: request.course)).foregroundStyle(.secondary)
                Button("Done") { originalNameRequest = nil }.buttonStyle(.borderedProminent)
            }.padding(24).presentationDetents([.medium])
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
            }.padding(24).presentationDetents([.medium, .large])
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
            .sheet(isPresented: $showNoteLibrary, onDismiss: {
                if let pendingStudyPDF {
                    model.preview = pendingStudyPDF
                    self.pendingStudyPDF = nil
                }
            }) { CampusNotesPanel(file: nil, onViewPDF: { pendingStudyPDF = $0; showNoteLibrary = false }) }
            .campusUndoBanner()
            .fullScreenCover(item: $model.preview) { file in
                MoodleFileSheet(file: file).interactiveDismissDisabled(true)
            }
            .sheet(item: $studySheet, onDismiss: {
                guard let file = pendingStudyPDF else { return }
                pendingStudyPDF = nil
                model.preview = file
            }) { sheet in studySheetContent(sheet) }
        }
    }
    private var nativeContent: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 9) {
                    Text(model.courseTitle ?? (showDownloaded ? "Downloaded courses" : showHidden ? "Hidden courses" : "My courses")).font(.largeTitle.bold())
                    Text(model.courseTitle == nil ? (showHidden ? "Personally hidden courses across all semesters" : "Your visible enrolled courses and study materials") : model.title)
                        .font(.subheadline).foregroundStyle(.secondary)
                }.padding(.vertical, 8)
                if model.courseTitle == nil && !showHidden && !showDownloaded {
                    Menu {
                        Button { search = ""; model.selectSemester(nil) } label: {
                            if model.selectedSemester == nil { Label("All semesters", systemImage: "checkmark") }
                            else { Text("All semesters") }
                        }
                        ForEach(model.semesterChoices, id: \.self) { semester in
                            Button { search = ""; model.selectSemester(semester) } label: {
                                if model.selectedSemester == semester { Label(semester, systemImage: "checkmark") }
                                else { Text(semester) }
                            }
                        }
                    } label: {
                        HStack {
                            Label("Semester", systemImage: "calendar").foregroundStyle(.primary)
                            Spacer()
                            Text(model.selectedSemester ?? "All semesters").foregroundStyle(.secondary)
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }
                    }
                    Text("\(model.semesterCourses.count) visible courses")
                        .font(.caption).foregroundStyle(.secondary)
                    if model.semesterChoices.isEmpty && model.indexReady {
                        Text("No semester labels were returned. All semesters shows every loaded course.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if model.courseTitle == nil {
                    Button { showExternal = true } label: {
                        HStack {
                            Label("External courses", systemImage: "folder")
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption)
                        }
                    }
                    Button {
                        search = ""; showDownloaded.toggle(); showHidden = false
                    } label: {
                        Label(showDownloaded ? "Show all courses" : "Downloaded courses (\(offline.courses.count))", systemImage: "arrow.down.circle")
                    }
                    Button {
                        search = ""; showDownloaded = false; showHidden.toggle()
                    } label: {
                        HStack {
                            Label(showHidden ? "Back to visible courses" : "Hidden courses", systemImage: showHidden ? "eye" : "eye.slash")
                            Spacer()
                            if !showHidden && (model.hiddenCoursesSupported || hiddenCourseCount > 0) {
                                Text("\(hiddenCourseCount)").foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right").font(.caption)
                        }
                    }
                    if showHidden {
                        Button { model.manageHiddenOnWebsite() } label: { Label("Manage on website", systemImage: "globe") }
                        if !model.hiddenCoursesSupported && model.indexReady {
                            Text("Moodle did not expose its hidden-course controls. Use the official management page.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if !offline.online {
                    Label("Offline · downloaded materials remain available", systemImage: "wifi.slash").font(.caption).foregroundStyle(.secondary)
                }
                if let course = model.currentCourse {
                    courseTabBar
                    Button { openStudySheet(.marks(course)) } label: { Label("Highlights", systemImage: "highlighter") }
                    Button { requestFolder() } label: { Label("New folder", systemImage: "folder.badge.plus") }
                    Button { importDirectory(into: nil) } label: { Label("Import folder", systemImage: "folder.badge.plus") }
                    insertSampleMenu(course)
                    if !materialQuery.isEmpty {
                        Picker("Search in", selection: $materialEverywhere) {
                            Text("This course").tag(false)
                            Text("All materials").tag(true)
                        }.pickerStyle(.segmented)
                    }
                    if let saved = currentSaved {
                        let materials = saved.entries.filter { !$0.link.isFolder }
                        Text("Version \(saved.version) · \(materials.filter { offline.isViewed($0.url, course: saved.url) }.count)/\(materials.count) viewed")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if offline.busy {
                    ProgressView(value: offline.progress)
                    Text(offline.status).font(.caption).foregroundStyle(.secondary)
                    Button("Cancel synchronization", role: .destructive) { offline.cancel() }
                } else if !offline.status.isEmpty {
                    Text(offline.status).font(.caption).foregroundStyle(.secondary)
                }
                if offline.online && (model.loading || model.downloading || !model.indexReady || model.visibilityBusy) {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(model.visibilityBusy ? "Updating Moodle visibility…" : model.downloading ? "Opening document…" : "Loading course materials…").foregroundStyle(.secondary)
                    }.font(.subheadline)
                }
                if offline.online && model.courseTitle != nil && !search.isEmpty {
                    if model.indexing {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Searching folders · \(model.indexedFolderCount) scanned").foregroundStyle(.secondary)
                        }.font(.caption)
                    } else if model.indexIncomplete {
                        Text("Some folders could not be indexed. Results may be incomplete.").font(.caption).foregroundStyle(.secondary)
                        Button("Retry folder search") { model.searchCourse() }
                    }
                }
                if let notice = model.notice, offline.online {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let course = model.currentCourse, !materialQuery.isEmpty {
                CampusMaterialSearchResults(query: materialQuery, scope: (materialEverywhere ? "all" : course.url.absoluteString),
                                            sources: { materialSources(course) }) { file, page in
                    if let page { CampusPageRequest.request(file.url, page: page) }
                    model.preview = file
                }
            } else {
            if filtered.isEmpty && model.indexReady && !model.loading && !model.indexing && !model.visibilityBusy {
                Section {
                    ContentUnavailableView(
                        search.isEmpty ? (showHidden && model.courseTitle == nil ? "No hidden courses found" : "No course materials found") : "No results",
                        systemImage: search.isEmpty ? "books.vertical" : "magnifyingglass",
                        description: Text(search.isEmpty && model.courseTitle == nil && model.selectedSemester != nil ? "No loaded courses are tagged with this semester. Refresh, or select All semesters for unlabelled courses." : search.isEmpty ? "Refresh or complete your TUM sign-in." : "Try a different search.")
                    )
                    Button("Refresh") { refreshCourse() }.disabled(!offline.online)
                    if showHidden && model.courseTitle == nil {
                        Button("Manage hidden courses on Moodle") { model.manageHiddenOnWebsite() }
                    } else { Button("Sign in / open official page") { model.showPage() } }
                }
            }
            ForEach(grouped, id: \.name) { group in
                Section(showHidden && model.courseTitle == nil ? "Hidden courses" : group.name) {
                    ForEach(visibleRows(group.items)) { row in
                        let item = row.item
                        if let note = item.note {
                            noteRow(item, note: note).padding(.leading, CGFloat(min(row.depth, 6)) * 18)
                        } else {
                        HStack(spacing: 8) {
                        Button {
                            if item.isFolder { toggleFolder(item) }
                            else { openItem(item) }
                        } label: {
                            HStack(spacing: 13) {
                                if item.isFolder {
                                    Image(systemName: expandedFolders.contains(item.url) ? "chevron.down" : "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                                }
                                Image(systemName: item.isFolder ? "folder.fill" : item.icon)
                                    .font(.title3.weight(.medium))
                                    .foregroundStyle(item.isCourse ? Color.blue : Color.orange)
                                    .frame(width: 44, height: 44)
                                    .background((item.isCourse ? Color.blue : Color.orange).opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(displayName(item)).font(.body.weight(.medium)).foregroundStyle(.primary)
                                    if displayName(item) != item.title && item.url.scheme != "campus-local" {
                                        Label("Renamed Moodle item", systemImage: "pencil").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(item.isCourse ? (item.hidden == true ? "Hidden course" : "Course") : materialKind(item))
                                        .font(.caption).foregroundStyle(.secondary)
                                    if let saved = currentSaved, let entry = offline.entry(item.url, in: saved), !item.isFolder {
                                        if offline.localURL(entry, course: saved) != nil {
                                            Label("Downloaded", systemImage: "arrow.down.circle.fill").font(.caption).foregroundStyle(.green)
                                        } else {
                                            Label(entry.large ? "Large file · online only" : "Online only", systemImage: "icloud").font(.caption).foregroundStyle(.secondary)
                                        }
                                    } else if item.isCourse && offline.course(for: item.url) != nil {
                                        Label("Available offline", systemImage: "arrow.down.circle.fill").font(.caption).foregroundStyle(.green)
                                    }
                                }
                                Spacer(minLength: 4)
                                if !item.isFolder { Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }
                            }.padding(.leading, CGFloat(min(row.depth, 6)) * 18).padding(.vertical, 5)
                            // The whole row opens it, also the empty space after a short title.
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        if !item.isCourse, !item.isFolder, let course = model.currentCourse {
                            viewedButton(item, course: course)
                        }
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
                                    Button(offline.course(for: item.url) == nil ? "Download course" : "Sync settings") { configureSync(item) }.disabled(!offline.online || offline.busy)
                                    if let saved = offline.course(for: item.url) {
                                        Button("Remove downloads", role: .destructive) { removeCourse = saved }.disabled(offline.busy)
                                    }
                                }
                                if item.isCourse && model.courseTitle == nil {
                                    let featured = courseFlags.isFeatured(CampusCourseFlags.key(moodle: item.url))
                                    let hidden = courseHidden(item)
                                    Button { toggleFeatured(item) } label: {
                                        Label(featured ? "Remove from Featured" : "Feature course", systemImage: featured ? "star.slash" : "star")
                                    }
                                    Button { setCourseHidden(item, !hidden) } label: {
                                        Label(hidden ? "Show course" : "Hide course", systemImage: hidden ? "eye" : "eye.slash")
                                    }.disabled(model.visibilityBusy)
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if item.url.scheme == "campus-local" && (["pdf", "file"].contains(item.url.host ?? "") || item.isPersonalFolder) {
                                        if model.currentCourse != nil {
                                            Button { movingMaterial = item } label: { Label("Move to…", systemImage: "folder") }
                                        }
                                    Button { requestMaterialDeletion(item, course: nil) } label: { Label("Delete", systemImage: "trash") }.tint(.red)
                                } else if !item.isCourse, item.note == nil, let saved = currentSaved, item.url.scheme == "https",
                                          item.isFolder || offline.entry(item.url, in: saved).flatMap({ offline.localURL($0, course: saved) }) != nil {
                                    Button { requestMaterialDeletion(item, course: saved) } label: { Label("Remove download", systemImage: "trash") }
                                        .tint(.red).disabled(offline.busy)
                                }
                                if item.isCourse && model.courseTitle == nil {
                                    let hidden = courseHidden(item)
                                    Button { setCourseHidden(item, !hidden) } label: {
                                        Label(hidden ? "Show" : "Hide", systemImage: hidden ? "eye" : "eye.slash")
                                    }.tint(hidden ? .green : .orange).disabled(model.visibilityBusy)
                                    let featured = courseFlags.isFeatured(CampusCourseFlags.key(moodle: item.url))
                                    Button { toggleFeatured(item) } label: {
                                        Label(featured ? "Unfeature" : "Feature", systemImage: featured ? "star.slash" : "star")
                                    }.tint(.yellow)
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
                                if children.isEmpty { Text("Empty folder").font(.caption).foregroundStyle(.secondary).padding(.leading, CGFloat(min(row.depth + 1, 7)) * 18) }
                            } else if !offline.online {
                                Text("Folder not synchronized").font(.caption).foregroundStyle(.secondary).padding(.leading, CGFloat(min(row.depth + 1, 7)) * 18)
                            } else if model.inlineFolderFailures.contains(item.url) {
                                Button("Retry loading folder") { model.loadInlineFolder(item) }.padding(.leading, CGFloat(min(row.depth + 1, 7)) * 18)
                            } else {
                                ProgressView("Loading folder…").font(.caption).padding(.leading, CGFloat(min(row.depth + 1, 7)) * 18)
                            }
                        }
                    }
                }
            }
            }
        }
        .listStyle(.insetGrouped)
        // In a course the search bar looks inside the materials; names and
        // folders are searched from the ••• menu.
        .searchable(text: model.courseTitle == nil ? $search : $materialQuery,
                    prompt: model.courseTitle == nil ? "Search courses" : (materialEverywhere ? "Search in all materials" : "Search in this course's materials"))
        .onChange(of: model.courseTitle) { _, _ in materialQuery = "" }
        .refreshable { refreshCourse() }
        .background(Color(uiColor: .systemGroupedBackground))
    }
    private func goHome() {
        search = ""; expandedFolders = []; showHidden = false; showDownloaded = false
        if offline.online { model.homePage() } else { model.showCachedHome() }
    }
    private func refreshCourse() {
        guard offline.online else { return }
        if let saved = currentSaved, !offline.busy { startSync(saved) }
        model.refresh()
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
            return
        }
        if item.url.scheme == "campus-local" {
            if let file = importedPDFs.file(item.url) { model.preview = file }
            else { materialError = "This imported file is not available on this device." }
            return
        }
        if item.isCourse {
            selectedCourseTab = nil
            search = ""; expandedNotes = []; expandedFolders = []; showDownloaded = false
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
            materialError = "“\(item.title)” is not synchronized on this device. Connect to the internet to open it."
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
            UIApplication.shared.open(reference.url)
        }
    }
    private func viewedButton(_ item: MoodleLink, course: MoodleLink) -> some View {
        let marked = offline.isViewed(item.url, course: course.url)
        return Button { offline.toggleViewed(item.url, course: course.url) } label: {
            Image(systemName: marked ? "checkmark.circle.fill" : "circle")
                .font(.title3).foregroundStyle(marked ? Color.green : Color.secondary)
        }.buttonStyle(.borderless).frame(minWidth: 44, minHeight: 44).help(marked ? "Mark as not viewed" : "Mark as viewed")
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
    private func materialKind(_ item: MoodleLink) -> String {
        let path = item.url.path
        if item.isPersonalFolder { return "Personal folder · Available offline" }
        if item.isPageActivity { return "Moodle page · Text and materials" }
        if item.url.scheme == "campus-local" { return "Personal file · Available offline" }
        if path.hasPrefix("/pluginfile.php/") || path.contains("/mod/resource/") { return "Document" }
        if path.contains("/mod/folder/") || path == "/course/section.php" { return "Folder / section" }
        if path.contains("/mod/assign/") { return "Assignment" }
        if path.contains("/mod/quiz/") { return "Quiz" }
        if path.contains("/mod/forum/") { return "Forum" }
        return "Activity"
    }
}

private struct MoodleFileSheet: View {
    let file: MoodleFile
    @Environment(\.dismiss) private var dismiss
    @State private var showNotes = false
    @State private var replacement: MoodleFile?
    @StateObject private var markup = CampusInlineMarkup()
    @State private var markupError: String?
    @State private var discardMarkup = false
    @State private var checkboxSession: CampusMarkupSession?
    @State private var checkboxDocument: PDFDocument?
    @State private var checkboxMarkMode = true
    @State private var checkboxSize = 12.0
    private var checkboxEditing: Bool { checkboxSession != nil }
    @State private var deletePage = false
    @State private var markQueue: [CampusTextMarkupEdit] = []
    @State private var markSaving = false
    @State private var adoptedURL: URL?
    private var current: MoodleFile { replacement ?? file }
    /// Saves highlights into the annotated version in the background. Marks
    /// made while a save runs are collected and saved together afterwards.
    private func saveTextMarkup(_ edits: [CampusTextMarkupEdit]) {
        markQueue.append(contentsOf: edits)
        flushTextMarkup()
    }
    private func flushTextMarkup() {
        guard !markSaving, !markQueue.isEmpty, !markup.editing, checkboxSession == nil else { return }
        let edits = markQueue
        markQueue = []
        markSaving = true
        let source = current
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
                replacement = saved
            } catch {
                markupError = "The highlight could not be saved: " + error.localizedDescription
            }
        }
    }
    private func beginCheckboxEditing() {
        do {
            let session = try CampusMarkupSession.begin(current)
            guard let doc = PDFDocument(url: session.url), !doc.isLocked, doc.pageCount > 0 else {
                session.cleanUp()
                throw NSError(domain: "CampusStream.PDFForm", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not open the working PDF."])
            }
            checkboxDocument = doc
            checkboxSession = session
            checkboxMarkMode = true
        } catch { markupError = error.localizedDescription }
    }
    private func endCheckboxEditing() {
        checkboxDocument = nil
        checkboxSession?.cleanUp()
        checkboxSession = nil
    }
    private func saveCheckboxEditing() {
        guard let session = checkboxSession, let doc = checkboxDocument else { return }
        do {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            let edited = session.url.deletingLastPathComponent().appendingPathComponent("Filled.pdf")
            guard doc.write(to: edited) else {
                throw NSError(domain: "CampusStream.PDFForm", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not write the edited PDF."])
            }
            replacement = try session.save(edited)
            endCheckboxEditing()
        } catch { markupError = error.localizedDescription }
    }
    var body: some View {
        NavigationStack {
            Group {
                if current.url.pathExtension.lowercased() == "pdf" {
                    MoodlePDFReader(url: current.url, markup: markup, checkboxDocument: checkboxDocument,
                                    markMode: checkboxEditing && checkboxMarkMode, markSize: CGFloat(checkboxSize),
                                    onTextMarkup: markup.editing || checkboxEditing ? nil : { saveTextMarkup($0) },
                                    adoptedURL: adoptedURL)
                } else if CampusNoteFormat.isNote(current.url) {
                    CampusNoteDocumentView(url: current.url)
                } else if CampusTextFile.isText(current.url) {
                    CampusTextDocumentView(url: current.url)
                } else if QLPreviewController.canPreview(current.url as NSURL) {
                    MoodleQuickLook(url: current.url)
                } else {
                    VStack(spacing: 16) {
                        Image(systemName: "doc.fill").font(.system(size: 54)).foregroundStyle(.secondary)
                        Text(current.url.lastPathComponent).font(.headline).multilineTextAlignment(.center)
                        Text("Use Share to save this file to Files or open it in a compatible app.").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        ShareLink(item: current.url) { Label("Share file", systemImage: "square.and.arrow.up") }.buttonStyle(.borderedProminent)
                    }.padding(24)
                }
            }.navigationTitle(current.readerTitle).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(markup.editing || checkboxEditing ? "Cancel" : "Done") {
                            if checkboxEditing { discardMarkup = true }
                            else if markup.editing {
                                markup.suspendTools()
                                discardMarkup = true
                            } else { dismiss() }
                        }
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        if checkboxEditing {
                            Picker("Mode", selection: $checkboxMarkMode) {
                                Text("PDF form").tag(false)
                                Text("Checkmarks").tag(true)
                            }.pickerStyle(.segmented).frame(maxWidth: 200)
                            if checkboxMarkMode {
                                Menu {
                                    Button("Smaller") { checkboxSize = max(8, checkboxSize - 2) }
                                    Button("Larger") { checkboxSize = min(30, checkboxSize + 2) }
                                } label: { Label("Checkmark size", systemImage: "textformat.size") }
                            }
                            Button("Save") { saveCheckboxEditing() }.fontWeight(.semibold)
                        } else if markup.editing {
                            if markup.selectedImage != nil {
                                Button(role: .destructive) { markup.deleteSelectedImage() } label: { Label("Delete image", systemImage: "trash") }
                                Button("Done") { markup.deselectImage() }.fontWeight(.semibold)
                            }
                            Button { markup.undoPageEdit() } label: { Label("Undo page change", systemImage: "arrow.uturn.backward") }
                                .disabled(!markup.canUndoPage)
                            Button { markup.redoPageEdit() } label: { Label("Redo page change", systemImage: "arrow.uturn.forward") }
                                .disabled(!markup.canRedoPage)
                            Menu {
                                Button {
                                    markup.insertBlankPaper()
                                } label: { Label("Blank page after current page", systemImage: "doc") }
                                Button {
                                    markup.insertGraphPaper()
                                } label: { Label("Checkered page after current page", systemImage: "square.grid.3x3") }
                                Button {
                                    markup.pasteImage(onPage: true)
                                } label: { Label("Paste image on current page", systemImage: "photo") }
                                .disabled(!UIPasteboard.general.hasImages)
                                Button {
                                    markup.pasteImage(onPage: false)
                                } label: { Label("Insert image page after current page", systemImage: "photo.on.rectangle") }
                                .disabled(!UIPasteboard.general.hasImages)
                                Divider()
                                Button(role: .destructive) {
                                    markup.suspendTools()
                                    deletePage = true
                                } label: { Label("Delete current page", systemImage: "trash") }
                                .disabled((markup.document?.pageCount ?? 0) <= 1)
                            } label: { Label("Insert / Pages", systemImage: "plus.circle") }
                            Button("Save") {
                                do {
                                    if let saved = try markup.save() { replacement = saved }
                                    markup.end()
                                } catch { markupError = error.localizedDescription }
                            }.fontWeight(.semibold)
                        } else if current.url.pathExtension.lowercased() == "pdf" {
                            if let alternate = CampusStudyPDF.alternate(current) {
                                Button {
                                    replacement = alternate
                                } label: {
                                    Label(current.isAnnotation ? "View original" : "View annotated", systemImage: current.isAnnotation ? "doc" : "doc.badge.ellipsis")
                                }
                                .accessibilityLabel(current.isAnnotation ? "View original PDF" : "View annotated PDF")
                            }
                            Button {
                                do { try markup.begin(current) }
                                catch { markupError = error.localizedDescription }
                            } label: { Label("Markup", systemImage: "pencil.tip.crop.circle") }
                            Button { beginCheckboxEditing() } label: { Label("Fill / tick", systemImage: "checkmark.square") }
                            Button { showNotes = true } label: { Label("GoodNotes", systemImage: "square.and.pencil") }
                        }
                        if !markup.editing && !checkboxEditing { ShareLink(item: current.url) }
                    }
                }
                .alert("Discard unsaved PDF edits?", isPresented: $discardMarkup) {
                    Button("Keep editing", role: .cancel) { markup.resumeTools() }
                    Button("Discard changes", role: .destructive) {
                        if checkboxEditing { endCheckboxEditing() } else { markup.end() }
                    }
                } message: {
                    Text("Unsaved PDF changes will be discarded. Your last saved PDF will remain unchanged.")
                }
                .alert("Delete current page?", isPresented: $deletePage) {
                    Button("Cancel", role: .cancel) { markup.resumeTools() }
                    Button("Delete page", role: .destructive) {
                        markup.deleteCurrentPage()
                        markup.resumeTools()
                    }
                } message: { Text("You can undo this page deletion until you save. The original PDF is unchanged.") }
                .onDisappear { markup.end(); endCheckboxEditing() }
                .alert("Markup", isPresented: Binding(get: { markupError != nil || markup.insertionError != nil }, set: {
                    if !$0 { markupError = nil; markup.insertionError = nil }
                })) {
                    Button("OK") { markupError = nil; markup.insertionError = nil }
                } message: { Text(markupError ?? markup.insertionError ?? "") }
                 .sheet(isPresented: $showNotes) { CampusNotesPanel(file: current, onViewPDF: { chosen in
                        replacement = chosen
                        showNotes = false
                    }) }
        }
    }
}

private struct MoodleQuickLook: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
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
    @ObservedObject var markup: CampusInlineMarkup
    let checkboxDocument: PDFDocument?
    let markMode: Bool
    let markSize: CGFloat
    var onTextMarkup: (([CampusTextMarkupEdit]) -> Void)? = nil
    /// A file saved from this very view (highlights). The page on screen
    /// already shows it, so it is not reloaded and the position stays put.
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
            if let document = checkboxDocument ?? markup.document ?? document, document.pageCount > 0 {
                if showSearch && !markup.editing && checkboxDocument == nil {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Find in document", text: $query)
                            .textFieldStyle(.roundedBorder)
                            .focused($searchFocused)
                            .submitLabel(.search)
                            .onSubmit { searchFocused = false; if !matches.isEmpty { jump(0) } }
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.accessibilityLabel("Clear search")
                        }
                        Button("Cancel") {
                            searchFocused = false
                            query = ""; showSearch = false; matches = []; target = nil
                            targetRevision += 1
                        }
                    }.padding(12).background(.bar)
                }
                MoodlePDFSurface(document: document, page: $page, selection: markup.editing || checkboxDocument != nil ? nil : target,
                                 revision: targetRevision, markup: markup, markMode: markMode, markSize: markSize,
                                 marker: marker, onTextMarkup: checkboxDocument == nil ? onTextMarkup : nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack(spacing: 16) {
                    if checkboxDocument != nil {
                        Text("Page \(page) of \(document.pageCount)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
                        Text(markMode ? "Tap to add or remove a checkmark" : "Tap interactive PDF fields").font(.caption).foregroundStyle(.secondary)
                    } else if markup.editing {
                        Text("Page \(page) of \(document.pageCount)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
                        Text("Draw with Apple Pencil · long-press to insert").font(.caption).foregroundStyle(.secondary)
                    } else if showSearch {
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
                        ForEach(CampusTextMarkupKind.allCases, id: \.self) { kind in
                            Button { marker.mark(kind) } label: { Label(kind.title, systemImage: kind.symbol) }
                                .labelStyle(.iconOnly).accessibilityLabel(kind.title)
                        }
                        if marker.selectionHasMarks {
                            Button(role: .destructive) { marker.removeMarksInSelection() } label: { Label("Remove marks", systemImage: "eraser") }
                                .labelStyle(.iconOnly).accessibilityLabel("Remove marks")
                        }
                        Spacer()
                        Menu {
                            Picker("Marker colour", selection: $marker.colorName) {
                                ForEach(CampusMarkerColor.all) { value in Text(value.name).tag(value.name) }
                            }
                        } label: {
                            Image(systemName: "circle.fill").foregroundStyle(Color(uiColor: marker.color.platformColor(for: .underline)))
                        }.accessibilityLabel("Marker colour")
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
            matches = []; target = nil; query = ""; targetRevision += 1
        }
        .modifier(CampusReaderStudySheets(url: url, page: page, marker: marker, groups: $markGroups, showingMarks: $showingMarks))
        .onChange(of: markup.editing) { _, editing in
            if editing {
                searchFocused = false; showSearch = false
                matches = []; target = nil; query = ""; targetRevision += 1
            }
        }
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

private struct MoodlePDFSurface: UIViewRepresentable {
    let document: PDFDocument
    @Binding var page: Int
    let selection: PDFSelection?
    let revision: Int
    let markup: CampusInlineMarkup
    let markMode: Bool
    let markSize: CGFloat
    let marker: CampusSelectionMarker
    let onTextMarkup: (([CampusTextMarkupEdit]) -> Void)?
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIView(context: Context) -> PDFView {
        let view = CampusReadingPDFView()
        view.marker = marker
        marker.view = view
        marker.onEdits = onTextMarkup
        view.backgroundColor = .secondarySystemBackground
        view.pageOverlayViewProvider = markup
        context.coordinator.installMenu(on: view)
        view.document = document
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.usePageViewController(false, withViewOptions: nil)
        view.autoScales = true
        context.coordinator.observer = NotificationCenter.default.addObserver(
            forName: .PDFViewPageChanged, object: view, queue: .main
        ) { [weak view, weak coordinator = context.coordinator] _ in
            guard let view, let current = view.currentPage, let doc = view.document else { return }
            let number = doc.index(for: current) + 1
            DispatchQueue.main.async {
                guard view.document === doc else { return }
                if coordinator?.parent.page != number { coordinator?.parent.page = number }
                coordinator?.parent.markup.focus(page: current)
            }
        }
        context.coordinator.selectionObserver = NotificationCenter.default.addObserver(
            forName: .PDFViewSelectionChanged, object: view, queue: .main
        ) { [weak marker] _ in
            MainActor.assumeIsolated { marker?.selectionChanged() }
        }
        return view
    }
    func updateUIView(_ view: PDFView, context: Context) {
        context.coordinator.parent = self
        marker.view = view
        marker.onEdits = markup.editing || markMode ? nil : onTextMarkup
        (view as? CampusReadingPDFView)?.marker = marker
        context.coordinator.markupTap?.isEnabled = marker.enabled && !markup.editing && !markMode
        if view.document !== document {
            let oldPage = view.currentPage.flatMap { view.document?.index(for: $0) } ?? max(0, page - 1)
            let position = view.currentDestination?.point
            let zoom = view.scaleFactor
            let wasAuto = view.autoScales
            // The same pages in a new copy (Markup's working copy, a saved
            // version): keep the exact scroll position, not just the page.
            let scroll = Self.scrollView(of: view)
            let samePages = view.document.map { $0.pageCount == document.pageCount } ?? false
            let kept = samePages ? scroll.map { ($0.contentOffset, $0.zoomScale) } : nil
            view.document = document
            view.autoScales = wasAuto
            if !wasAuto && zoom.isFinite { view.scaleFactor = min(view.maxScaleFactor, max(view.minScaleFactor, zoom)) }
            if document.pageCount > 0, let destination = document.page(at: min(max(0, oldPage), document.pageCount - 1)) {
                if let position, position.x.isFinite, position.y.isFinite {
                    view.go(to: PDFDestination(page: destination, at: position))
                } else { view.go(to: destination) }
            }
            if let kept { context.coordinator.holdScroll(view, offset: kept.0, zoom: kept.1) }
            context.coordinator.appliedRevision = -1
            marker.refreshBookmarks()
        }
        marker.applyPendingPage()
        view.isInMarkupMode = markup.editing
        context.coordinator.longPress?.isEnabled = markup.editing
        context.coordinator.tickGesture?.isEnabled = markMode
        context.coordinator.imageTap?.isEnabled = markup.editing && !markMode
        context.coordinator.imagePan?.isEnabled = markup.editing
        if markup.editing {
            markup.attach(view)
            if let current = view.currentPage { markup.focus(page: current) }
        }
        guard context.coordinator.appliedRevision != revision else { return }
        context.coordinator.appliedRevision = revision
        if let selection {
            selection.color = UIColor.systemYellow.withAlphaComponent(0.65)
            view.highlightedSelections = [selection]
            view.setCurrentSelection(selection, animate: false)
            view.go(to: selection)
        } else {
            view.highlightedSelections = nil
            view.clearSelection()
        }
    }
    static func dismantleUIView(_ view: PDFView, coordinator: Coordinator) {
        if let observer = coordinator.observer { NotificationCenter.default.removeObserver(observer) }
        coordinator.observer = nil
        if let observer = coordinator.selectionObserver { NotificationCenter.default.removeObserver(observer) }
        coordinator.selectionObserver = nil
        coordinator.uninstallMenu(from: view)
    }
    static func scrollView(of view: UIView) -> UIScrollView? {
        for sub in view.subviews {
            if let scroll = sub as? UIScrollView { return scroll }
            if let scroll = scrollView(of: sub) { return scroll }
        }
        return nil
    }
    @MainActor final class Coordinator: NSObject, UIEditMenuInteractionDelegate, UIGestureRecognizerDelegate {
        private var holdToken: UUID?
        /// Puts the page back where it was while PDFKit and the Pencil
        /// toolbar settle their layout. Stops as soon as you touch the page.
        func holdScroll(_ view: PDFView, offset: CGPoint, zoom: CGFloat) {
            let token = UUID()
            holdToken = token
            view.layoutIfNeeded()
            for delay in [0.0, 0.05, 0.15, 0.35, 0.7] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak view] in
                    guard let self, self.holdToken == token, let view,
                          let scroll = MoodlePDFSurface.scrollView(of: view) else { return }
                    if scroll.isTracking || scroll.isDragging || scroll.isDecelerating || scroll.isZooming {
                        self.holdToken = nil
                        return
                    }
                    guard abs(scroll.zoomScale - zoom) < 0.0001, scroll.contentOffset != offset else { return }
                    scroll.setContentOffset(offset, animated: false)
                }
            }
        }
        var parent: MoodlePDFSurface
        var observer: NSObjectProtocol?
        var selectionObserver: NSObjectProtocol?
        weak var markupTap: UITapGestureRecognizer?
        private var markupMenu: UIEditMenuInteraction?
        private weak var tappedMark: PDFAnnotation?
        private weak var tappedMarkPage: PDFPage?
        var appliedRevision = -1
        weak var pdfView: PDFView?
        weak var longPress: UILongPressGestureRecognizer?
        weak var tickGesture: UITapGestureRecognizer?
        weak var imageTap: UITapGestureRecognizer?
        weak var imagePan: UIPanGestureRecognizer?
        private enum ImageDrag { case move, resize(anchor: CGPoint, corner: CGPoint) }
        private var imageDrag = ImageDrag.move
        private var dragStart = CGRect.zero
        private var menu: UIEditMenuInteraction?
        private weak var menuPage: PDFPage?
        private var menuPoint = CGPoint.zero
        init(parent: MoodlePDFSurface) { self.parent = parent; super.init() }
        func installMenu(on view: PDFView) {
            pdfView = view
            let interaction = UIEditMenuInteraction(delegate: self)
            view.addInteraction(interaction)
            menu = interaction
            let press = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
            press.minimumPressDuration = 0.55
            press.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            press.cancelsTouchesInView = false
            press.delegate = self
            press.isEnabled = parent.markup.editing
            view.addGestureRecognizer(press)
            longPress = press
            let tick = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tick.cancelsTouchesInView = true
            tick.isEnabled = parent.markMode
            view.addGestureRecognizer(tick)
            tickGesture = tick
            // In reading mode, tapping an existing highlight offers to remove it.
            let removal = UIEditMenuInteraction(delegate: self)
            view.addInteraction(removal)
            markupMenu = removal
            let markTap = UITapGestureRecognizer(target: self, action: #selector(markTapped(_:)))
            // A tap on a mark is ours: PDFKit must not also select the word
            // and replace our menu with Copy / Select All.
            markTap.cancelsTouchesInView = true
            markTap.delegate = self
            markTap.isEnabled = parent.marker.enabled && !parent.markup.editing && !parent.markMode
            view.addGestureRecognizer(markTap)
            markupTap = markTap
            // Fingers select, move and resize pasted images; the Pencil keeps drawing.
            let select = UITapGestureRecognizer(target: self, action: #selector(imageTapped(_:)))
            select.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            select.cancelsTouchesInView = false
            select.delegate = self
            select.isEnabled = parent.markup.editing && !parent.markMode
            view.addGestureRecognizer(select)
            imageTap = select
            let drag = UIPanGestureRecognizer(target: self, action: #selector(imagePanned(_:)))
            drag.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            drag.maximumNumberOfTouches = 1
            drag.delegate = self
            drag.isEnabled = parent.markup.editing
            view.addGestureRecognizer(drag)
            imagePan = drag
        }
        @objc private func markTapped(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let view = pdfView, !parent.markup.editing,
                  view.currentSelection?.string?.isEmpty ?? true else { return }
            let point = gesture.location(in: view)
            guard let page = view.page(for: point, nearest: false) else { return }
            let pagePoint = view.convert(point, to: page)
            guard let mark = page.annotations.reversed().first(where: { CampusTextMarkupKind.of($0) != nil && $0.bounds.insetBy(dx: -2, dy: -2).contains(pagePoint) }) else { return }
            tappedMark = mark
            tappedMarkPage = page
            markupMenu?.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
        }
        @objc private func imageTapped(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, parent.markup.editing, !parent.markMode, let view = pdfView else { return }
            let editor = parent.markup
            let point = gesture.location(in: view)
            guard let page = view.page(for: point, nearest: false), page.document === editor.document else {
                editor.deselectImage(); return
            }
            let pagePoint = view.convert(point, to: page)
            guard let stamp = editor.imageStamp(at: pagePoint, on: page) else { editor.deselectImage(); return }
            if stamp === editor.selectedImage {
                // Second tap on the selected image offers Delete.
                menuPage = page
                menuPoint = pagePoint
                menu?.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
            } else if UIDevice.current.userInterfaceIdiom == .pad || editor.selectedImage != nil {
                // On iPhone a finger also draws, so a first tap would leave a dot;
                // there, images are selected from the long-press menu instead.
                editor.selectImage(stamp, on: page)
            }
        }
        @objc private func imagePanned(_ gesture: UIPanGestureRecognizer) {
            let editor = parent.markup
            guard let view = pdfView, editor.selectedImage != nil, let page = editor.selectedImagePage else { return }
            switch gesture.state {
            case .changed:
                let t = gesture.translation(in: view)
                let rect: CGRect
                switch imageDrag {
                case .move:
                    rect = dragStart.offsetBy(dx: t.x, dy: t.y)
                case .resize(let anchor, let corner):
                    // Keep the aspect ratio; the opposite corner stays in place.
                    let target = CGPoint(x: corner.x + t.x, y: corner.y + t.y)
                    let sx = abs(target.x - anchor.x) / max(1, dragStart.width)
                    let sy = abs(target.y - anchor.y) / max(1, dragStart.height)
                    let scale = max(0.05, (sx + sy) / 2)
                    let w = dragStart.width * scale, h = dragStart.height * scale
                    rect = CGRect(x: corner.x >= anchor.x ? anchor.x : anchor.x - w,
                                  y: corner.y >= anchor.y ? anchor.y : anchor.y - h, width: w, height: h)
                }
                editor.setSelectedImageBounds(view.convert(rect, to: page))
            case .ended, .cancelled:
                editor.finishImageChange()
            default: break
            }
        }
        /// Decides whether a finger drag starts on the selected image (move)
        /// or near one of its corners (resize).
        private func beginImageDrag(at point: CGPoint, in view: PDFView) -> Bool {
            let editor = parent.markup
            guard editor.editing, let stamp = editor.selectedImage, let page = editor.selectedImagePage,
                  page.document === editor.document else { return false }
            let rect = view.convert(stamp.bounds, from: page).standardized
            let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                           CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)]
            func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
            let reach = min(36, max(18, min(rect.width, rect.height) / 3))
            if let corner = corners.min(by: { distance($0, point) < distance($1, point) }), distance(corner, point) <= reach {
                let anchor = CGPoint(x: rect.minX + rect.maxX - corner.x, y: rect.minY + rect.maxY - corner.y)
                imageDrag = .resize(anchor: anchor, corner: corner)
                dragStart = rect
                return true
            }
            if rect.insetBy(dx: -8, dy: -8).contains(point) {
                imageDrag = .move
                dragStart = rect
                return true
            }
            return false
        }
        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, parent.markMode, let view = pdfView else { return }
            CampusPDFCheckInk.toggle(in: view, at: gesture.location(in: view), size: parent.markSize)
        }
        func uninstallMenu(from view: PDFView) {
            if let longPress { view.removeGestureRecognizer(longPress) }
            if let tickGesture { view.removeGestureRecognizer(tickGesture) }
            if let menu { view.removeInteraction(menu) }
            menu = nil; pdfView = nil; menuPage = nil
        }
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === markupTap {
                guard !parent.markup.editing, parent.marker.enabled, let view = pdfView,
                      view.currentSelection?.string?.isEmpty ?? true else { return false }
                return parent.marker.mark(at: gestureRecognizer.location(in: view)) != nil
            }
            guard parent.markup.editing, let view = pdfView else { return false }
            if gestureRecognizer === imagePan, let pan = gestureRecognizer as? UIPanGestureRecognizer {
                // Use where the finger started, not where it is after the drag threshold.
                let now = pan.location(in: view), moved = pan.translation(in: view)
                return beginImageDrag(at: CGPoint(x: now.x - moved.x, y: now.y - moved.y), in: view)
            }
            return view.page(for: gestureRecognizer.location(in: view), nearest: false) != nil
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            // Dragging an image must not scroll or zoom the page at the same time.
            !(gestureRecognizer === imagePan || otherGestureRecognizer === imagePan)
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            // PDFKit's own taps wait until a tap is known not to be on a mark
            // (decided at once when the finger lifts), so they do not show
            // their menu over ours.
            if gestureRecognizer === markupTap {
                return otherGestureRecognizer is UITapGestureRecognizer && otherGestureRecognizer !== tickGesture
                    && otherGestureRecognizer !== imageTap
            }
            // While an image is selected, PDFKit's scroll view waits for the
            // image drag to decline first. Otherwise scrolling is untouched.
            return gestureRecognizer === imagePan && parent.markup.selectedImage != nil
                && otherGestureRecognizer.view is UIScrollView && !(otherGestureRecognizer.view is PKCanvasView)
        }
        @objc private func held(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, parent.markup.editing, let view = pdfView,
                  let page = view.page(for: gesture.location(in: view), nearest: false),
                  page.document === parent.markup.document else { return }
            let point = gesture.location(in: view)
            menuPage = page
            menuPoint = view.convert(point, to: page)
            menu?.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
        }
        func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]) -> UIMenu? {
            if interaction === markupMenu {
                guard let mark = tappedMark, let page = tappedMarkPage, let kind = CampusTextMarkupKind.of(mark) else { return nil }
                let marker = parent.marker
                let title = kind == .highlight ? "Remove highlight" : kind == .underline ? "Remove underline" : "Remove strike-through"
                let note = UIAction(title: (mark.contents ?? "").isEmpty ? "Add note…" : "Edit note…", image: UIImage(systemName: "text.bubble")) { _ in
                    marker.beginNote(mark, on: page)
                }
                return UIMenu(children: [note, UIAction(title: title, image: UIImage(systemName: "eraser"), attributes: .destructive) { _ in
                    marker.remove(mark, on: page)
                }])
            }
            guard let page = menuPage, page.document === parent.markup.document else { return nil }
            let point = menuPoint
            let editor = parent.markup
            let graph = UIAction(title: "Insert checkered page after", image: UIImage(systemName: "square.grid.3x3")) { _ in
                editor.insertGraphPaper(after: page)
            }
            let blank = UIAction(title: "Insert blank page after", image: UIImage(systemName: "doc")) { _ in
                editor.insertBlankPaper(after: page)
            }
            var actions: [UIMenuElement] = [blank, graph]
            if let image = editor.imageStamp(at: point, on: page) {
                var imageActions: [UIMenuElement] = []
                if image !== editor.selectedImage {
                    imageActions.append(UIAction(title: "Move or resize image", image: UIImage(systemName: "arrow.up.and.down.and.arrow.left.and.right")) { _ in
                        editor.selectImage(image, on: page)
                    })
                }
                imageActions.append(UIAction(title: "Delete image", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                    editor.selectImage(image, on: page)
                    editor.deleteSelectedImage()
                })
                // When opened on a selected image, only show image actions.
                if image === editor.selectedImage { return UIMenu(children: imageActions) }
                actions = imageActions + actions
            }
            if UIPasteboard.general.hasImages {
                actions.append(UIAction(title: "Paste image here", image: UIImage(systemName: "photo")) { _ in
                    editor.pasteImage(onPage: true, at: point, page: page)
                })
                actions.append(UIAction(title: "Insert image page after", image: UIImage(systemName: "photo.on.rectangle")) { _ in
                    editor.pasteImage(onPage: false, page: page)
                })
            }
            return UIMenu(children: actions)
        }
    }
}


extension CampusSelectionMarker {
    func menu() -> UIMenu {
        let actions = CampusTextMarkupKind.allCases.map { kind in
            UIAction(title: kind.title, image: UIImage(systemName: kind.symbol)) { [weak self] _ in self?.mark(kind) }
        }
        let colors = CampusMarkerColor.all.map { value in
            UIAction(title: value.name, image: UIImage(systemName: "circle.fill")?.withTintColor(value.platformColor(for: .underline), renderingMode: .alwaysOriginal),
                     state: value.name == colorName ? .on : .off) { [weak self] _ in self?.colorName = value.name }
        }
        var items: [UIMenuElement] = actions
        if let hit = marksInSelection().first {
            let mark = hit.0, page = hit.1
            items.append(UIAction(title: (mark.contents ?? "").isEmpty ? "Add note…" : "Edit note…", image: UIImage(systemName: "text.bubble")) { [weak self] _ in
                self?.view?.clearSelection()
                self?.beginNote(mark, on: page)
            })
        }
        if !marksInSelection().isEmpty {
            items.append(UIAction(title: "Remove marks", image: UIImage(systemName: "eraser"), attributes: .destructive) { [weak self] _ in
                self?.removeMarksInSelection()
            })
        }
        items.append(UIMenu(title: "Marker colour", image: UIImage(systemName: "paintpalette"), children: colors))
        return UIMenu(title: "", options: .displayInline, children: items)
    }
}

/// Adds Highlight, Underline and Strike through to the text selection menu.
private final class CampusReadingPDFView: PDFView {
    weak var marker: CampusSelectionMarker?
    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .context, let marker, marker.enabled,
              let text = currentSelection?.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        builder.insertChild(marker.menu(), atStartOfMenu: .root)
    }
}

// PDFKit owns page layout and zoom; PencilKit owns drawing tools. Only
// our own editable stamps are removed from the working document.
private final class CampusPencilStamp: PDFAnnotation {
    var image: CGImage?
    /// A pasted image (as opposed to rendered PencilKit ink).
    var isImage = false
    /// Drawn with a frame and corner handles while being moved or resized.
    /// Never saved: the selection is cleared before writing the PDF.
    var selected = false
    var handleRadius: CGFloat = 7
    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        guard let image else { return }
        context.saveGState()
        context.draw(image, in: bounds)
        if selected {
            let r = max(2, min(handleRadius, min(bounds.width, bounds.height) / 4))
            context.setStrokeColor(UIColor.systemBlue.cgColor)
            context.setLineWidth(r / 3)
            context.stroke(bounds.insetBy(dx: r / 6, dy: r / 6))
            context.setFillColor(UIColor.white.cgColor)
            for corner in [CGPoint(x: bounds.minX + r, y: bounds.minY + r), CGPoint(x: bounds.maxX - r, y: bounds.minY + r),
                           CGPoint(x: bounds.minX + r, y: bounds.maxY - r), CGPoint(x: bounds.maxX - r, y: bounds.maxY - r)] {
                let dot = CGRect(x: corner.x - r * 0.8, y: corner.y - r * 0.8, width: r * 1.6, height: r * 1.6)
                context.fillEllipse(in: dot)
                context.strokeEllipse(in: dot)
            }
        }
        context.restoreGState()
    }
}
@MainActor private final class CampusInlineMarkup: NSObject, ObservableObject, PDFPageOverlayViewProvider, PKCanvasViewDelegate {
    @Published private(set) var document: PDFDocument?
    @Published private(set) var structureRevision = 0
    @Published var insertionError: String?
    var editing: Bool { document != nil }
    private weak var activeView: PDFView?
    private var structureChanged = false
    private struct PageEdit {
        let page: PDFPage
        let index: Int
        let inserted: Bool
    }
    @Published private var undoPages: [PageEdit] = []
    @Published private var redoPages: [PageEdit] = []
    var canUndoPage: Bool { !undoPages.isEmpty }
    var canRedoPage: Bool { !redoPages.isEmpty }
    private var generatedDocuments: [PDFDocument] = []
    private var session: CampusMarkupSession?
    private var drawings: [PDFPage: PKDrawing] = [:]
    private var canvases: [PDFPage: PKCanvasView] = [:]
    private let picker = PKToolPicker()
    private var toolsSuspended = false
    private weak var responder: PKCanvasView?
    private static let drawingKey = PDFAnnotationKey(rawValue: "CampusStreamPencilDrawingV1")
    // Pasted images keep their original PNG here so they stay movable and
    // resizable when the PDF is opened in Markup again.
    private static let imageKey = PDFAnnotationKey(rawValue: "CampusStreamPastedImageV1")
    private static let maxStoredImage = 8_000_000
    private var baseline: [PDFPage: Data] = [:]
    @Published private(set) var selectedImage: CampusPencilStamp?
    private(set) weak var selectedImagePage: PDFPage?

    func begin(_ file: MoodleFile) throws {
        guard !editing else { return }
        let work = try CampusMarkupSession.begin(file)
        guard let pdf = PDFDocument(url: work.url), pdf.pageCount > 0, !pdf.isLocked else {
            work.cleanUp(); throw NSError(domain: "CampusStream.Markup", code: 1, userInfo: [NSLocalizedDescriptionKey: "This PDF could not be opened for drawing."])
        }
        session = work
        toolsSuspended = false
        // Explicit black ink, independent of the app's light/dark appearance.
        // Set once per editing session, not when switching PDF pages.
        picker.stateAutosaveName = nil
        picker.overrideUserInterfaceStyle = .light
        picker.colorUserInterfaceStyle = .light
        picker.selectedTool = PKInkingTool(.pen, color: UIColor(white: 0, alpha: 1), width: 2)
        undoPages.removeAll(); redoPages.removeAll()
        structureChanged = false
        insertionError = nil
        for index in 0..<pdf.pageCount {
            guard let page = pdf.page(at: index) else { continue }
            for annotation in page.annotations {
                if let png = annotation.value(forAnnotationKey: Self.imageKey) as? Data,
                   png.count <= Self.maxStoredImage, let image = UIImage(data: png)?.cgImage {
                    let stamp = CampusPencilStamp(bounds: annotation.bounds, forType: .stamp, withProperties: nil)
                    stamp.image = image
                    stamp.isImage = true
                    stamp.shouldPrint = true
                    _ = stamp.setValue(png, forAnnotationKey: Self.imageKey)
                    page.removeAnnotation(annotation)
                    page.addAnnotation(stamp)
                    continue
                }
                guard let bytes = annotation.value(forAnnotationKey: Self.drawingKey) as? Data,
                      let drawing = try? PKDrawing(data: bytes) else { continue }
                drawings[page] = drawing
                // Re-render previously saved ink even if no strokes were changed,
                // so older dark-mode PDF appearances are repaired on Save.
                structureChanged = true
                baseline[page] = drawing.dataRepresentation()
                page.removeAnnotation(annotation)
            }
        }
        document = pdf
    }
    func attach(_ view: PDFView) { activeView = view }
    private func insertionPage(_ supplied: PDFPage?) -> PDFPage? {
        guard let document, let page = supplied ?? activeView?.currentPage,
              page.document === document else {
            insertionError = "Open a page in Markup before inserting."
            return nil
        }
        return page
    }
    private func insertPage(data: Data, relativeTo page: PDFPage, after: Bool) {
        guard let document, page.document === document,
              let source = PDFDocument(data: data), let inserted = source.page(at: 0) else {
            insertionError = "The new page could not be created."
            return
        }
        let index = document.index(for: page)
        guard index >= 0, index < document.pageCount else { return }
        // Capture visible drawings before PDFKit refreshes the page layout.
        for (page, canvas) in canvases { drawings[page] = canvas.drawing }
        generatedDocuments.append(source)
        let edit = PageEdit(page: inserted, index: index + (after ? 1 : 0), inserted: true)
        if applyPageEdit(edit, forward: true) {
            undoPages.append(edit); redoPages.removeAll()
        }
    }
    private func applyPageEdit(_ edit: PageEdit, forward: Bool) -> Bool {
        guard let document else { return false }
        for (page, canvas) in canvases { drawings[page] = canvas.drawing }
        let insert = forward == edit.inserted
        var destination: PDFPage?
        if insert {
            let index = min(max(0, edit.index), document.pageCount)
            document.insert(edit.page, at: index)
            destination = edit.page
        } else {
            guard document.pageCount > 1 else { return false }
            let index = document.index(for: edit.page)
            guard index >= 0, index < document.pageCount, document.page(at: index) === edit.page else { return false }
            if let canvas = canvases.removeValue(forKey: edit.page) {
                drawings[edit.page] = canvas.drawing
                if responder === canvas {
                    picker.setVisible(false, forFirstResponder: canvas)
                    canvas.resignFirstResponder(); responder = nil
                }
                picker.removeObserver(canvas); canvas.delegate = nil
            }
            document.removePage(at: index)
            destination = document.page(at: min(index, document.pageCount - 1))
        }
        structureChanged = true
        structureRevision &+= 1
        if let view = activeView, view.document === document {
            view.layoutDocumentView()
            if let destination { view.go(to: destination) }
        }
        return true
    }
    func deleteCurrentPage() {
        guard let document, document.pageCount > 1, let page = insertionPage(nil) else { return }
        let edit = PageEdit(page: page, index: document.index(for: page), inserted: false)
        if applyPageEdit(edit, forward: true) { undoPages.append(edit); redoPages.removeAll() }
    }
    func undoPageEdit() {
        guard let edit = undoPages.last, applyPageEdit(edit, forward: false) else { return }
        undoPages.removeLast(); redoPages.append(edit)
    }
    func redoPageEdit() {
        guard let edit = redoPages.last, applyPageEdit(edit, forward: true) else { return }
        redoPages.removeLast(); undoPages.append(edit)
    }
    func insertBlankPaper(after supplied: PDFPage? = nil) {
        insertPaper(after: supplied, checkered: false)
    }
    func insertGraphPaper(after supplied: PDFPage? = nil) {
        insertPaper(after: supplied, checkered: true)
    }
    private func insertPaper(after supplied: PDFPage?, checkered: Bool) {
        guard let page = insertionPage(supplied) else { return }
        // A4 portrait, optionally with a subtle 5 mm square vector grid.
        let paper = CGRect(x: 0, y: 0, width: 595.28, height: 841.89)
        let data = UIGraphicsPDFRenderer(bounds: paper).pdfData { renderer in
            renderer.beginPage()
            let cg = renderer.cgContext
            cg.setFillColor(UIColor.white.cgColor)
            cg.fill(paper)
            guard checkered else { return }
            cg.setStrokeColor(UIColor(white: 0.88, alpha: 1).cgColor)
            cg.setLineWidth(0.35)
            let spacing: CGFloat = 72 * 5 / 25.4
            var x: CGFloat = spacing
            while x < paper.width {
                cg.move(to: CGPoint(x: x, y: 0)); cg.addLine(to: CGPoint(x: x, y: paper.height))
                x += spacing
            }
            var y: CGFloat = spacing
            while y < paper.height {
                cg.move(to: CGPoint(x: 0, y: y)); cg.addLine(to: CGPoint(x: paper.width, y: y))
                y += spacing
            }
            cg.strokePath()
        }
        insertPage(data: data, relativeTo: page, after: true)
    }
    private func clipboardImage() -> UIImage? {
        // Read image data only after the user explicitly chooses Paste.
        guard let image = UIPasteboard.general.image,
              image.size.width.isFinite, image.size.height.isFinite,
              image.size.width > 0, image.size.height > 0 else {
            insertionError = "Copy an image or screenshot first, then choose Insert."
            return nil
        }
        let scale = min(1, 2400 / max(image.size.width, image.size.height))
        let size = CGSize(width: max(1, image.size.width * scale), height: max(1, image.size.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
    func pasteImage(onPage: Bool, at point: CGPoint? = nil, page supplied: PDFPage? = nil) {
        guard let page = insertionPage(supplied), let image = clipboardImage() else { return }
        if !onPage {
            let paper = CGRect(x: 0, y: 0, width: 595.28, height: 841.89)
            let available = paper.insetBy(dx: 24, dy: 24)
            let ratio = min(available.width / image.size.width, available.height / image.size.height)
            let size = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
            let rect = CGRect(x: paper.midX - size.width / 2, y: paper.midY - size.height / 2, width: size.width, height: size.height)
            let data = UIGraphicsPDFRenderer(bounds: paper).pdfData { renderer in
                renderer.beginPage()
                renderer.cgContext.setFillColor(UIColor.white.cgColor)
                renderer.cgContext.fill(paper)
                image.draw(in: rect)
            }
            insertPage(data: data, relativeTo: page, after: true)
            return
        }
        let crop = page.bounds(for: .cropBox)
        guard crop.width.isFinite, crop.height.isFinite, crop.width > 0, crop.height > 0 else {
            insertionError = "This page has invalid dimensions."
            return
        }
        // Long-press location was converted by PDFKit into page coordinates.
        // Rotate the appearance back for pages displayed with /Rotate.
        let rotation = ((page.rotation % 360) + 360) % 360
        let rotated: UIImage
        if rotation == 90 || rotation == 180 || rotation == 270 {
            let angle = -CGFloat(rotation) * .pi / 180
            let size = rotation == 180 ? image.size : CGSize(width: image.size.height, height: image.size.width)
            let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = false
            rotated = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
                let cg = renderer.cgContext
                cg.translateBy(x: size.width / 2, y: size.height / 2)
                cg.rotate(by: angle)
                image.draw(in: CGRect(x: -image.size.width / 2, y: -image.size.height / 2, width: image.size.width, height: image.size.height))
            }
        } else { rotated = image }
        guard let bitmap = rotated.cgImage else { insertionError = "The image could not be decoded."; return }
        let ratio = min(crop.width * 0.55 / rotated.size.width, crop.height * 0.55 / rotated.size.height)
        let w = rotated.size.width * ratio, h = rotated.size.height * ratio
        let anchor = point ?? CGPoint(x: crop.midX, y: crop.midY)
        let x = min(max(anchor.x - w / 2, crop.minX), crop.maxX - w)
        let y = min(max(anchor.y - h / 2, crop.minY), crop.maxY - h)
        let stamp = CampusPencilStamp(bounds: CGRect(x: x, y: y, width: w, height: h), forType: .stamp, withProperties: nil)
        stamp.image = bitmap
        stamp.isImage = true
        stamp.shouldPrint = true
        if let png = UIImage(cgImage: bitmap).pngData(), png.count <= Self.maxStoredImage {
            _ = stamp.setValue(png, forAnnotationKey: Self.imageKey)
        }
        // This is a separate image annotation, not an editable PencilKit stroke.
        page.addAnnotation(stamp)
        structureChanged = true
        structureRevision &+= 1
        activeView?.annotationsChanged(on: page)
        // Select it right away so it can be dragged into place.
        selectImage(stamp, on: page)
    }

    // MARK: Pasted image editing

    /// Topmost pasted image at a point in page coordinates.
    func imageStamp(at point: CGPoint, on page: PDFPage) -> CampusPencilStamp? {
        guard page.document === document else { return nil }
        return page.annotations.reversed().lazy.compactMap { $0 as? CampusPencilStamp }
            .first { $0.isImage && $0.bounds.contains(point) }
    }
    func selectImage(_ stamp: CampusPencilStamp, on page: PDFPage) {
        guard editing, page.document === document else { return }
        if selectedImage !== stamp { deselectImage() }
        stamp.selected = true
        stamp.handleRadius = 7 / max(0.2, activeView?.scaleFactor ?? 1)
        selectedImage = stamp
        selectedImagePage = page
        // While an image is selected, fingers move it instead of drawing.
        canvases[page]?.isUserInteractionEnabled = false
        activeView?.annotationsChanged(on: page)
    }
    func deselectImage() {
        guard let stamp = selectedImage else { return }
        stamp.selected = false
        if let page = selectedImagePage {
            canvases[page]?.isUserInteractionEnabled = true
            activeView?.annotationsChanged(on: page)
        }
        selectedImage = nil
        selectedImagePage = nil
    }
    func deleteSelectedImage() {
        guard let stamp = selectedImage, let page = selectedImagePage else { return }
        deselectImage()
        page.removeAnnotation(stamp)
        structureChanged = true
        structureRevision &+= 1
        activeView?.annotationsChanged(on: page)
    }
    /// Moves or resizes the selected image, kept inside the page.
    func setSelectedImageBounds(_ proposed: CGRect) {
        guard let stamp = selectedImage, let page = selectedImagePage,
              proposed.width.isFinite, proposed.height.isFinite, proposed.width > 0, proposed.height > 0 else { return }
        let crop = page.bounds(for: .cropBox)
        var rect = proposed.standardized
        let fit = min(1, crop.width / rect.width, crop.height / rect.height)
        rect.size = CGSize(width: max(12, rect.width * fit), height: max(12, rect.height * fit))
        rect.origin.x = min(max(rect.minX, crop.minX), crop.maxX - rect.width)
        rect.origin.y = min(max(rect.minY, crop.minY), crop.maxY - rect.height)
        stamp.bounds = rect
        activeView?.annotationsChanged(on: page)
    }
    func finishImageChange() {
        structureChanged = true
        structureRevision &+= 1
    }
    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
        guard let document, page.document === document else { return nil }
        if let canvas = canvases[page] { return canvas }
        let canvas = PKCanvasView(frame: .zero)
        canvas.overrideUserInterfaceStyle = .light
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.isScrollEnabled = false
        canvas.drawingPolicy = UIDevice.current.userInterfaceIdiom == .pad ? .pencilOnly : .anyInput
        canvas.drawing = drawings[page] ?? PKDrawing()
        canvas.tool = picker.selectedTool
        canvas.delegate = self
        canvas.isUserInteractionEnabled = !(selectedImage != nil && selectedImagePage === page)
        picker.addObserver(canvas)
        canvases[page] = canvas
        return canvas
    }
    func pdfView(_ pdfView: PDFView, willDisplayOverlayView overlayView: UIView, for page: PDFPage) {
        guard page.document === document else { return }
        if page === pdfView.currentPage {
            DispatchQueue.main.async { [weak self] in self?.focus(page: page) }
        }
    }
    func pdfView(_ pdfView: PDFView, willEndDisplayingOverlayView overlayView: UIView, for page: PDFPage) {
        guard let canvas = overlayView as? PKCanvasView else { return }
        if page.document === document, canvases[page] === canvas {
            drawings[page] = canvas.drawing
            canvases.removeValue(forKey: page)
        }
        if responder === canvas {
            picker.setVisible(false, forFirstResponder: canvas)
            responder = nil
        }
        picker.removeObserver(canvas)
        canvas.delegate = nil
    }
    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        if let page = canvases.first(where: { $0.value === canvasView })?.key {
            drawings[page] = canvasView.drawing
        }
    }
    func suspendTools() {
        toolsSuspended = true
        if let responder {
            picker.setVisible(false, forFirstResponder: responder)
            responder.resignFirstResponder()
        }
        responder = nil
    }
    func resumeTools() {
        toolsSuspended = false
        // Wait for the alert dismissal to complete before reclaiming focus.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, let page = self.activeView?.currentPage else { return }
            self.focus(page: page)
        }
    }
    func focus(page: PDFPage) {
        guard editing, !toolsSuspended, page.document === document,
              let canvas = canvases[page], canvas.window != nil, responder !== canvas else { return }
        if let responder { picker.setVisible(false, forFirstResponder: responder) }
        responder = canvas
        picker.overrideUserInterfaceStyle = .light
        picker.colorUserInterfaceStyle = .light
        picker.setVisible(true, forFirstResponder: canvas)
        canvas.becomeFirstResponder()
    }
    func save() throws -> MoodleFile? {
        guard let session, let document else { return nil }
        deselectImage()
        for (page, canvas) in canvases { drawings[page] = canvas.drawing }
        let modified = structureChanged || drawings.contains { page, drawing in
            if let old = baseline[page] { return drawing.dataRepresentation() != old }
            return !drawing.strokes.isEmpty
        }
        guard modified else { return nil }
        var added: [(PDFPage, PDFAnnotation)] = []
        defer { for (page, annotation) in added { page.removeAnnotation(annotation) } }
        for (page, drawing) in drawings where !drawing.strokes.isEmpty && page.document === document && document.index(for: page) < document.pageCount {
            let crop = page.bounds(for: .cropBox)
            // PDFKit overlays use page-local coordinates, including rotation
            // managed by PDFKit. Flip the drawing's upper-left origin for PDF.
            let ink = drawing.bounds.intersection(CGRect(origin: .zero, size: crop.size))
            guard !ink.isNull, !ink.isEmpty, ink.width.isFinite, ink.height.isFinite else { continue }
            let scale = min(3, 4096 / max(ink.width, ink.height))
            var renderedImage: CGImage?
            UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                renderedImage = drawing.image(from: ink, scale: scale).cgImage
            }
            guard let image = renderedImage else {
                throw NSError(domain: "CampusStream.Markup", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not render a drawing."])
            }
            let rect = CGRect(x: crop.minX + ink.minX, y: crop.maxY - ink.maxY, width: ink.width, height: ink.height)
            let stamp = CampusPencilStamp(bounds: rect, forType: .stamp, withProperties: nil)
            stamp.image = image
            stamp.shouldPrint = true
            guard stamp.setValue(drawing.dataRepresentation(), forAnnotationKey: Self.drawingKey) else {
                throw NSError(domain: "CampusStream.Markup", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not encode editable drawing data."])
            }
            page.addAnnotation(stamp)
            added.append((page, stamp))
        }
        let target = session.url.deletingLastPathComponent().appendingPathComponent("Edited.pdf")
        guard document.write(to: target), let saved = PDFDocument(url: target), saved.pageCount == document.pageCount else {
            throw NSError(domain: "CampusStream.Markup", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not save this PDF. Your drawing remains open."])
        }
        return try session.save(target)
    }
    func end() {
        deselectImage()
        suspendTools()
        for canvas in canvases.values { picker.removeObserver(canvas); canvas.delegate = nil }
        canvases.removeAll(); drawings.removeAll(); baseline.removeAll()
        document = nil
        activeView = nil
        generatedDocuments.removeAll()
        undoPages.removeAll(); redoPages.removeAll()
        structureChanged = false
        insertionError = nil
        session?.cleanUp(); session = nil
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
