import Combine
import SwiftUI
import WebKit

/// Displays the active paired server's unauthenticated web UI in the Web tab.
///
/// The Web tab uses the currently selected Home or Away server URL. It does not attach the
/// Keychain credential used by native API requests. Its single custom header row contains the
/// app-return and refresh controls; Back to app returns to Today.
struct WebPortalView: View {
    @ObservedObject var model: AppModel
    /// Returns to the native app tab selected by the host.
    let onBackToApp: () -> Void
    @StateObject private var browser = WebPortalBrowser()

    private var serverURL: URL? {
        guard let rawURL = model.pairedServerURL,
              let url = URL(string: rawURL),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host != nil else {
            return nil
        }
        return url
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    onBackToApp()
                } label: {
                    Label("Back to app", systemImage: "chevron.left")
                }
                .accessibilityIdentifier("web-back-to-app")

                Spacer()

                Button(action: { browser.reload() }) {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("Refresh web UI")
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.regularMaterial)
            .zIndex(1)

            Group {
                if let serverURL {
                    WebPortalRepresentable(browser: browser)
                        .overlay {
                            if let errorMessage = browser.errorMessage {
                                ContentUnavailableView {
                                    Label("Web UI unavailable", systemImage: "wifi.exclamationmark")
                                } description: {
                                    Text(errorMessage)
                                } actions: {
                                    Button("Retry") { browser.reload() }
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.background)
                            }
                        }
                        .overlay(alignment: .top) {
                            if browser.isLoading {
                                ProgressView()
                                    .controlSize(.small)
                                    .padding(.top, 8)
                            }
                        }
                        .task(id: serverURL) {
                            browser.load(serverURL)
                        }
                } else {
                    ContentUnavailableView(
                        "Web UI unavailable",
                        systemImage: "globe",
                        description: Text("The paired server address is unavailable.")
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Owns the WebKit view and exposes its navigation state to the SwiftUI controls.
@MainActor
private final class WebPortalBrowser: NSObject, ObservableObject, WKNavigationDelegate {
    let webView = WKWebView()

    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private var requestedURL: URL?

    override init() {
        super.init()
        webView.navigationDelegate = self
    }

    func load(_ url: URL) {
        guard requestedURL != url else { return }
        requestedURL = url
        errorMessage = nil
        webView.load(URLRequest(url: url))
    }

    func reload() {
        errorMessage = nil
        if webView.url != nil {
            webView.reload()
        } else if let requestedURL {
            webView.load(URLRequest(url: requestedURL))
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation?) {
        isLoading = true
        errorMessage = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        isLoading = webView.isLoading
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation?,
        withError error: Error
    ) {
        navigationFailed(error)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation?,
        withError error: Error
    ) {
        navigationFailed(error)
    }

    private func navigationFailed(_ error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else {
            isLoading = webView.isLoading
            return
        }
        isLoading = false
        errorMessage = error.localizedDescription
    }
}

/// Hosts the browser's WebKit view in the SwiftUI tab.
private struct WebPortalRepresentable: UIViewRepresentable {
    let browser: WebPortalBrowser

    func makeUIView(context: Context) -> WKWebView {
        browser.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
