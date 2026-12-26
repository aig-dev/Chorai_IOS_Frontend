import CoreFlow
import SwiftUI
import WebKit

struct WebView: UIViewRepresentable {
    let url: URL
    @Binding var isLoading: Bool
    @Binding var showError: Bool

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        var target = url
        #if DEBUG && targetEnvironment(simulator)
        if url == ChoraiWebDestination.report, ProcessInfo.processInfo.arguments.contains("--ui-test-report"),
           APIConfiguration.environmentLabel == "override", let root = URL(string: APIConfiguration.baseURL),
           root.host == "127.0.0.1", root.port != nil {
            target = root.appendingPathComponent("report")
        }
        #endif
        webView.load(URLRequest(url: target))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(isLoading: $isLoading, showError: $showError)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        @Binding var isLoading: Bool
        @Binding var showError: Bool

        init(isLoading: Binding<Bool>, showError: Binding<Bool>) {
            _isLoading = isLoading
            _showError = showError
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            guard navigationResponse.isForMainFrame,
                  let response = navigationResponse.response as? HTTPURLResponse,
                  response.statusCode >= 400 else { return .allow }
            // A submission error belongs to the loaded form. Keep any input in place.
            if isLoading { fail() }
            return .cancel
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoading = false
            showError = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { fail() }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if isLoading, (error as NSError).code != NSURLErrorCancelled { fail() }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail() }

        private func fail() {
            isLoading = false
            showError = true
        }
    }
}

struct WebViewPage: View {
    let url: URL
    let title: String
    @State private var isLoading = true
    @State private var showError = false
    @State private var attempt = 0

    var body: some View {
        ZStack {
            WebView(url: url, isLoading: $isLoading, showError: $showError)
                .id(attempt)
                .opacity(isLoading || showError ? 0 : 1)
                .allowsHitTesting(!isLoading && !showError)
                .accessibilityHidden(isLoading || showError)
                .ignoresSafeArea(.all)
            if showError {
                VStack(spacing: 12) {
                    Text("Couldn’t load \(title).").foregroundStyle(.secondary)
                    Button("Retry") {
                        isLoading = true
                        showError = false
                        attempt += 1
                    }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("web.retry")
                }
            } else if isLoading {
                ProgressView().accessibilityLabel("Loading \(title)")
            }
        }
        .background(ChoraiTheme.background)
    }
}

#Preview {
    WebViewPage(url: ChoraiWebDestination.terms, title: "Terms of Service")
}
