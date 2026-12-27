import SwiftUI
import UIKit
import WebKit

/// 主观视角片单 (static, bundled): the 2MB single-file page
/// ships as an app resource (App/Resources/pov-index.html)
/// and is loaded from the local bundle only when this
/// screen is opened — nothing is read at app launch or
/// when the 我的 tab renders, so entry stays instant.
/// loadFileURL lets WebKit stream/parse the file off the
/// main thread; Swift never reads the 2MB into a String.
/// The page itself (search / tabs / favorites in
/// localStorage / 番号 copy) works offline; only its
/// remote cover images need the network, and they are
/// already loading="lazy" in the page.
struct POVListView: View {
    @State private var isLoading = true
    @State private var loadFailed = false
    @State private var reloadToken = 0

    /// Bundled page location; nil only if the resource
    /// failed to ship, which the unit test guards.
    static var bundledURL: URL? {
        Bundle.main.url(forResource: "pov-index",
                        withExtension: "html")
    }

    var body: some View {
        ZStack {
            if let url = Self.bundledURL {
                POVWebView(url: url,
                           reloadToken: reloadToken,
                           isLoading: $isLoading,
                           loadFailed: $loadFailed)
                    .accessibilityIdentifier("pov-webview")
            } else {
                missingResource
            }
            if isLoading, !loadFailed {
                loadingOverlay
            }
            if loadFailed {
                failureOverlay
            }
        }
        .navigationTitle("主观视角片单")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    loadFailed = false
                    isLoading = true
                    reloadToken += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("重新加载片单")
                .accessibilityIdentifier("pov-reload")
            }
        }
    }

    private var loadingOverlay: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text("正在打开片单…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .background(.ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: 14))
        .accessibilityIdentifier("pov-loading")
    }

    private var failureOverlay: some View {
        VStack(spacing: 10) {
            Text("片单加载失败")
                .font(.headline)
            Button("重试") {
                loadFailed = false
                isLoading = true
                reloadToken += 1
            }
            .buttonStyle(.pbBordered())
            .accessibilityIdentifier("pov-retry")
        }
        .padding(18)
        .background(.ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: 14))
    }

    private var missingResource: some View {
        Text("片单文件缺失，请更新 App。")
            .foregroundStyle(.orange)
            .padding()
            .accessibilityIdentifier("pov-missing")
    }
}

/// WKWebView wrapper for the bundled page. A native copy
/// bridge backs the page's 复制番号 buttons:
/// navigator.clipboard is not guaranteed on a file://
/// origin, so taps are intercepted (capture phase) and
/// the code is handed to UIPasteboard natively; the
/// button still flips to 已复制 ✓ exactly as the page
/// does. External http(s) links (LTX 详情 etc.) open in
/// the system browser instead of trapping the user in
/// the bundled page with no address bar.
private struct POVWebView: UIViewRepresentable {
    let url: URL
    let reloadToken: Int
    @Binding var isLoading: Bool
    @Binding var loadFailed: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(isLoading: $isLoading,
                    loadFailed: $loadFailed)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Default (persistent) store: the page's
        // localStorage favorites survive relaunches.
        config.websiteDataStore = .default()
        let controller = config.userContentController
        controller.add(context.coordinator, name: "pbCopy")
        controller.addUserScript(Self.copyBridgeScript)
        let webView = WKWebView(frame: .zero,
                                configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = false
        context.coordinator.loadedToken = reloadToken
        webView.loadFileURL(
            url,
            allowingReadAccessTo: url.deletingLastPathComponent())
        return webView
    }

    func updateUIView(_ webView: WKWebView,
                      context: Context) {
        guard context.coordinator.loadedToken != reloadToken
        else { return }
        context.coordinator.loadedToken = reloadToken
        webView.loadFileURL(
            url,
            allowingReadAccessTo: url.deletingLastPathComponent())
    }

    static func dismantleUIView(_ webView: WKWebView,
                                coordinator: Coordinator) {
        webView.stopLoading()
        let controller = webView.configuration
            .userContentController
        controller.removeScriptMessageHandler(forName: "pbCopy")
        controller.removeAllUserScripts()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    /// Capture-phase interception runs before the page's
    /// own delegated click handler, so the native bridge
    /// is the single copy path inside the app; the page
    /// file itself is shipped byte-for-byte unchanged.
    private static var copyBridgeScript: WKUserScript {
        let source = """
        document.addEventListener('click', function (e) {
          var btn = e.target && e.target.closest
            ? e.target.closest('[data-act="copy"]') : null;
          if (!btn) return;
          var code = btn.getAttribute('data-code') || '';
          if (!code) return;
          e.preventDefault();
          e.stopPropagation();
          try {
            window.webkit.messageHandlers.pbCopy.postMessage(code);
            btn.textContent = '已复制 ✓';
            btn.classList.add('done');
          } catch (err) {
            btn.textContent = '复制失败';
          }
          setTimeout(function () {
            btn.textContent = '复制';
            btn.classList.remove('done');
          }, 1600);
        }, true);
        """
        return WKUserScript(source: source,
                            injectionTime: .atDocumentEnd,
                            forMainFrameOnly: true)
    }

    final class Coordinator: NSObject,
        WKNavigationDelegate, WKUIDelegate,
        WKScriptMessageHandler {
        @Binding var isLoading: Bool
        @Binding var loadFailed: Bool
        var loadedToken = -1

        init(isLoading: Binding<Bool>,
             loadFailed: Binding<Bool>) {
            _isLoading = isLoading
            _loadFailed = loadFailed
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage) {
            guard message.name == "pbCopy",
                  let code = message.body as? String,
                  !code.isEmpty else { return }
            UIPasteboard.general.string = code
            PBHaptics.success()
        }

        func webView(_ webView: WKWebView,
                     didStartProvisionalNavigation
                        navigation: WKNavigation!) {
            isLoading = true
        }

        func webView(_ webView: WKWebView,
                     didFinish navigation: WKNavigation!) {
            isLoading = false
            loadFailed = false
        }

        func webView(_ webView: WKWebView,
                     didFail navigation: WKNavigation!,
                     withError error: Error) {
            isLoading = false
            loadFailed = true
        }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation
                        navigation: WKNavigation!,
                     withError error: Error) {
            isLoading = false
            loadFailed = true
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping
                (WKNavigationActionPolicy) -> Void) {
            guard let target = navigationAction.request.url
            else {
                decisionHandler(.cancel)
                return
            }
            let scheme = target.scheme?.lowercased() ?? ""
            if scheme == "file" || scheme == "about"
                || scheme == "data" {
                decisionHandler(.allow)
                return
            }
            // External link (LTX 详情 / 资源库）: hand it
            // to the system browser, keep the bundled
            // page where it is.
            if scheme == "http" || scheme == "https" {
                UIApplication.shared.open(target)
            }
            decisionHandler(.cancel)
        }

        // target="_blank" links: same external hand-off.
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration:
                WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let target = navigationAction.request.url,
               let scheme = target.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                UIApplication.shared.open(target)
            }
            return nil
        }
    }
}
