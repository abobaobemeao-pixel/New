import SwiftUI
import WebKit

@MainActor final class WebState: ObservableObject {
    @Published var host = "tum.live"
    @Published var loading = true
    @Published var error: String?
    @Published var automaticPending = false
    private var automaticAttempted = false
    private var inspectingForm = false
    private var automaticTimeout: Task<Void, Never>?
    weak var webView: WKWebView?
    init(automatic: Bool = false) { automaticPending = automatic }
    func startAutomaticTimeout() {
        guard automaticPending, automaticTimeout == nil else { return }
        automaticTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 45_000_000_000)
            guard !Task.isCancelled else { return }
            self?.error = "Automatic sign-in did not finish. You can continue on the official sign-in page."
            self?.showManualLogin()
        }
    }
    func showManualLogin() {
        automaticPending = false
        automaticTimeout?.cancel(); automaticTimeout = nil
    }
    func tryAutomaticLogin(_ web: WKWebView) async {
        guard automaticPending, !inspectingForm, let url = web.url else { return }
        guard CampusUniversityAccount.trustedIdentityPage(url) else {
            // Approved intermediate pages may redirect without a password form.
            // Let the bounded timeout handle an unknown or manual challenge.
            return
        }
        inspectingForm = true
        defer { inspectingForm = false }
        let hasPassword = (try? await web.evaluateJavaScript("!!document.querySelector('input[type=password]:not([disabled])')")) as? Bool
        guard automaticPending, web.url == url, hasPassword == true else { return }
        guard !automaticAttempted else {
            error = "The university sign-in form requires your attention."
            showManualLogin()
            return
        }
        automaticAttempted = true
        let submitted = await CampusUniversityAccount.shared.submitOfficialLogin(in: web)
        if !submitted && web.url == url && !web.isLoading {
            // WebKit can interrupt the JS result when form submission navigates.
            // Do not immediately cancel the automatic session on that race.
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard automaticPending, web.url == url, !web.isLoading else { return }
            error = "Automatic password submission could not be confirmed. Continue on the official sign-in page."
            showManualLogin()
        }
    }
    func reload() { error = nil; webView?.reload() }
}
struct OfficialWebView: NSViewRepresentable {
    let url: URL
    @ObservedObject var state: WebState
    var onLoaded: (() -> Void)? = nil
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = TUMAPI.dataStore
        config.mediaTypesRequiringUserActionForPlayback = .all
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator; web.uiDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        state.webView = web
        state.startAutomaticTimeout()
        web.load(URLRequest(url: url))
        return web
    }
    func updateNSView(_ web: WKWebView, context: Context) { context.coordinator.parent = self }
    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) { web.stopLoading(); web.navigationDelegate = nil; web.uiDelegate = nil }
    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: OfficialWebView
        init(_ parent: OfficialWebView) { self.parent = parent }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
            if navigationAction.targetFrame?.isMainFrame != false {
                let host = url.host?.lowercased() ?? ""
                guard url.scheme == "https", host == "tum.live" || host == "tum.de" || host.hasSuffix(".tum.de") || host == "lrz.de" || host.hasSuffix(".lrz.de") else {
                    parent.state.error = "This link leads outside the approved TUM / LRZ domains. It was not opened."
                    decisionHandler(.cancel); return
                }
                parent.state.host = host
            }
            decisionHandler(.allow)
        }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }; return nil
        }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { parent.state.loading = true; parent.state.error = nil }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.state.loading = false
            parent.state.host = webView.url?.host ?? "tum.live"
            if parent.state.automaticPending && parent.state.host != "tum.live" {
                Task { await parent.state.tryAutomaticLogin(webView) }
            }
            parent.onLoaded?()
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
        private func failed(_ error: Error) {
            let failure = error as NSError
            if failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled { return }
            parent.state.loading = false
            parent.state.showManualLogin()
            parent.state.error = error.localizedDescription
        }
    }
}
struct WebPanel: View {
    let url: URL
    @ObservedObject var state: WebState
    var onLoaded: (() -> Void)? = nil
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "lock.fill").foregroundStyle(.secondary)
                Text(state.host).font(.footnote.monospaced()).lineLimit(1)
                Spacer()
                if state.loading { ProgressView().controlSize(.small) }
                Button { state.reload() } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("Reload page")
            }.padding(.horizontal).padding(.vertical, 10).background(.thinMaterial)
            if let error = state.error { Text(error).font(.footnote).foregroundStyle(.orange).padding(10) }
            ZStack {
                OfficialWebView(url: url, state: state, onLoaded: onLoaded)
                    .allowsHitTesting(!state.automaticPending)
                    .accessibilityHidden(state.automaticPending)
                if state.automaticPending {
                    VStack(spacing: 16) {
                        ProgressView()
                        Text("Signing in securely…")
                        Button("Use manual sign-in") { state.showManualLogin() }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: .windowBackgroundColor))
                }
            }
        }
    }
}
struct LoginScreen: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) var dismiss
    @StateObject private var web = WebState(automatic: CampusUniversityAccount.shared.remembered)
    @State private var checking = false
    @State private var message: String?
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text("CampusStream uses the official university sign-in. Saved credentials remain in Apple Keychain; manual verification may be required.")
                    .font(.footnote).foregroundStyle(.secondary).padding()
                WebPanel(url: URL(string: "https://tum.live/login")!, state: web)
                if let message { Text(message).font(.footnote).foregroundStyle(.secondary).padding(8) }
                Button { Task { await verify() } } label: {
                    HStack { if checking { ProgressView().tint(.white) }; Text("I've signed in — continue").bold() }.frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).disabled(checking).padding()
            }.navigationTitle("TUM sign in")
                .task { await monitorAutomaticLogin() }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { store.showLogin = false } } }
        }
    }
    private func monitorAutomaticLogin() async {
        while web.automaticPending && !Task.isCancelled {
            // Wait for the browser to finish navigation and for WebKit cookies
            // to reach the API. A valid users/me response, not the URL path,
            // determines whether authentication succeeded.
            if let browser = web.webView, !browser.isLoading,
               browser.url?.host?.lowercased() == "tum.live" {
                await verify(automatic: true)
            }
            do { try await Task.sleep(nanoseconds: 750_000_000) } catch { return }
        }
    }
    private func verify(automatic: Bool = false) async {
        guard !checking else { return }
        checking = true; defer { checking = false }
        do {
            guard try await store.api.account() != nil else {
                if !automatic { web.showManualLogin(); message = "No active TUM Live session yet. Finish signing in above." }
                return
            }
            // Refresh before dismissing. A SwiftUI .task can be cancelled when
            // the sheet disappears, leaving account/course data half loaded.
            await store.refresh()
            guard !Task.isCancelled, store.account != nil, store.error == nil else {
                web.showManualLogin()
                message = store.error ?? "Could not finish loading your courses. Try Continue again."
                return
            }
            web.showManualLogin()
            store.showLogin = false
        } catch {
            if Task.isCancelled { return }
            if !automatic { web.showManualLogin(); message = "Sign-in could not be verified. \(error.localizedDescription)" }
        }
    }
}
