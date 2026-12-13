import SwiftUI
import WebKit
import QuickLook
import UIKit

struct MoodleLink: Identifiable {
    let title: String
    let url: URL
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

struct MoodleFile: Identifiable {
    let url: URL
    var id: URL { url }
}

@MainActor final class MoodleBrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    static let home = URL(string: "https://www.moodle.tum.de/my/courses.php")!
    private let dataStore = WKWebsiteDataStore(forIdentifier: UUID(uuidString: "4B283BA9-C9FC-4C72-AC16-8737D1B48195")!)
    @Published private(set) var links: [MoodleLink] = []
    @Published private(set) var title = "My courses"
    @Published private(set) var host = "www.moodle.tum.de"
    @Published private(set) var loading = false
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var downloading = false
    @Published var notice: String?
    @Published var nativeMode = false
    @Published var preview: MoodleFile?
    @Published private(set) var lastFile: MoodleFile?
    private var scanTask: Task<Void, Never>?
    private var webPreference = false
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
    func homePage() { open(Self.home) }
    func dashboard() { open(URL(string: "https://www.moodle.tum.de/my/")!) }
    func calendar() { open(URL(string: "https://www.moodle.tum.de/calendar/view.php?view=upcoming")!) }
    func open(_ url: URL) {
        guard !resetting, allowed(url) else { notice = "This link is outside the approved TUM / LRZ domains."; return }
        webPreference = false
        nativeMode = false
        webView.load(URLRequest(url: url))
    }
    func back() {
        guard webView.canGoBack else { return }
        webPreference = false
        nativeMode = false
        webView.goBack()
    }
    func forward() {
        guard webView.canGoForward else { return }
        webPreference = false
        nativeMode = false
        webView.goForward()
    }
    func refresh() {
        if webView.url == nil { homePage() }
        else { webPreference = false; webView.reload() }
    }
    func showPage() { webPreference = true; nativeMode = false }
    func showList() {
        webPreference = false
        if !links.isEmpty { nativeMode = true }
        else { scheduleScan(); notice = "The native list reads available course and material links from the current Moodle page. Use the page if it has no list." }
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

    // Read only links rendered for the signed-in user on actual Moodle pages.
    // Never inspect login forms, input values, cookies, tokens, or other origins.
    private func scheduleScan() {
        scanTask?.cancel()
        scanTask = Task { [weak self] in
            for delay: UInt64 in [0, 700_000_000, 1_800_000_000] {
                if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
                guard let self, !Task.isCancelled else { return }
                await self.scan()
            }
        }
    }
    private func scan() async {
        guard let page = webView.url, isMoodle(page) else { return }
        let path = page.path
        guard path == "/my/" || path == "/my" || path == "/my/index.php" || path == "/my/courses.php" || path == "/course/view.php" || path == "/course/section.php" || path == "/mod/folder/view.php" else { return }
        let script = """
        (() => {
          const root = document.querySelector('#region-main') || document.querySelector('main') || document.querySelector('[role=main]');
          if (!root) return [];
          const inCourse = location.pathname.startsWith('/course/') || location.pathname.startsWith('/mod/folder/');
          const output = []; const seen = new Set();
          for (const a of root.querySelectorAll('a[href]')) {
            if (!a.getClientRects().length || getComputedStyle(a).visibility === 'hidden') continue;
            const u = new URL(a.href, location.href);
            if (u.origin !== location.origin || u.protocol !== 'https:') continue;
            const isCourse = u.pathname === '/course/view.php' && /^\\d+$/.test(u.searchParams.get('id') || '');
            const isMaterial = /^\\/mod\\/[a-z_]+\\/view\\.php$/.test(u.pathname) ||
                u.pathname.startsWith('/pluginfile.php/') || u.pathname === '/course/section.php';
            if (inCourse ? !isMaterial : !isCourse) continue;
            const text = (a.innerText || a.getAttribute('aria-label') || a.getAttribute('title') || '').replace(/\\s+/g,' ').trim();
            if (!text || text.length > 500 || seen.has(u.href)) continue;
            seen.add(u.href); output.push({title:text, url:u.href});
            if (output.length >= 500) break;
          }
          return output;
        })()
        """
        guard let result = try? await webView.evaluateJavaScript(script) as? [[String: String]],
              !Task.isCancelled, webView.url == page else { return }
        var seen = Set<URL>()
        let parsed = result.compactMap { entry -> MoodleLink? in
            guard let name = entry["title"], let raw = entry["url"], let url = URL(string: raw), isMoodle(url), seen.insert(url).inserted else { return nil }
            return MoodleLink(title: name, url: url)
        }
        links = parsed
        if !parsed.isEmpty && !webPreference { nativeMode = true }
        if parsed.isEmpty { nativeMode = false }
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
        scanTask?.cancel()
        loading = true
        notice = nil
        links = []
        nativeMode = false
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        updateNavigation()
        if isMoodle(webView.url) {
            title = webView.title ?? "TUM Moodle"
            scheduleScan()
        } else { title = "University sign-in" }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loading = false; nativeMode = false; links = []
        notice = "Moodle page closed by iOS. Tap Reload to reopen it."
    }
    private func failed(_ error: Error) {
        loading = false
        updateNavigation()
        if (error as NSError).code != NSURLErrorCancelled && (error as NSError).code != 102 {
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
        preview = item
        notice = nil
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let key = ObjectIdentifier(download)
        if let file = destinations.removeValue(forKey: key) { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        transfers.removeValue(forKey: key)
        downloading = !transfers.isEmpty
        if !resetting { notice = "File download failed. Try opening the material again." }
    }
    func resetSession() async {
        guard !resetting else { return }
        resetting = true
        scanTask?.cancel()
        webView.stopLoading()
        for download in Array(transfers.values) { download.cancel { _ in } }
        transfers = [:]; destinations = [:]; downloading = false
        links = []; nativeMode = false; preview = nil; lastFile = nil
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
        model.links.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 16) {
                    Button { model.back() } label: { Image(systemName: "chevron.left") }.disabled(!model.canGoBack).accessibilityLabel("Go back")
                    Button { model.forward() } label: { Image(systemName: "chevron.right") }.disabled(!model.canGoForward).accessibilityLabel("Go forward")
                    Spacer()
                    Label(model.host, systemImage: "lock.fill").font(.caption.monospaced()).lineLimit(1).foregroundStyle(.secondary)
                    Spacer()
                    Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("Reload")
                    if model.loading || model.downloading { ProgressView().controlSize(.small) }
                }.padding(.horizontal).padding(.vertical, 10).background(.bar)
                if let notice = model.notice {
                    HStack {
                        Text(notice).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button { model.notice = nil } label: { Image(systemName: "xmark") }
                    }.padding(10)
                }
                HStack {
                    Button { search = ""; model.homePage() } label: { Label("Courses", systemImage: "books.vertical") }
                    Button { model.dashboard() } label: { Label("Dashboard", systemImage: "rectangle.grid.2x2") }
                    Button { model.calendar() } label: { Label("Calendar", systemImage: "calendar") }
                }.font(.caption).buttonStyle(.bordered).padding(.vertical, 8)
                HStack {
                    Button { model.showList() } label: { Label("Quick list", systemImage: "list.bullet") }
                        .tint(model.nativeMode ? .accentColor : .secondary)
                    Button { model.showPage() } label: { Label("Moodle page", systemImage: "globe") }
                        .tint(model.nativeMode ? .secondary : .accentColor)
                }.font(.caption).buttonStyle(.bordered).padding(.bottom, 8)
                Divider()
                ZStack {
                    // Keep the authenticated web surface mounted while displaying the native index.
                    MoodleWebSurface(model: model)
                        .opacity(model.nativeMode ? 0 : 1)
                        .allowsHitTesting(!model.nativeMode)
                        .accessibilityHidden(model.nativeMode)
                    if model.nativeMode {
                        VStack(spacing: 0) {
                            HStack {
                                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                                TextField("Search courses or materials", text: $search)
                                if !search.isEmpty {
                                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }.foregroundStyle(.secondary)
                                }
                            }.padding(11).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10)).padding()
                            List {
                                Section {
                                    if filtered.isEmpty { Text("No matching items").foregroundStyle(.secondary) }
                                    ForEach(filtered) { item in
                                        Button {
                                            search = ""
                                            model.open(item.url)
                                        } label: {
                                            HStack(spacing: 12) {
                                                Image(systemName: item.icon).foregroundStyle(.orange).frame(width: 30)
                                                Text(item.title).foregroundStyle(.primary)
                                                Spacer()
                                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                            }.padding(.vertical, 4)
                                        }.buttonStyle(.plain)
                                    }
                                } header: { Text(model.title) }
                                Section { Button("Open complete Moodle page") { model.showPage() } }
                            }.listStyle(.insetGrouped)
                        }.background(Color(uiColor: .systemGroupedBackground))
                    }
                }
            }
            .navigationTitle("TUM Moodle").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(action: onCampus) { Label("Campus", systemImage: "square.grid.2x2") } }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        if let file = model.lastFile {
                            Button { model.preview = file } label: { Label("Last downloaded file", systemImage: "doc") }
                        }
                        Button { model.showPage() } label: { Label("Official Moodle page", systemImage: "globe") }
                        Button(role: .destructive) { confirmReset = true } label: { Label("Clear Moodle session", systemImage: "person.crop.circle.badge.xmark") }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .task { model.start() }
            .confirmationDialog("Clear Moodle sign-in and temporary files?", isPresented: $confirmReset) {
                Button("Clear Moodle session", role: .destructive) { Task { await model.resetSession() } }
            }
            .sheet(item: $model.preview) { file in MoodleFileSheet(file: file) }
        }
    }
}

private struct MoodleFileSheet: View {
    let file: MoodleFile
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Group {
                if QLPreviewController.canPreview(file.url as NSURL) {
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
