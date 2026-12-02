import UIKit
import WebKit
import Network

/// Full-screen web kiosk with self-repair.
/// - Loads the page at `KioskURL` (set at build time, never stored in the source).
/// - If that fails, shows `fallback.html` (a copy of the page bundled at build time) with the
///   live address as its origin, so the page can use data it saved earlier, and switches back
///   to live as soon as the server answers.
/// - Rebuilds the web view if its content process ends (iOS does this under memory pressure).
/// - Asks the page every minute whether it is healthy (`window.catalogShown === true`) and
///   restarts it after three failed checks.
/// - Reloads when the network returns; keeps navigation on the page's own site.
final class KioskViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {
    static let pageURL: URL = {
        let raw = Bundle.main.object(forInfoDictionaryKey: "KioskURL") as? String ?? ""
        return URL(string: raw) ?? URL(string: "about:blank")!
    }()
    static let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")
        + "(" + (Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?") + ")"

    private var webView: WKWebView!
    private let monitor = NWPathMonitor()
    private var isOnline = true
    private var showingFallback = false
    private var failedChecks = 0
    private var checkPending = false
    private var watchdog: Timer?
    private var liveProbe: Timer?

    override var prefersStatusBarHidden: Bool { return true }
    override var prefersHomeIndicatorAutoHidden: Bool { return true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white
        makeWebView()
        loadLive(reason: "launch")
        watchdog = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.healthCheck() }
        liveProbe = Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { [weak self] _ in self?.probeLive() }
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { self?.networkChanged(online: path.status == .satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "kiosk.network"))
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    // MARK: - Web view

    private func makeWebView() {
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView?.removeFromSuperview()

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()   // the page's saved data survives restarts
        let kiosk = """
        (function(){var s=document.createElement('style');
        s.textContent='*{-webkit-touch-callout:none!important}';
        document.documentElement.appendChild(s);window.isNativeApp=true;})();
        """
        config.userContentController.addUserScript(
            WKUserScript(source: kiosk, injectionTime: .atDocumentEnd, forMainFrameOnly: true))

        let wv = WKWebView(frame: view.bounds, configuration: config)
        wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsLinkPreview = false
        wv.allowsBackForwardNavigationGestures = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(wv)
        webView = wv
        failedChecks = 0
        checkPending = false
    }

    private func loadLive(reason: String) {
        showingFallback = false
        report("load live (\(reason))")
        webView.load(URLRequest(url: Self.pageURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
    }

    private func loadFallback() {
        guard !showingFallback,
              let path = Bundle.main.path(forResource: "fallback", ofType: "html"),
              let html = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        showingFallback = true
        webView.loadHTMLString(html, baseURL: Self.pageURL)
    }

    private func rebuild(reason: String) {
        report("rebuild web view: \(reason)")
        makeWebView()
        loadLive(reason: reason)
    }

    // MARK: - Self-repair

    private func healthCheck() {
        if checkPending {                       // the last check never answered: page is hung
            countFailure("page did not answer")
            checkPending = false
            return
        }
        checkPending = true
        webView.evaluateJavaScript("window.catalogShown === true") { [weak self] result, _ in
            guard let self = self else { return }
            self.checkPending = false
            if (result as? Bool) == true { self.failedChecks = 0 } else { self.countFailure("page not ready") }
        }
    }

    private func countFailure(_ why: String) {
        failedChecks += 1
        if failedChecks >= 3 { rebuild(reason: why) }
    }

    /// While the fallback copy is showing, check the server quietly and go live when it answers.
    private func probeLive() {
        guard showingFallback, isOnline else { return }
        let req = URLRequest(url: Self.pageURL.appendingPathComponent("version.txt"),
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        URLSession.shared.dataTask(with: req) { [weak self] _, response, _ in
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return }
            DispatchQueue.main.async { if self?.showingFallback == true { self?.loadLive(reason: "server back") } }
        }.resume()
    }

    private func networkChanged(online: Bool) {
        let cameBack = online && !isOnline
        isOnline = online
        if cameBack {
            if showingFallback { loadLive(reason: "network back") } else { healthCheck() }
        }
    }

    @objc private func becameActive() {
        UIApplication.shared.isIdleTimerDisabled = true
        healthCheck()
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    private func loadFailed(_ error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        if !showingFallback { loadFallback() }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        rebuild(reason: "web content process ended")
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { return decisionHandler(.cancel) }
        let home = Self.pageURL.host ?? ""
        let allowed = url.scheme == "about" || url.scheme == "data" || url.host == home
        // Photos and other sub-resources do not pass through here; this only blocks leaving the page.
        decisionHandler(allowed || navigationAction.targetFrame?.isMainFrame == false ? .allow : .cancel)
    }

    // MARK: - WKUIDelegate: no pop-up windows

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        return nil
    }

    // MARK: - Health reports: GET <KioskURL>/log?<message>, for the server's access log

    private func report(_ message: String) {
        guard var parts = URLComponents(url: Self.pageURL.appendingPathComponent("log"),
                                        resolvingAgainstBaseURL: false) else { return }
        parts.percentEncodedQuery = ("native app \(Self.appVersion): \(message) | iOS \(UIDevice.current.systemVersion)")
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)
        guard let url = parts.url else { return }
        URLSession.shared.dataTask(with: url).resume()
    }
}
