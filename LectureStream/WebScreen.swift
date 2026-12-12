import SwiftUI
import WebKit

@MainActor final class WebState: ObservableObject {
    @Published var host = "tum.live"
    @Published var loading = true
    @Published var error: String?
    weak var webView: WKWebView?
    func reload() { error = nil; webView?.reload() }
}
struct OfficialWebView: UIViewRepresentable {
    let url: URL
    @ObservedObject var state: WebState
    var onLoaded: (() -> Void)? = nil
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = TUMAPI.dataStore
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator; web.uiDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        state.webView = web
        web.load(URLRequest(url: url))
        return web
    }
    func updateUIView(_ web: WKWebView, context: Context) { context.coordinator.parent = self }
    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) { web.stopLoading(); web.navigationDelegate = nil; web.uiDelegate = nil }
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
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { parent.state.loading = false; parent.state.host = webView.url?.host ?? "tum.live"; parent.onLoaded?() }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
        private func failed(_ error: Error) { parent.state.loading = false; if (error as NSError).code != NSURLErrorCancelled { parent.state.error = error.localizedDescription } }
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
            OfficialWebView(url: url, state: state, onLoaded: onLoaded)
        }
    }
}
struct LoginScreen: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) var dismiss
    @StateObject private var web = WebState()
    @State private var checking = false
    @State private var message: String?
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text("Use your university account on the official sign-in page. LectureStream does not ask for or store your password.")
                    .font(.footnote).foregroundStyle(.secondary).padding()
                WebPanel(url: URL(string: "https://tum.live/login")!, state: web)
                if let message { Text(message).font(.footnote).foregroundStyle(.secondary).padding(8) }
                Button { Task { await verify() } } label: {
                    HStack { if checking { ProgressView().tint(.white) }; Text("I've signed in — continue").bold() }.frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).disabled(checking).padding()
            }.navigationTitle("TUM sign in").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }
    private func verify() async {
        checking = true; defer { checking = false }
        do {
            guard try await store.api.account() != nil else { message = "No active TUM Live session yet. Finish signing in above."; return }
            dismiss(); await store.refresh()
        } catch { message = "Sign-in could not be verified. \(error.localizedDescription)" }
    }
}
struct PlayerScreen: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) var dismiss
    let video: Video
    @StateObject private var web = WebState()
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                WebPanel(url: video.watchURL, state: web)
                VStack(alignment: .leading, spacing: 8) {
                    Text(video.lecture.title).font(.title3.bold())
                    Text(video.courseName).font(.subheadline).foregroundStyle(.secondary)
                    HStack {
                        Button { store.toggle(video) } label: { Label(store.isSaved(video) ? "Saved" : "Save", systemImage: store.isSaved(video) ? "bookmark.fill" : "bookmark") }.buttonStyle(.bordered)
                        ShareLink(item: video.watchURL) { Label("Share", systemImage: "square.and.arrow.up") }.buttonStyle(.bordered)
                        Spacer()
                    }
                    Text("Playback, speed and fullscreen use TUM Live's official controls.").font(.caption).foregroundStyle(.secondary)
                }.padding().frame(maxWidth: .infinity, alignment: .leading).background(.background)
            }.navigationTitle("Now watching").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
    }
}
