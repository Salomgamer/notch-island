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

    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView(frame: .zero)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.scrollView.isScrollEnabled = false
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        context.coordinator.load(Coordinator.home, in: view)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        // Must match the redirect URI registered with Spotify.
        static let home = URL(string: "https://salomgamer.github.io/notch-island/")!
        private var expected: URL?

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
