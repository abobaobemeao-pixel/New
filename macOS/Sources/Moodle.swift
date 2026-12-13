import SwiftUI
import WebKit
import PDFKit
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
    init(title: String, url: URL, section: String, hidden: Bool? = nil, visibilityAction: URL? = nil) {
        self.title = title; self.url = url; self.section = section
        self.hidden = hidden
        self.visibilityAction = visibilityAction
        semester = url.path == "/course/view.php" ? MoodleSemester.key(title) : nil
        titleKey = MoodleSearch.normalized(title)
        searchKey = MoodleSearch.normalized(title + " " + section + " " + (url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent))
    }
    var id: String { url.absoluteString }
    var isCourse: Bool { url.path == "/course/view.php" }
    var icon: String {
        if isCourse { return "books.vertical" }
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
    }
    let title: String
    let links: [Link]
    let filters: [MoodleCourseFilter]
    let authoritativeCourseList: Bool?
    let hiddenManagementURL: String?
}
struct MoodleFile: Identifiable {
    let url: URL
    var id: URL { url }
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
    private var folderCache: [URL: [MoodleLink]] = [:]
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
    func openOfflineFile(_ url: URL) {
        preview = MoodleFile(url: url)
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
        visibilityBusy = true
        pageCache.removeAll()
        notice = nil
        nativeMode = true
        webPreference = false
        browsingActivity = false
        pendingCache = nil
        currentNavigation = webView.load(URLRequest(url: action, cachePolicy: .reloadIgnoringLocalCacheData))
    }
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
                notice = pending.hidden ? "Course hidden in Moodle." : "Course shown in Moodle."
            } else {
                notice = "Moodle did not confirm the change. Refresh or use Manage on website."
            }
            pendingVisibility = nil
            visibilityBusy = false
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
    func open(_ url: URL) {
        guard !resetting, allowed(url) else { notice = "This link is outside the approved TUM / LRZ domains."; return }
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
          const inCourse = path.startsWith('/course/') && path !== '/course/index.php' ||
                           path === '/mod/folder/view.php' || path === '/mod/resource/view.php';
          const campusList = !inCourse ? document.querySelector('#coc-courselist') : null;
          const root = campusList || document.querySelector('#region-main') || document.querySelector('main') || document.body;
          const visible = el => !el.closest('[hidden], [aria-hidden=true]') &&
                              getComputedStyle(el).display !== 'none' &&
                              getComputedStyle(el).visibility !== 'hidden';
          const clean = s => (s || '').replace(/\s+/g,' ').trim();
          const seen = new Set(), output = [];
          function sectionName(a) {
            const section = a.closest('li.section, .course-section, [data-for="section"], .section.main, [id^="section-"]');
            if (!section) return 'Course materials';
            const heading = section.querySelector('.sectionname, .section-title, [data-for="section_title"], h2, h3, h4');
            return clean(heading?.innerText || heading?.textContent) || 'Course materials';
          }
          function add(a, raw, fallback) {
            if (!raw) return;
            const inFolderTree = path === '/mod/folder/view.php' &&
                !!a.closest('.foldertree, .folder-tree, .filemanager, .fp-file, [role=tree]');
            // In the campus overview, personal hidden state is distinct from
            // semester/category display filters. Read the actual per-course
            // wrapper and control icons, not the ancestor's overall visibility.
            const campusRow = campusList && a.closest('.coc-course');
            if (!campusRow && !visible(a) && !inFolderTree) return;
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
            if (inCourse && !u.pathname.startsWith('/pluginfile.php/') && !u.searchParams.get('id')) return;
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
            output.push({title, url:u.href, section: inCourse ? sectionName(a) : 'My courses', hidden, visibilityAction});
          }
          // TUM's custom course overview is not necessarily inside region-main.
          // Search the main area first, then the rest of the document on dashboards.
          for (const a of root.querySelectorAll('a[href]')) {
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
                if visibilityBusy { pendingVisibility = nil; visibilityBusy = false; notice = "Moodle could not verify the visibility change." }
            }
            return finalAttempt
        }
        var seen = Set<URL>()
        let parsed = index.links.compactMap { entry -> MoodleLink? in
            guard let url = URL(string: entry.url), isMoodle(url), seen.insert(url).inserted else { return nil }
            let action = entry.visibilityAction.flatMap { URL(string: $0) }.flatMap { isMoodle($0) ? $0 : nil }
            return MoodleLink(title: entry.title, url: url, section: entry.section, hidden: entry.hidden, visibilityAction: action)
        }
        if links != parsed { links = parsed }
        if filters != index.filters { filters = index.filters }
        let path = page.path
        if path == "/course/view.php" {
            selectedCourseURL = page
            if !index.title.isEmpty { courseTitle = index.title }
            courseRootLinks = parsed
            rootCache[page] = parsed
            if let cached = courseIndexes[page], indexedMaterials != cached { indexedMaterials = cached }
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
                        let item = MoodleLink(title: child.title, url: child.url, section: group)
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
        item.url.path == "/mod/folder/view.php" || item.url.path == "/course/section.php"
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard !resetting, let url = action.request.url else { decisionHandler(.cancel); return }
        if action.targetFrame?.isMainFrame != false {
            guard allowed(url) else {
                notice = "External link blocked. Only official TUM / LRZ pages are opened inside Moodle."
                decisionHandler(.cancel); return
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
            return
        }
        if isMoodle(webView.url) {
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
        loading = false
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

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { attach(download) }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { attach(download) }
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
        let item = MoodleFile(url: file)
        lastFile = item
        if pendingMaterial {
            links = previousLinks; title = previousTitle; filters = previousFilters
            pendingMaterial = false; indexReady = true; nativeMode = true
        }
        preview = item
        notice = nil
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let key = ObjectIdentifier(download)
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
        transfers = [:]; destinations = [:]; downloading = false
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
    @State private var showHidden = false
    @State private var confirmReset = false
    @StateObject private var offline = MoodleOfflineLibrary()
    @State private var offlineMode = false
    @State private var offlineCourseID: String?
    @State private var syncChoice: MoodleLink?
    @State private var includeLarge = false
    @State private var removeCourse: OfflineMoodleCourse?
    @FocusState private var searchFocused: Bool

    private var filtered: [MoodleLink] {
        let tokens = MoodleSearch.words(search)
        let source: [MoodleLink]
        if model.courseTitle == nil { source = showHidden ? model.hiddenCourses : model.semesterCourses }
        else if !tokens.isEmpty {
            var seen = Set<URL>()
            source = (model.links + model.indexedMaterials).filter { seen.insert($0.url).inserted }
        } else { source = model.links }
        guard !tokens.isEmpty else { return source }
        return source.filter { item in tokens.allSatisfy { item.searchKey.contains($0) } }
            .sorted { a, b in
                let aScore = tokens.reduce(0) { $0 + (a.titleKey.contains($1) ? 1 : 0) }
                let bScore = tokens.reduce(0) { $0 + (b.titleKey.contains($1) ? 1 : 0) }
                return aScore == bScore ? a.title.localizedStandardCompare(b.title) == .orderedAscending : aScore > bScore
            }
    }
    private var grouped: [(name: String, items: [MoodleLink])] {
        let values = filtered
        var seen = Set<String>()
        let names = values.map(\.section).filter { seen.insert($0).inserted }
        let groups = Dictionary(grouping: values, by: \.section)
        return names.map { ($0, groups[$0] ?? []) }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { search = ""; offlineMode = false; offlineCourseID = nil; model.homePage(); showHidden = false } label: { Label("My courses", systemImage: "books.vertical") }
                Button {
                    search = ""; offlineMode.toggle(); offlineCourseID = nil
                    if offlineMode { model.preview = nil }
                } label: { Label("Offline courses", systemImage: "arrow.down.circle") }
                if !offlineMode, let course = model.currentCourse {
                    Button { configureSync(course) } label: {
                        Label(offline.course(for: course.url) == nil ? "Download course" : "Sync course", systemImage: "arrow.triangle.2.circlepath")
                    }.disabled(offline.busy || !offline.online)
                }
                if !offlineMode && (model.courseTitle != nil || !model.nativeMode) {
                    Button { search = ""; if model.nativeMode { model.back() } else { model.showList() } } label: { Label("Back", systemImage: "chevron.left") }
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
                        Label(showHidden ? "Visible courses" : "Hidden courses (\(model.hiddenCourses.count))",
                              systemImage: showHidden ? "eye" : "eye.slash")
                    }
                }
                Spacer()
                if model.loading || model.visibilityBusy || model.downloading { ProgressView().controlSize(.small) }
                Button {
                    if offlineMode, let saved = offline.selected(offlineCourseID) { startSync(saved) }
                    else if !offlineMode { model.refresh() }
                } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(offlineMode && (offlineCourseID == nil || offline.busy || !offline.online))
                    .keyboardShortcut("r", modifiers: .command).help("Refresh Moodle")
                Menu {
                    Button("Official Moodle page") { model.showPage() }
                    Button("Manage hidden courses on Moodle") { model.manageHiddenOnWebsite() }
                    Button("Calendar") { model.calendar() }
                    if let file = model.lastFile { Button("Last opened document") { model.preview = file } }
                    Divider()
                    Button("Clear Moodle session", role: .destructive) { confirmReset = true }
                } label: { Image(systemName: "ellipsis.circle") }
            }.padding(12)
            Divider()
            ZStack {
                MoodleWebSurface(model: model)
                    .opacity(model.nativeMode || offlineMode ? 0 : 1)
                    .allowsHitTesting(!model.nativeMode && !offlineMode)
                    .accessibilityHidden(model.nativeMode || offlineMode)
                if model.nativeMode || offlineMode {
                    HSplitView {
                        Group {
                            if offlineMode { offlineBrowser }
                            else { browser }
                        }.frame(minWidth: 310, idealWidth: 430)
                        reader.frame(minWidth: 420)
                    }.background(Color(nsColor: .windowBackgroundColor))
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
            if !wasOnline && isOnline && offlineMode && !offline.busy,
               let saved = offline.selected(offlineCourseID) {
                startSync(saved)
            }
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
                        offlineMode = true
                        offlineCourseID = offline.id(for: course.url)
                        search = ""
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
    private func configureSync(_ course: MoodleLink) {
        includeLarge = offline.course(for: course.url)?.includeLarge ?? false
        syncChoice = course
    }
    private func startSync(_ saved: OfflineMoodleCourse) {
        model.syncOffline(MoodleLink(title: saved.title, url: saved.url, section: "My courses"),
                          library: offline, includeLarge: saved.includeLarge)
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
                    Text("Version \(saved.version) · \(saved.entries.filter { $0.viewed }.count)/\(saved.entries.count) viewed")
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
                                    model.openOfflineFile(local)
                                } else if offline.online {
                                    offlineMode = false; model.open(item.url)
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.title).foregroundStyle(.primary)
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
                                Image(systemName: item.viewed ? "checkmark.circle.fill" : "circle")
                                    .font(.title3).foregroundStyle(item.viewed ? Color.green : Color.secondary)
                            }.buttonStyle(.borderless).help(item.viewed ? "Mark as not viewed" : "Mark as viewed")
                        }.padding(.vertical, 5)
                    }
                }.listStyle(.inset)
            } else if offline.courses.isEmpty {
                ContentUnavailableView("No downloaded courses", systemImage: "arrow.down.circle",
                    description: Text("Open a Moodle course and choose Download course."))
            } else {
                List {
                    ForEach(offline.courses.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }) { saved in
                        HStack {
                            Button { offlineCourseID = saved.id; search = "" } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(saved.title).font(.headline)
                                    Text("Version \(saved.version) · \(saved.entries.filter { $0.filename != nil }.count) downloaded").font(.caption).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(.plain)
                            Button { removeCourse = saved } label: { Image(systemName: "trash") }.buttonStyle(.borderless).disabled(offline.busy)
                        }.padding(.vertical, 5)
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
                    Text(showHidden ? "\(model.hiddenCourses.count) hidden across all semesters" : "\(model.semesterCourses.count) visible courses")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(model.courseTitle == nil ? "Search courses" : "Search course and folders", text: $search)
                        .textFieldStyle(.plain).focused($searchFocused)
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                    }
                }.padding(9).background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                Button("Focus search") { searchFocused = true }
                    .keyboardShortcut("f", modifiers: .command).buttonStyle(.borderless)
                    .font(.caption)
                if model.indexing {
                    HStack { ProgressView().controlSize(.small); Text("Indexing folders · \(model.indexedFolderCount) scanned") }
                        .font(.caption).foregroundStyle(.secondary)
                } else if model.indexIncomplete && model.courseTitle != nil {
                    Text("Some folder results may be incomplete.").font(.caption).foregroundStyle(.secondary)
                    Button("Retry folder indexing") { model.searchCourse() }
                }
                if let notice = model.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
                if showHidden && model.courseTitle == nil {
                    Button("Manage on Moodle") { model.manageHiddenOnWebsite() }
                }
            }.padding(16)
            Divider()
            if filtered.isEmpty && !model.loading && !model.indexing {
                ContentUnavailableView(search.isEmpty ? "No items" : "No results", systemImage: "books.vertical",
                    description: Text("Refresh, change the semester, or finish your university sign-in."))
            } else {
                List {
                    ForEach(grouped, id: \.name) { group in
                        Section(group.name) {
                            ForEach(group.items) { item in
                                HStack(spacing: 10) {
                                    Button {
                                        if item.isCourse || item.url.path == "/mod/folder/view.php" || item.url.path == "/course/section.php" { search = "" }
                                        model.open(item.url)
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: item.icon)
                                                .font(.title3).foregroundStyle(item.isCourse ? Color.blue : Color.orange)
                                                .frame(width: 30)
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(item.title).font(.body.weight(.medium)).foregroundStyle(.primary)
                                                    .lineLimit(4)
                                                if item.hidden == true { Text("Hidden course").font(.caption).foregroundStyle(.secondary) }
                                            }
                                            Spacer()
                                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                        }.padding(.vertical, 7).contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                    if item.isCourse, let hidden = item.hidden, item.visibilityAction != nil {
                                        Button { model.setHidden(item, hidden: !hidden) } label: {
                                            Image(systemName: hidden ? "eye" : "eye.slash")
                                        }.buttonStyle(.borderless)
                                            .help(hidden ? "Show course" : "Hide course")
                                            .disabled(model.visibilityBusy || model.loading)
                                    }
                                }
                                .contextMenu {
                                    if item.isCourse {
                                        Button(offline.course(for: item.url) == nil ? "Download course" : "Synchronize course") { configureSync(item) }
                                            .disabled(offline.busy || !offline.online)
                                    }
                                    if item.isCourse, let hidden = item.hidden, item.visibilityAction != nil {
                                        Button(hidden ? "Show course" : "Hide course") { model.setHidden(item, hidden: !hidden) }
                                            .disabled(model.visibilityBusy || model.loading)
                                    }
                                }
                            }
                        }
                    }
                }.listStyle(.inset)
            }
        }.frame(maxHeight: .infinity)
    }
    private var reader: some View {
        VStack(spacing: 0) {
            if let file = model.preview {
                HStack {
                    Image(systemName: "doc.richtext").foregroundStyle(.secondary)
                    Text(file.url.lastPathComponent).font(.headline).lineLimit(1).textSelection(.enabled)
                    Spacer()
                    ShareLink(item: file.url)
                    Button { NSWorkspace.shared.open(file.url) } label: { Image(systemName: "arrow.up.right.square") }.help("Open in default Mac application")
                    Button { model.preview = nil } label: { Image(systemName: "xmark.circle.fill") }.help("Close document")
                }.padding(12)
                Divider()
                if file.url.pathExtension.lowercased() == "pdf" {
                    MoodlePDFReader(url: file.url).id(file.id)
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
        let allowedPaths = fresh ? ["/course/view.php", "/mod/folder/view.php", "/course/section.php", "/mod/resource/view.php"] : ["/mod/folder/view.php", "/course/section.php"]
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
        if fresh {
            // Avoid treating a sign-in or permission error page as an empty course.
            let valid = try? await web.evaluateJavaScript("!document.querySelector('form#login, input[type=password], .errorbox, [data-rel=fatalerror]') && !!document.querySelector('#region-main, main')") as? Bool
            guard valid == true else { return nil }
        }
        // Moodle folder trees can be created shortly after navigation completes.
        for delay: UInt64 in [0, 350_000_000] {
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard !Task.isCancelled else { return nil }
            if let raw = try? await web.evaluateJavaScript(MoodleBrowserModel.indexScript) as? String,
               let data = raw.data(using: .utf8),
               let index = try? JSONDecoder().decode(MoodlePageIndex.self, from: data) {
                let children = index.links.compactMap { link -> MoodleLink? in
                    guard let u = URL(string: link.url), u.scheme == "https",
                          ["moodle.tum.de", "www.moodle.tum.de"].contains(u.host?.lowercased() ?? ""),
                          u.user == nil, u.password == nil, u.port == nil || u.port == 443 else { return nil }
                    return MoodleLink(title: link.title, url: u, section: link.section)
                }
                if !children.isEmpty || delay > 0 { return children }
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
            if let document, count > 0 {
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
                MoodlePDFSurface(document: document, page: $page, selection: target, revision: targetRevision)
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
                    } else {
                        Text("Page \(page) of \(count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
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
        .task {
            if document == nil {
                let loaded = PDFDocument(url: url)
                document = loaded
                count = loaded?.pageCount ?? 0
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

private struct MoodlePDFSurface: NSViewRepresentable {
    let document: PDFDocument
    @Binding var page: Int
    let selection: PDFSelection?
    let revision: Int
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.backgroundColor = .windowBackgroundColor
        view.document = document
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.autoScales = true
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
        if view.document !== document { view.document = document; view.autoScales = true }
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
    }
    final class Coordinator {
        var parent: MoodlePDFSurface
        var observer: NSObjectProtocol?
        var appliedRevision = -1
        init(parent: MoodlePDFSurface) { self.parent = parent }
    }
}
