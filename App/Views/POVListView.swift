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
    @EnvironmentObject private var taskStore: TaskStore
    @State private var toast: PBToast?
    @State private var isLoading = true
    @State private var loadFailed = false
    @State private var reloadToken = 0
    /// JavDB magnet held back for explicit choice:
    /// never auto-copied in place of LTX ed2k.
    @State private var pendingMagnet: PendingMagnet?
    @State private var manualLTXCode: String?

    struct PendingMagnet: Identifiable {
        let code: String
        let link: String
        var id: String { code + link }
    }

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
                           loadFailed: $loadFailed,
                           onMagnetRequest: { code, done in
                               fetchMagnet(code: code,
                                           done: done)
                           })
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
        .pbToast($toast)
        .alert(item: $pendingMagnet) { pending in
            Alert(
                title: Text("没取到 LTX 的 ed2k"),
                message: Text(
                    "\(pending.code) 在 LTX 页没读到完整 "
                    + "ed2k（可能要重新过验证）。"
                    + "可打开 LTX 详情页手动点它自己的"
                    + "复制按钮，或改复制 JavDB 磁链"
                    + "（不是 ed2k）。"),
                primaryButton: .default(
                    Text("打开LTX详情页")) {
                    manualLTXCode = pending.code
                },
                secondaryButton: .default(
                    Text("复制JavDB磁链")) {
                    UIPasteboard.general.string =
                        pending.link
                    taskStore.pendingParseText =
                        pending.link
                    toast = .warn(
                        "已复制 JavDB 磁链，不是 ed2k")
                })
        }
        .sheet(item: Binding(
            get: { manualLTXCode.map {
                PendingMagnet(code: $0, link: "") } },
            set: { manualLTXCode = $0?.code })) { item in
            LTXManualPageView(code: item.code) { link in
                UIPasteboard.general.string = link
                taskStore.pendingParseText = link
                toast = .ok(
                    "ed2k 链接已复制，已填到首页解析框")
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

    /// 复制ed2k (injected button beside each 番号）:
    /// resolve through the app's LTX detail path —
    /// LTXClient.detail reuses the saved 过验证 cookies
    /// (Keychain, per host) and itself falls back to
    /// the item's JavDB detail page when LTX withholds
    /// the link. Success copies LTX's native ed2k
    /// link (magnet only as fallback) and fills
    /// 首页's parse box (pendingParseText, no tab
    /// switch); failure says plainly to go pass
    /// verification in 源管理. The button state is
    /// flipped back through `done`.
    private func fetchMagnet(
        code: String,
        done: @escaping (String) -> Void) {
        toast = .ok("正在取 \(code) 的 ed2k 链接…")
        Task { @MainActor in
            do {
                let link = try await POVMagnet
                    .fetchLink(code: code)
                if POVMagnet.isEd2kLink(link) {
                    UIPasteboard.general.string = link
                    taskStore.pendingParseText = link
                    PBHaptics.success()
                    toast = .ok(
                        POVMagnet.copiedMessage(for: link))
                    done("ed2k")
                } else {
                    // Never silently hand over a JavDB
                    // magnet for an ed2k button
                    // (v1.8.139/142 device reports):
                    // hold it back and let the user
                    // choose the LTX page or the
                    // labelled magnet.
                    PBHaptics.warning()
                    pendingMagnet = PendingMagnet(
                        code: code, link: link)
                    done("")
                }
            } catch {
                PBHaptics.warning()
                toast = .warn(
                    POVMagnet.failureMessage(for: error))
                done("")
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

/// WKWebView wrapper for the bundled page. Native
/// bridges back the page's 复制番号 buttons and the
/// injected 复制ed2k buttons (see POVMagnet):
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
    /// (code, done) — done flips the injected button
    /// to 已复制ed2k ✓ / 取不到.
    var onMagnetRequest: (String,
                          @escaping (String) -> Void)
        -> Void = { _, done in done("") }

    func makeCoordinator() -> Coordinator {
        Coordinator(isLoading: $isLoading,
                    loadFailed: $loadFailed,
                    onMagnetRequest: onMagnetRequest)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Default (persistent) store: the page's
        // localStorage favorites survive relaunches.
        config.websiteDataStore = .default()
        let controller = config.userContentController
        controller.add(context.coordinator, name: "pbCopy")
        controller.add(context.coordinator,
                       name: "pbMagnet")
        controller.addUserScript(Self.copyBridgeScript)
        controller.addUserScript(
            WKUserScript(
                source: POVMagnet.bridgeScript,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true))
        let webView = WKWebView(frame: .zero,
                                configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.webView = webView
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
        context.coordinator.onMagnetRequest =
            onMagnetRequest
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
        controller.removeScriptMessageHandler(
            forName: "pbMagnet")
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
        var onMagnetRequest: (String,
                              @escaping (String) -> Void)
            -> Void
        weak var webView: WKWebView?
        var loadedToken = -1

        init(isLoading: Binding<Bool>,
             loadFailed: Binding<Bool>,
             onMagnetRequest: @escaping (String,
                 @escaping (String) -> Void) -> Void) {
            _isLoading = isLoading
            _loadFailed = loadFailed
            self.onMagnetRequest = onMagnetRequest
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage) {
            if message.name == "pbCopy" {
                guard let code = message.body as? String,
                      !code.isEmpty else { return }
                UIPasteboard.general.string = code
                PBHaptics.success()
                return
            }
            guard message.name == "pbMagnet",
                  let body = message.body
                      as? [String: Any],
                  let id = (body["id"] as? NSNumber)?
                      .intValue,
                  let code = body["code"] as? String,
                  POVMagnet.isPlausibleCode(code)
            else { return }
            onMagnetRequest(code) { [weak self] kind in
                // id is an Int and kind is one of our
                // own literals; interpolating them
                // cannot inject JS.
                self?.webView?.evaluateJavaScript(
                    "window.__pbMagnetResult && "
                    + "window.__pbMagnetResult("
                    + "\(id), '\(kind)')")
            }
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

/// 复制ed2k for the bundled 片单 (v1.8.110): the page
/// file ships unchanged; a user script injects a
/// 复制ed2k button beside every card's 番号/复制 row
/// (MutationObserver covers tab switches, search,
/// favorites and 加载更多 re-renders), and taps cross
/// the pbMagnet bridge to the app's existing LTX
/// detail path — LTXClient.detail reuses the saved
/// 过验证 cookies and falls back to the item's JavDB
/// detail page, exactly like tapping 取磁链 in the
/// LTX source. No captcha is bypassed: a gated or
/// missing link surfaces as an explicit 过验证 prompt.
enum POVMagnet {

    /// 番号 shape guard for bridge input: short,
    /// alphanumerics plus -/_ only (the code goes into
    /// an LTX /movie/{code} URL).
    static func isPlausibleCode(_ code: String) -> Bool {
        !code.isEmpty && code.count <= 64
            && code.allSatisfy {
                $0.isLetter || $0.isNumber
                    || $0 == "-" || $0 == "_"
            }
    }

    /// Alphanumeric-only uppercase form, so
    /// "WAAA-697" / "waaa697" / "WAAA697" compare
    /// equal when verifying the LTX detail really is
    /// the requested work (LTXClient.findItem falls
    /// back to the first SSR item — copying that
    /// work's magnet for a code LTX does not carry
    /// would be silently wrong).
    static func normalized(_ code: String) -> String {
        code.uppercased().filter {
            $0.isLetter || $0.isNumber
        }
    }

    static func codesMatch(_ lhs: String,
                           _ rhs: String) -> Bool {
        let a = normalized(lhs)
        return !a.isEmpty && a == normalized(rhs)
    }

    static func isMagnetLink(_ link: String) -> Bool {
        link.lowercased().hasPrefix("magnet:")
    }

    static func isEd2kLink(_ link: String) -> Bool {
        link.lowercased().hasPrefix("ed2k://")
    }

    /// Toast wording must name what was actually
    /// copied: the button copies LTX's native ed2k
    /// link (like LTX's own 复制 ed2k), so the toast
    /// says ed2k — 磁链 only when the magnet fallback
    /// is what landed on the clipboard.
    static func copiedMessage(for link: String)
        -> String {
        if isEd2kLink(link) {
            return "ed2k 链接已复制，已填到首页解析框"
        }
        if isMagnetLink(link) {
            return "磁链已复制，已填到首页解析框"
        }
        return "链接已复制，已填到首页解析框"
    }

    /// Download link of a detail result, only when
    /// the result is the requested code. LTX's
    /// native ed2k wins over magnet/cloudlink
    /// regardless of episode order — the button
    /// mirrors LTX's own 复制 ed2k; a magnet is
    /// only the fallback when LTX carries no ed2k
    /// (e.g. LTXClient.detail's JavDB fallback).
    static func magnetLink(from video: SourceVideo,
                           requestedCode: String)
        -> String? {
        guard codesMatch(video.vodID, requestedCode)
        else { return nil }
        let episodes = video.lines
            .flatMap({ $0.episodes })
            .filter {
                // Complete only: never copy a masked
                // placeholder (ed2k://|file|...).
                MagnetLinkEpisodes
                    .isCompleteDownloadLink($0.url)
            }
        guard let episode = episodes.first(where: {
            isEd2kLink(
                MagnetLinkEpisodes.rawLink($0.url))
        }) ?? episodes.first else { return nil }
        return MagnetLinkEpisodes.rawLink(episode.url)
    }

    /// Failure copy always names the fix: pass
    /// verification in 源管理. Existing LTX/JavDB
    /// errors already say so; anything else (network,
    /// not carried, gated with no JavDB page) gets
    /// the guidance appended instead of a bare error.
    static func failureMessage(for error: Error)
        -> String {
        let message = error.localizedDescription
        if message.contains("过验证") {
            return "没取到 ed2k 链接：" + message
        }
        return "没取到 ed2k 链接：" + message
            + "。请到源管理对 LTX/JavDB 点「过验证」"
            + "后重试"
    }

    static func notFoundError(code: String) -> NSError {
        NSError(
            domain: "POVMagnet", code: -1,
            userInfo: [NSLocalizedDescriptionKey:
                "没取到 \(code) 的 ed2k 链接"
                + "（LTX/JavDB 可能未收录，"
                + "或需到源管理点「过验证」后重试）"])
    }

    /// LTX source as configured in 源管理 (custom
    /// address honored); if the user deleted it, the
    /// preset address still works — saved cookies are
    /// keyed by host, not by source row.
    @MainActor
    static func ltxSource() -> VideoSource {
        VideoSourceStore.shared.sources.first {
            $0.kind == "ltx"
        } ?? VideoSource(
            name: "LTX",
            apiBase: "https://ltxlib.dpdns.org",
            enabled: true, preset: true, kind: "ltx")
    }

    @MainActor
    static func fetchLink(code: String) async throws
        -> String {
        let source = ltxSource()
        let stub = SourceVideo(
            sourceID: source.id, sourceName: source.name,
            vodID: code, title: code, poster: "",
            remarks: "", year: "", area: "",
            typeName: "LTX", intro: "", lines: [],
            sourceKind: "ltx")
        // User-verified session first: LTX's gated
        // session does not replay outside the web
        // view (saved-cookie requests still read
        // gated=true), so a user who already passed
        // verification in-app still got the JavDB
        // magnet fallback (v1.8.139 device report).
        // Load the detail page in a hidden web view
        // sharing the verification view's data store
        // and read the complete ed2k the page itself
        // displays. No verification is bypassed and
        // no cookie is harvested: the page runs in
        // the user's own verified session.
        if let ed2k = await LTXVerifiedPage
            .fetchEd2k(base: source.apiBase, code: code) {
            return ed2k
        }
        let detail = try await LTXClient.detail(
            source: source, video: stub)
        guard let link = magnetLink(
            from: detail, requestedCode: code)
        else { throw notFoundError(code: code) }
        // LTX's native ed2k is what the button
        // copies — never swap it for a JavDB magnet.
        // (LTXClient.detail itself only falls back
        // to JavDB magnets when LTX withholds the
        // native link entirely.)
        return link
    }

    /// Injected at document end. Buttons reuse the
    /// page's .copy pill style; state flips
    /// 复制ed2k → 取链中… → 已复制ed2k ✓ /
    /// 取不到， driven by the native result
    /// callback (120s safety timeout: LTX fetch plus
    /// JavDB mirror rotation can take that long).
    static let bridgeScript = """
    (function () {
      if (window.__pbMagnetInstalled) return;
      window.__pbMagnetInstalled = true;
      var seq = 0;
      var pending = {};
      window.__pbMagnetResult = function (id, ok) {
        var btn = pending[id];
        delete pending[id];
        if (!btn) return;
        btn.disabled = false;
        btn.textContent = ok ? '已复制ed2k \\u2713'
                             : '取不到';
        btn.classList.toggle('done', !!ok);
        setTimeout(function () {
          btn.textContent = '复制ed2k';
          btn.classList.remove('done');
        }, 2400);
      };
      function decorate() {
        var rows = document.querySelectorAll(
          '.code-row:not([data-pb-magnet])');
        for (var i = 0; i < rows.length; i++) {
          var row = rows[i];
          var copyBtn = row.querySelector(
            '[data-act="copy"][data-code]');
          if (!copyBtn) continue;
          var code = copyBtn.getAttribute('data-code');
          if (!code) continue;
          row.setAttribute('data-pb-magnet', '1');
          var btn = document.createElement('button');
          btn.type = 'button';
          btn.className = 'copy pb-magnet';
          btn.textContent = '复制ed2k';
          btn.setAttribute('data-pb-magnet-code', code);
          btn.setAttribute('aria-label',
                           '复制ed2k ' + code);
          row.appendChild(btn);
        }
      }
      decorate();
      var scheduled = false;
      new MutationObserver(function () {
        if (scheduled) return;
        scheduled = true;
        requestAnimationFrame(function () {
          scheduled = false;
          decorate();
        });
      }).observe(document.documentElement,
                 { childList: true, subtree: true });
      document.addEventListener('click', function (e) {
        var btn = e.target && e.target.closest
          ? e.target.closest('.pb-magnet') : null;
        if (!btn || btn.disabled) return;
        e.preventDefault();
        e.stopPropagation();
        var code = btn.getAttribute(
          'data-pb-magnet-code') || '';
        if (!code) return;
        var id = ++seq;
        pending[id] = btn;
        btn.disabled = true;
        btn.textContent = '取链中…';
        try {
          window.webkit.messageHandlers.pbMagnet
            .postMessage({ id: id, code: code });
        } catch (err) {
          window.__pbMagnetResult(id, '');
          return;
        }
        setTimeout(function () {
          if (pending[id]) {
            window.__pbMagnetResult(id, '');
          }
        }, 120000);
      }, true);
    })();
    """
}


/// Reads the complete ed2k link from an LTX detail
/// page loaded in the user's own verified web
/// session (same default WKWebsiteDataStore as the
/// 源管理 过验证 view). Returns nil when the page
/// is still gated or shows no complete ed2k; the
/// caller then offers the in-app LTX page for
/// manual copy instead of silently giving JavDB.
///
/// v1.8.143 root cause of "已验证还是 JavDB": the
/// scan regex was /ed2k:\/\/|file\|.../ — an
/// alternation matching the fragments "ed2k://" or
/// "|file|..." separately, never a whole link, so
/// the completeness check rejected every candidate
/// on every verified page (device log 13:36:19).
/// The scan now matches whole links, polls while
/// JS renders, and logs masked diagnostics.
@MainActor
final class LTXVerifiedPage: NSObject,
    WKNavigationDelegate {
    private var webView: WKWebView?
    private var continuation:
        CheckedContinuation<String?, Never>?
    private var timeout: Task<Void, Never>?
    private var attempts = 0
    private var startedAt = Date()

    /// Whole-link scan: innerHTML (SSR blob),
    /// visible text, and every attribute value
    /// (href / data-* / value / onclick), entity-
    /// and percent-decoded natively afterwards.
    /// Diagnostics are counts and lengths only —
    /// never link contents.
    nonisolated static let scanScript = #"""
    (function () {
      var parts = [];
      if (document.documentElement) {
        parts.push(document.documentElement.innerHTML || '');
      }
      if (document.body) {
        parts.push(document.body.innerText || '');
      }
      var els = document.querySelectorAll('*');
      for (var i = 0; i < els.length && i < 4000; i++) {
        var attrs = els[i].attributes;
        if (!attrs) continue;
        for (var j = 0; j < attrs.length; j++) {
          var v = attrs[j].value || '';
          if (v.indexOf('ed2k') >= 0) parts.push(v);
        }
      }
      var text = parts.join('\n');
      var found = text.match(
        /ed2k:\/\/\|file\|[^"'<>\s\\]+/gi) || [];
      var lower = text.toLowerCase();
      return {
        links: found.slice(0, 20),
        ed2kCount: (lower.match(/ed2k/g) || []).length,
        gated: lower.indexOf('turnstile') >= 0
          || lower.indexOf('cloudflare') >= 0
          || text.indexOf('验证') >= 0,
        title: document.title || '',
        href: location.href || ''
      };
    })()
    """#

    /// First complete ed2k among raw candidates,
    /// after HTML-entity and percent decoding.
    /// Masked placeholders never pass.
    nonisolated static func completeEd2k(
        from candidates: [String]) -> String? {
        for raw in candidates {
            var link = raw
                .replacingOccurrences(of: "&amp;",
                                      with: "&")
                .replacingOccurrences(of: "&#124;",
                                      with: "|")
                .replacingOccurrences(of: "&quot;",
                                      with: "\"")
            if let decoded = link.removingPercentEncoding,
               decoded.contains("|file|") {
                link = decoded
            }
            link = link.trimmingCharacters(
                in: CharacterSet(charactersIn: "\"'<>"))
            if MagnetLinkEpisodes
                .isCompleteDownloadLink(link) {
                return MagnetLinkEpisodes.rawLink(link)
            }
        }
        return nil
    }

    static func fetchEd2k(base: String, code: String)
        async -> String? {
        let trimmed = base.hasSuffix("/")
            ? String(base.dropLast()) : base
        guard let url = URL(
            string: trimmed + "/movie/" + code)
        else { return nil }
        let page = LTXVerifiedPage()
        return await page.load(url: url)
    }

    private func load(url: URL) async -> String? {
        await withCheckedContinuation { cont in
            continuation = cont
            startedAt = Date()
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .default()
            let view = WKWebView(
                frame: CGRect(x: 0, y: 0,
                              width: 390, height: 844),
                configuration: config)
            view.customUserAgent =
                SiteCookieStore.browserUA
            view.navigationDelegate = self
            webView = view
            timeout = Task { [weak self] in
                try? await Task.sleep(
                    nanoseconds: 25_000_000_000)
                self?.finish(nil, reason: "timeout")
            }
            AppLog.log(
                "LTX verified page loading "
                + "\(url.host ?? "?")\(url.path)",
                category: "sources")
            view.load(URLRequest(url: url))
        }
    }

    private func finish(_ value: String?,
                        reason: String) {
        guard continuation != nil else { return }
        timeout?.cancel()
        timeout = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
        let cont = continuation
        continuation = nil
        let waited = Int(Date()
            .timeIntervalSince(startedAt))
        AppLog.log(
            "LTX verified page done: \(reason) "
            + "attempts=\(attempts) waited=\(waited)s",
            category: "sources")
        cont?.resume(returning: value)
    }

    func webView(_ webView: WKWebView,
                 didFinish navigation: WKNavigation!) {
        scan(webView)
    }

    /// Poll the rendered page: LTX may inject the
    /// link via JS after didFinish, or redirect
    /// through a verification interstitial first.
    private func scan(_ webView: WKWebView) {
        attempts += 1
        webView.evaluateJavaScript(Self.scanScript) {
            [weak self] result, _ in
            guard let self,
                  self.continuation != nil else { return }
            let dict = result as? [String: Any] ?? [:]
            let links = dict["links"] as? [String] ?? []
            if let complete = Self.completeEd2k(
                from: links) {
                AppLog.log(
                    "LTX verified page ed2k ok "
                    + "candidates=\(links.count)",
                    category: "sources")
                self.finish(complete, reason: "ok")
                return
            }
            let href = dict["href"] as? String ?? ""
            let hostPath = URL(string: href).map {
                "\($0.host ?? "?")\($0.path)"
            } ?? "?"
            AppLog.log(
                "LTX verified page scan "
                + "#\(self.attempts) at \(hostPath) "
                + "titleLen=\((dict["title"] as? String ?? "").count) "
                + "ed2kCount=\(dict["ed2kCount"] as? Int ?? -1) "
                + "candidates=\(links.count) "
                + "lengths=\(links.map(\.count)) "
                + "gated=\(dict["gated"] as? Bool ?? false)",
                category: "sources")
            if self.attempts >= 8 {
                self.finish(nil, reason: "no-complete-ed2k")
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(
                    nanoseconds: 1_500_000_000)
                guard let self,
                      let view = self.webView,
                      self.continuation != nil
                else { return }
                self.scan(view)
            }
        }
    }

    func webView(_ webView: WKWebView,
                 didFail navigation: WKNavigation!,
                 withError error: Error) {
        finish(nil, reason: "nav-fail")
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation
                    navigation: WKNavigation!,
                 withError error: Error) {
        finish(nil, reason: "nav-fail-provisional")
    }
}

/// LTX detail page inside the app, in the user's
/// own verified session, for manual copy when the
/// automatic scan cannot read the ed2k. The page's
/// own 复制 button writes via navigator.clipboard,
/// which WKWebView may deny on this origin; the
/// injected hook forwards that exact user-tapped
/// copy to the native pasteboard. Nothing is read
/// without the user's tap.
struct LTXManualPageView: View {
    let code: String
    var onCopied: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var toast: PBToast?

    var body: some View {
        NavigationStack {
            LTXManualWebView(code: code,
                             base: POVMagnet.ltxSource().apiBase) { link in
                onCopied(link)
                toast = .ok("已复制页面上的链接")
            }
            .navigationTitle("LTX 详情 · \(code)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .safeAreaInset(edge: .top) {
                Text("在下方页面里点 LTX 自己的「复制 ed2k」按钮，链接会复制到剪贴板。若页面要求验证，先在这里过验证再点复制。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity,
                           alignment: .leading)
                    .padding(12)
                    .background(.ultraThinMaterial)
            }
            .pbToast($toast)
        }
    }
}

private struct LTXManualWebView: UIViewRepresentable {
    let code: String
    let base: String
    var onCopied: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCopied: onCopied)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.userContentController.add(
            context.coordinator, name: "pbLTXCopy")
        config.userContentController.addUserScript(
            WKUserScript(
                source: Self.clipboardHook,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false))
        let webView = WKWebView(frame: .zero,
                                configuration: config)
        webView.customUserAgent =
            SiteCookieStore.browserUA
        let trimmed = base.hasSuffix("/")
            ? String(base.dropLast()) : base
        if let url = URL(
            string: trimmed + "/movie/" + code) {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView,
                      context: Context) {
        context.coordinator.onCopied = onCopied
    }

    static func dismantleUIView(
        _ webView: WKWebView,
        coordinator: Coordinator) {
        webView.stopLoading()
        webView.configuration.userContentController
            .removeScriptMessageHandler(
                forName: "pbLTXCopy")
    }

    private static let clipboardHook = """
    (function () {
      if (window.__pbLTXCopyHook) return;
      window.__pbLTXCopyHook = true;
      function forward(text) {
        try {
          window.webkit.messageHandlers.pbLTXCopy
            .postMessage(String(text || ''));
        } catch (e) {}
      }
      if (navigator.clipboard
          && navigator.clipboard.writeText) {
        var orig = navigator.clipboard.writeText
          .bind(navigator.clipboard);
        navigator.clipboard.writeText = function (t) {
          forward(t);
          return orig(t).catch(function () {});
        };
      }
      document.addEventListener('copy', function () {
        var sel = String(window.getSelection() || '');
        if (sel.indexOf('ed2k://') >= 0) forward(sel);
      }, true);
    })();
    """

    final class Coordinator: NSObject,
        WKScriptMessageHandler {
        var onCopied: (String) -> Void
        init(onCopied: @escaping (String) -> Void) {
            self.onCopied = onCopied
        }
        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage) {
            guard let text = message.body as? String,
                  !text.isEmpty else { return }
            AppLog.log(
                "LTX manual page copy tapped, "
                + "len=\(text.count) "
                + "ed2k=\(text.hasPrefix("ed2k://"))",
                category: "sources")
            onCopied(text)
        }
    }
}
