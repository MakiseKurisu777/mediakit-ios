import SwiftUI
import WebKit

struct Candidate: Identifiable, Equatable {
    let url: URL
    var page: URL?
    var verified: Bool
    var id: URL { url }
    var displayName: String { url.lastPathComponent.isEmpty ? (url.host ?? "HLS 视频") : url.lastPathComponent }
}

@MainActor
final class BrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    @Published private(set) var candidates: [Candidate] = []
    @Published private(set) var loading = false
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var displayedAddress = ""
    @Published var error: String?
    let view: WKWebView

    override init() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = true
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.preferredContentMode = .mobile
        let os = ProcessInfo.processInfo.operatingSystemVersion
        config.applicationNameForUserAgent = "Version/\(os.majorVersion).\(os.minorVersion) Mobile/15E148 Safari/604.1"
        let handler = WeakHandler()
        config.userContentController.add(handler, contentWorld: .page, name: "hlsCandidate")
        if let file = Bundle.main.url(forResource: "DetectHLS", withExtension: "js"),
           let source = try? String(contentsOf: file, encoding: .utf8) {
            config.userContentController.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart,
                                                                    forMainFrameOnly: false, in: .page))
        }
        view = WKWebView(frame: .zero, configuration: config)
        super.init()
        handler.owner = self
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
    }

    func open(_ address: String) {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = text.contains("://") ? text : "https://" + text
        guard let url = webURL(input), !text.isEmpty else { error = HLSError.address.localizedDescription; return }
        view.load(URLRequest(url: url))
    }

    func context(for candidate: Candidate) async -> RequestContext {
        let page = candidate.page ?? view.url.flatMap { webURL($0.absoluteString) }
        let agent = try? await view.evaluateJavaScript("navigator.userAgent") as? String
        let cookies = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
        return RequestContext(page: page, userAgent: agent, cookies: cookies)
    }

    private func record(_ url: URL, page: URL?, verified: Bool) {
        if let index = candidates.firstIndex(where: { $0.url == url }) {
            if verified && !candidates[index].verified {
                candidates[index].verified = true
                candidates[index].page = page ?? candidates[index].page
            }
        } else if candidates.count < 100 {
            candidates.append(Candidate(url: url, page: page, verified: verified))
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "hlsCandidate", let origin = message.frameInfo.request.url,
              let page = webURL(origin.absoluteString), let body = message.body as? [String: Any],
              let raw = body["url"] as? String, raw.utf8.count < 8192, let url = webURL(raw)
        else { return }
        let verified = body["manifest"] as? Bool == true
        guard verified || ["m3u8", "m3u"].contains(url.pathExtension.lowercased()) else { return }
        record(url, page: page, verified: verified)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        let mime = response.response.mimeType?.lowercased() ?? ""
        if let raw = response.response.url, let url = webURL(raw.absoluteString),
           mime.contains("mpegurl") || ["m3u8", "m3u"].contains(url.pathExtension.lowercased()) {
            record(url, page: webView.url.flatMap { webURL($0.absoluteString) }, verified: mime.contains("mpegurl"))
            if response.isForMainFrame { decisionHandler(.cancel); return }
        }
        decisionHandler(response.canShowMIMEType ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let scheme = action.request.url?.scheme?.lowercased() ?? ""
        decisionHandler(["http", "https", "about", "blob", "data"].contains(scheme) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, navigationAction.navigationType == .linkActivated,
           let url = navigationAction.request.url, webURL(url.absoluteString) != nil {
            webView.load(navigationAction.request)
        }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loading = true
        error = nil
        updateNavigation()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        candidates.removeAll()
        updateNavigation()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        updateNavigation()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showNavigationError(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showNavigationError(error)
    }

    private func showNavigationError(_ error: Error) {
        loading = false
        updateNavigation()
        let nsError = error as NSError
        if nsError.code == NSURLErrorCancelled || (nsError.domain == "WebKitErrorDomain" && nsError.code == 102) { return }
        self.error = "网页加载失败。\(error.localizedDescription)"
    }

    private func updateNavigation() {
        if let url = view.url { displayedAddress = url.absoluteString }
        canGoBack = view.canGoBack
        canGoForward = view.canGoForward
    }

    @MainActor
    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var owner: BrowserModel?
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            owner?.userContentController(userContentController, didReceive: message)
        }
    }
}

struct WebSurface: UIViewRepresentable {
    let browser: BrowserModel
    func makeUIView(context: Context) -> WKWebView { browser.view }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
