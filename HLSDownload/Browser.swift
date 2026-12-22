import SwiftUI
import WebKit

struct Candidate: Identifiable, Equatable, Sendable {
    let url: URL
    var page: URL?
    var verified: Bool
    var id: URL { url }
    var displayName: String { url.lastPathComponent.isEmpty ? (url.host ?? "HLS 视频") : url.lastPathComponent }
}

@MainActor
final class BrowserTabs: ObservableObject {
    @Published private(set) var tabs: [BrowserModel] = []
    @Published private(set) var selectedID: UUID?

    var active: BrowserModel? { tabs.first { $0.id == selectedID } }

    init() { open() }

    func open(_ request: URLRequest? = nil) {
        let tab = BrowserModel()
        tab.openNewTab = { [weak self] in self?.open($0) }
        tabs.append(tab)
        select(tab.id)
        if let request { tab.view.load(request) }
    }

    func select(_ id: UUID) {
        guard id != selectedID, tabs.contains(where: { $0.id == id }) else { return }
        active?.view.pauseAllMediaPlayback(completionHandler: nil)
        selectedID = id
    }

    func close(_ tab: BrowserModel) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tab.view.pauseAllMediaPlayback(completionHandler: nil)
        tab.view.stopLoading()
        tabs.remove(at: index)
        if tabs.isEmpty { open() }
        else if selectedID == tab.id { select(tabs[min(index, tabs.count - 1)].id) }
    }
}

@MainActor
final class BrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let id = UUID()
    @Published private(set) var candidates: [Candidate] = []
    @Published private(set) var loading = false
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var displayedAddress = ""
    @Published private(set) var pageTitle = ""
    @Published private(set) var toolbarCollapsed = false
    @Published var error: String?
    let view: WKWebView
    var openNewTab: ((URLRequest) -> Void)?
    private var panBaseline: CGFloat = 0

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
        view.scrollView.panGestureRecognizer.addTarget(self, action: #selector(pagePan(_:)))
    }

    func open(_ address: String) {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = text.contains("://") ? text : "https://" + text
        guard let url = webURL(input), !text.isEmpty else { error = HLSError.address.localizedDescription; return }
        view.load(URLRequest(url: url))
    }

    func setToolbarCollapsed(_ collapsed: Bool) {
        guard collapsed != toolbarCollapsed else { return }
        toolbarCollapsed = collapsed
    }

    @objc private func pagePan(_ pan: UIPanGestureRecognizer) {
        let movement = pan.translation(in: view).y
        if pan.state == .began { panBaseline = movement; return }
        guard pan.state == .changed, abs(movement - panBaseline) >= 36 else { return }
        let scrollingDown = movement < panBaseline
        panBaseline = movement
        let scroll = view.scrollView
        if !scrollingDown { setToolbarCollapsed(false) }
        else if scroll.contentSize.height > scroll.bounds.height + 48,
                scroll.contentOffset.y + scroll.adjustedContentInset.top > 34 {
            setToolbarCollapsed(true)
        }
    }

    func context(for candidate: Candidate) async -> RequestContext {
        var context = await context()
        context.page = candidate.page ?? context.page
        return context
    }

    func context() async -> RequestContext {
        let page = view.url.flatMap { webURL($0.absoluteString) }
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
            openNewTab?(navigationAction.request)
        }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loading = true
        error = nil
        setToolbarCollapsed(false)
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
        pageTitle = view.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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
