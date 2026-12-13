import SwiftUI
import WebKit
import QuickLook
import PDFKit
import UIKit

struct MoodleLink: Identifiable, Equatable {
    let title: String
    let url: URL
    let section: String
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
    }
    let title: String
    let links: [Link]
    let filters: [MoodleCourseFilter]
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
        courseIndexTask?.cancel()
        folderWorker?.cancel()
        indexing = false
        indexedMaterials = []
        courseRootLinks = []
        courseTitle = nil
        selectedCourseURL = nil
        open(semesterDashboard ?? Self.home)
    }
    func dashboard() { open(URL(string: "https://www.moodle.tum.de/my/")!) }
    func calendar() { open(URL(string: "https://www.moodle.tum.de/calendar/view.php?view=upcoming")!) }
    func open(_ url: URL) {
        guard !resetting, allowed(url) else { notice = "This link is outside the approved TUM / LRZ domains."; return }
        let path = url.path
        if path == "/course/view.php" {
            if selectedCourseURL != url {
                courseIndexTask?.cancel()
                folderWorker?.cancel()
                indexing = false
                indexedMaterials = courseIndexes[url] ?? []
                indexIncomplete = false
                indexedFolderCount = 0
                courseRootLinks = []
                courseTitle = links.first(where: { $0.url == url })?.title ?? courseTitle ?? "Course"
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
                courseIndexTask?.cancel(); folderWorker?.cancel(); indexing = false
                courseIndexes.removeValue(forKey: course); completeIndexes.remove(course)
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
              filters.contains(where: { $0.id == filter.id && $0.options.contains(where: { $0.index == option.index && $0.title == option.title }) }) else { return }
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
            else { notice = "This Moodle filter changed. Reload the course list." }
        } catch { notice = "Could not apply this filter. Reload and try again." }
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
          const root = document.querySelector('#region-main') || document.querySelector('main') || document.body;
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
            if (!raw || !visible(a)) return;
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
            const title = clean(activity?.innerText || a.innerText || a.getAttribute('aria-label') ||
                                a.getAttribute('title') || a.textContent || fallback);
            if (!title || title.length > 1000) return;
            u.hash = '';
            const key = u.pathname + (u.searchParams.get('id') ? '?id=' + u.searchParams.get('id') : u.search);
            if (seen.has(key)) return;
            seen.add(key);
            output.push({title, url:u.href, section: inCourse ? sectionName(a) : 'My courses'});
          }
          // TUM's custom course overview is not necessarily inside region-main.
          // Search the main area first, then the rest of the document on dashboards.
          for (const a of root.querySelectorAll('a[href]')) {
            if (output.length >= 1000) break;
            add(a, a.getAttribute('href'), '');
          }
          if (!inCourse) {
            for (const a of document.querySelectorAll('a[href]')) {
              if (output.length >= 1000) break;
              if (a.closest('header, nav, [role=navigation], footer, .drawer')) continue;
              add(a, a.getAttribute('href'), '');
            }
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
              const semester = /semester|teaching.term|term|wi\s*se|so\s*se|wintersemester|sommersemester|\bWS\s*20\d\d|\bSS\s*20\d\d/i.test(label + ' ' + optionText);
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
          return JSON.stringify({ title: clean(heading?.innerText || document.title) || 'Moodle', links: output, filters });
        })()
        """#
    private func scan(finalAttempt: Bool = false) async -> Bool {
        guard !resetting, let page = webView.url, isMoodle(page), !authenticationPage(page), !browsingActivity else { return true }
        guard let raw = try? await webView.evaluateJavaScript(Self.indexScript) as? String,
              let data = raw.data(using: .utf8),
              let index = try? JSONDecoder().decode(MoodlePageIndex.self, from: data),
              !Task.isCancelled, webView.url == page else {
            if finalAttempt && !Task.isCancelled && webView.url == page { indexReady = true }
            return finalAttempt
        }
        var seen = Set<URL>()
        let parsed = index.links.compactMap { entry -> MoodleLink? in
            guard let url = URL(string: entry.url), isMoodle(url), seen.insert(url).inserted else { return nil }
            return MoodleLink(title: entry.title, url: url, section: entry.section)
        }
        if links != parsed { links = parsed }
        if filters != index.filters { filters = index.filters }
        let path = page.path
        if path == "/course/view.php" {
            selectedCourseURL = page
            if !index.title.isEmpty { courseTitle = index.title }
            courseRootLinks = parsed
            if let cached = courseIndexes[page] { indexedMaterials = cached }
        } else if path.hasPrefix("/my") || (path == "/" && parsed.contains(where: \.isCourse)) {
            if selectedCourseURL != nil {
                courseIndexTask?.cancel(); folderWorker?.cancel(); indexing = false
                indexedMaterials = []; courseRootLinks = []
            }
            courseTitle = nil
            selectedCourseURL = nil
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
        return finalAttempt || (!parsed.isEmpty && (courseTitle != nil || index.filters.contains(where: { $0.title == "Semester" })))
    }

    func searchCourse() {
        guard let course = selectedCourseURL, !indexing, !completeIndexes.contains(course),
              !courseRootLinks.isEmpty, !resetting, !signingIn else { return }
        indexing = true
        indexIncomplete = false
        indexedFolderCount = 0
        let roots = courseRootLinks
        let worker = MoodleFolderWorker(dataStore: dataStore)
        folderWorker = worker
        courseIndexTask = Task { [weak self] in
            guard let self else { return }
            var queue = roots.filter(Self.isFolder)
            var seenFolders = Set<URL>()
            var seenLinks = Set(roots.map(\.url))
            var found = roots
            var failures = 0
            // Only follow read-only, authorized folder and course-section links.
            // Bound requests, nesting and total result size.
            while !queue.isEmpty && seenFolders.count < 80 && found.count < 5000 && !Task.isCancelled {
                let parent = queue.removeFirst()
                guard seenFolders.insert(parent.url).inserted else { continue }
                if let children = await worker.read(parent.url) {
                    for child in children {
                        let group = parent.section == "Course materials" ? parent.title : parent.section + " / " + parent.title
                        let item = MoodleLink(title: child.title, url: child.url, section: group)
                        if seenLinks.insert(item.url).inserted { found.append(item) }
                        if Self.isFolder(item) && !seenFolders.contains(item.url) { queue.append(item) }
                        if found.count >= 5000 { break }
                    }
                } else { failures += 1 }
                guard !Task.isCancelled, self.selectedCourseURL == course else { return }
                self.indexedFolderCount = seenFolders.count
                self.indexedMaterials = found
                // Avoid issuing a burst of requests against Moodle.
                try? await Task.sleep(nanoseconds: 180_000_000)
            }
            guard !Task.isCancelled, self.selectedCourseURL == course else { return }
            self.indexedMaterials = found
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
            courseIndexTask?.cancel(); folderWorker?.cancel(); indexing = false
            pageCache.removeAll(); courseIndexes.removeAll(); completeIndexes.removeAll()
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
        let safeName = URL(fileURLWithPath: suggestedFilename).lastPathComponent
        guard !safeName.isEmpty, safeName != ".", safeName != ".." else { completionHandler(nil); return }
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
        courseIndexTask?.cancel(); folderWorker?.cancel(); folderWorker = nil
        indexing = false; indexedMaterials = []; courseRootLinks = []
        pageCache.removeAll(); courseIndexes.removeAll(); completeIndexes.removeAll()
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

private struct MoodleWebSurface: UIViewRepresentable {
    let model: MoodleBrowserModel
    func makeUIView(context: Context) -> WKWebView { model.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct MoodleScreen: View {
    @ObservedObject var model: MoodleBrowserModel
    let onCampus: () -> Void
    @State private var search = ""
    @State private var confirmReset = false

    private var filtered: [MoodleLink] {
        let source = !search.isEmpty && model.courseTitle != nil && !model.indexedMaterials.isEmpty ? model.indexedMaterials : model.links
        return source.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.section.localizedCaseInsensitiveContains(search) }
    }
    private var grouped: [(name: String, items: [MoodleLink])] {
        let items = filtered
        var seen = Set<String>()
        let names = items.map(\.section).filter { seen.insert($0).inserted }
        let groups = Dictionary(grouping: items, by: \.section)
        return names.map { ($0, groups[$0] ?? []) }
    }
    var body: some View {
        NavigationStack {
            ZStack {
                // The official page is used for authentication and data access.
                // The normal course browser is composed of native SwiftUI views.
                MoodleWebSurface(model: model)
                    .opacity(model.nativeMode ? 0 : 1)
                    .allowsHitTesting(!model.nativeMode)
                    .accessibilityHidden(model.nativeMode)
                if model.nativeMode { nativeContent }
            }
            .navigationTitle(model.nativeMode ? (model.courseTitle == nil ? "My courses" : "Course materials") : (model.signingIn ? "TUM sign-in" : "Moodle activity"))
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !model.nativeMode {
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
                    if !model.signingIn && (!model.nativeMode || model.courseTitle != nil) {
                        Button { search = ""; if model.nativeMode { model.back() } else { model.showList() } } label: {
                            Label(model.nativeMode ? "Back" : "Courses", systemImage: "chevron.left")
                        }
                    } else { Button(action: onCampus) { Label("Campus", systemImage: "square.grid.2x2") } }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { search = ""; model.homePage() } label: { Label("My courses", systemImage: "books.vertical") }
                        Button(action: onCampus) { Label("Campus home", systemImage: "square.grid.2x2") }
                        Button { model.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                        if let file = model.lastFile {
                            Button { model.preview = file } label: { Label("Last opened document", systemImage: "doc") }
                        }
                        Button { model.calendar() } label: { Label("Moodle calendar", systemImage: "calendar") }
                        Button { model.showPage() } label: { Label("Official Moodle page", systemImage: "globe") }
                        Button(role: .destructive) { confirmReset = true } label: { Label("Clear Moodle session", systemImage: "person.crop.circle.badge.xmark") }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .task { model.start() }
            .onChange(of: search) { _, value in
                if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { model.searchCourse() }
            }
            .onChange(of: model.indexReady) { _, ready in
                if ready && !search.isEmpty { model.searchCourse() }
            }
            .confirmationDialog("Clear Moodle sign-in and temporary files?", isPresented: $confirmReset) {
                Button("Clear Moodle session", role: .destructive) { Task { await model.resetSession() } }
            }
            .fullScreenCover(item: $model.preview) { file in
                MoodleFileSheet(file: file).interactiveDismissDisabled(true)
            }
        }
    }
    private var nativeContent: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 9) {
                    Text(model.courseTitle ?? "My courses").font(.largeTitle.bold())
                    Text(model.courseTitle == nil ? "Your enrolled courses and study materials" : model.title)
                        .font(.subheadline).foregroundStyle(.secondary)
                }.padding(.vertical, 8)
                if model.courseTitle == nil {
                    if !model.filters.contains(where: { $0.title == "Semester" }) {
                        Button { model.homePage() } label: {
                            Label("Load semester choices", systemImage: "calendar")
                        }
                        if model.indexReady && !model.loading {
                            Button("Choose semester on Moodle dashboard") { model.showPage() }
                                .font(.footnote)
                        }
                    }
                    ForEach(model.filters) { filter in
                        Menu {
                            ForEach(filter.options) { option in
                                Button { search = ""; Task { await model.choose(filter, option: option) } } label: {
                                    if option.index == filter.selected { Label(option.title, systemImage: "checkmark") }
                                    else { Text(option.title) }
                                }
                            }
                        } label: {
                            HStack {
                                Label(filter.title, systemImage: filter.title == "Semester" ? "calendar" : "building.columns")
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text(filter.selectedTitle).foregroundStyle(.secondary).lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down").font(.caption)
                            }
                        }
                    }
                }
                if model.loading || model.downloading || !model.indexReady {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(model.downloading ? "Opening document…" : "Loading course materials…").foregroundStyle(.secondary)
                    }.font(.subheadline)
                }
                if model.courseTitle != nil && !search.isEmpty {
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
                if let notice = model.notice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
            }
            if filtered.isEmpty && model.indexReady && !model.loading && !model.indexing {
                Section {
                    ContentUnavailableView(
                        search.isEmpty ? "No course materials found" : "No results",
                        systemImage: search.isEmpty ? "books.vertical" : "magnifyingglass",
                        description: Text(search.isEmpty ? "Refresh or complete your TUM sign-in. Some Moodle layouts may not yet be supported." : "Try a different search.")
                    )
                    Button("Refresh") { model.refresh() }
                    Button("Sign in / open official page") { model.showPage() }
                }
            }
            ForEach(grouped, id: \.name) { group in
                Section(group.name) {
                    ForEach(group.items) { item in
                        Button {
                            search = ""
                            model.open(item.url)
                        } label: {
                            HStack(spacing: 13) {
                                Image(systemName: item.icon)
                                    .font(.title3.weight(.medium))
                                    .foregroundStyle(item.isCourse ? Color.blue : Color.orange)
                                    .frame(width: 44, height: 44)
                                    .background((item.isCourse ? Color.blue : Color.orange).opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.title).font(.body.weight(.medium)).foregroundStyle(.primary)
                                    Text(item.isCourse ? "Course" : materialKind(item))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            }.padding(.vertical, 5)
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $search, prompt: model.courseTitle == nil ? "Search courses" : "Search materials")
        .refreshable { model.refresh() }
        .background(Color(uiColor: .systemGroupedBackground))
    }
    private func materialKind(_ item: MoodleLink) -> String {
        let path = item.url.path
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
    var body: some View {
        NavigationStack {
            Group {
                if file.url.pathExtension.lowercased() == "pdf" {
                    MoodlePDFReader(url: file.url)
                } else if QLPreviewController.canPreview(file.url as NSURL) {
                    MoodleQuickLook(url: file.url)
                } else {
                    VStack(spacing: 16) {
                        Image(systemName: "doc.fill").font(.system(size: 54)).foregroundStyle(.secondary)
                        Text(file.url.lastPathComponent).font(.headline).multilineTextAlignment(.center)
                        Text("Use Share to save this file to Files or open it in a compatible app.").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        ShareLink(item: file.url) { Label("Share file", systemImage: "square.and.arrow.up") }.buttonStyle(.borderedProminent)
                    }.padding(24)
                }
            }.navigationTitle(file.url.lastPathComponent).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                    ToolbarItem(placement: .primaryAction) { ShareLink(item: file.url) }
                }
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
    private var pending: CheckedContinuation<Bool, Never>?
    private var timeout: Task<Void, Never>?
    private var expected: WKNavigation?
    init(dataStore: WKWebsiteDataStore) {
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
        let allowedPaths = ["/mod/folder/view.php", "/course/section.php"]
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
            expected = web.load(URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 15))
            timeout = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
                self?.cancel()
            }
        }
        guard loaded, !Task.isCancelled, allowed(web.url) else { return nil }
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
    @State private var requestedPage: Int?
    @State private var showPages = false
    var body: some View {
        VStack(spacing: 0) {
            if let document, count > 0 {
                MoodlePDFSurface(document: document, page: $page, requestedPage: $requestedPage)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack {
                    Button { requestedPage = max(1, page - 1) } label: { Image(systemName: "chevron.left") }
                        .disabled(page <= 1).accessibilityLabel("Previous page")
                    Spacer()
                    Button { showPages = true } label: {
                        Text("Page \(page) of \(count)").font(.subheadline.monospacedDigit())
                    }.accessibilityLabel("Go to page")
                    Spacer()
                    Button { requestedPage = min(count, page + 1) } label: { Image(systemName: "chevron.right") }
                        .disabled(page >= count).accessibilityLabel("Next page")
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
        .sheet(isPresented: $showPages) {
            NavigationStack {
                List(1...max(1, count), id: \.self) { number in
                    Button {
                        requestedPage = number
                        showPages = false
                    } label: {
                        HStack {
                            Text("Page \(number)")
                            Spacer()
                            if page == number { Image(systemName: "checkmark") }
                        }
                    }
                }.navigationTitle("Go to page")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { showPages = false } } }
            }
        }
    }
}

private struct MoodlePDFSurface: UIViewRepresentable {
    let document: PDFDocument
    @Binding var page: Int
    @Binding var requestedPage: Int?
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.backgroundColor = .secondarySystemBackground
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
            DispatchQueue.main.async { coordinator?.parent.page = number }
        }
        return view
    }
    func updateUIView(_ view: PDFView, context: Context) {
        context.coordinator.parent = self
        if view.document !== document { view.document = document; view.autoScales = true }
        if let number = requestedPage, let target = document.page(at: number - 1) {
            view.go(to: target)
            DispatchQueue.main.async {
                if requestedPage == number { requestedPage = nil }
            }
        }
    }
    static func dismantleUIView(_ view: PDFView, coordinator: Coordinator) {
        if let observer = coordinator.observer { NotificationCenter.default.removeObserver(observer) }
        coordinator.observer = nil
    }
    final class Coordinator {
        var parent: MoodlePDFSurface
        var observer: NSObjectProtocol?
        init(parent: MoodlePDFSurface) { self.parent = parent }
    }
}
