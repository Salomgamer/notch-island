import SwiftUI
import WebKit

@main
struct IslandApp: App {
    var body: some Scene {
        WindowGroup {
            IslandView()
                .ignoresSafeArea()
                .background(Color(red: 0.106, green: 0.141, blue: 0.188).ignoresSafeArea())
                .preferredColorScheme(.dark) // white status bar text
        }
    }
}

struct IslandView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let coordinator = context.coordinator
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(coordinator, name: "island")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.scrollView.isScrollEnabled = false
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        coordinator.attach(view)
        coordinator.load(Coordinator.home, in: view)

        // Picture in Picture needs its source layer on screen; the page covers it.
        let container = UIView()
        coordinator.floating.layer.frame = CGRect(x: 40, y: 300, width: 320, height: 100)
        container.layer.addSublayer(coordinator.floating.layer)
        view.frame = container.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(view)
        return container
    }

    func updateUIView(_ view: UIView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        // Must match the redirect URI registered with Spotify.
        static let home = URL(string: "https://salomgamer.github.io/notch-island/")!
        private var expected: URL?
        private weak var page: WKWebView?
        let floating = FloatingWindow()
        private let spotify = SpotifyClient()

        func attach(_ view: WKWebView) {
            page = view
            spotify.onUpdate = { [weak self] in self?.tell($0) }
            floating.song = { [weak self] in self?.spotify.song.map { ($0, self?.spotify.art) } }
            floating.onChange = { [weak self] on, message in
                self?.tell(["float": on, "msg": message])
                if !on, UIApplication.shared.applicationState == .background { self?.spotify.pause() }
            }
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(entered), name: UIApplication.willEnterForegroundNotification, object: nil)
            center.addObserver(self, selector: #selector(left), name: UIApplication.didEnterBackgroundNotification, object: nil)
        }

        @objc private func entered() { spotify.resume() }
        @objc private func left() { if !floating.isOn { spotify.pause() } }

        private func tell(_ message: [String: Any]) {
            guard let page, page.url?.host == Self.home.host else { return }
            page.callAsyncJavaScript("window.fromNative && window.fromNative(m)", arguments: ["m": message], in: nil, in: .page)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            // Sign-in pages share this web view, so only Island's own page may talk to the app.
            guard message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.host == Self.home.host,
                  let body = message.body as? [String: Any] else { return }
            switch body["type"] as? String {
            case "state": floating.clock = ClockState(body)
            case "spotify": spotify.adopt(body)
            case "float": body["on"] as? Bool == true ? floating.start() : floating.stop()
            default: break
            }
        }

        /// Shows the bundled page under the site's address, so it works offline
        /// and Spotify sign-in can return to it.
        func load(_ url: URL, in view: WKWebView) {
            guard let file = Bundle.main.url(forResource: "index", withExtension: "html"),
                  let html = try? String(contentsOf: file, encoding: .utf8) else { return }
            expected = url
            view.scrollView.isScrollEnabled = false
            view.loadHTMLString(html, baseURL: url)
        }

        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url, action.targetFrame?.isMainFrame ?? true else {
                return decisionHandler(.allow)
            }
            if url.host == Self.home.host, url.path.hasPrefix("/notch-island"), url != expected {
                decisionHandler(.cancel)
                load(url, in: view)
                return
            }
            if let scheme = url.scheme, !["https", "http", "about", "data", "blob"].contains(scheme) {
                decisionHandler(.cancel)
                UIApplication.shared.open(url)
                return
            }
            // Sign-in pages can be taller than the screen; Island itself is not.
            if url.host != Self.home.host, url.scheme == "https", action.targetFrame != nil {
                view.scrollView.isScrollEnabled = true
            }
            decisionHandler(.allow)
        }

        func webView(_ view: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = action.request.url { UIApplication.shared.open(url) }
            return nil
        }

        // Without this, losing the connection during sign-in would strand the user.
        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let e = error as NSError
            if e.domain == NSURLErrorDomain, e.code != NSURLErrorCancelled { load(Self.home, in: view) }
        }

        func webViewWebContentProcessDidTerminate(_ view: WKWebView) { load(Self.home, in: view) }
    }
}
