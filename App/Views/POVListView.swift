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
    /// Remote-updated cache wins over the bundled page;
    /// offline keeps cache, no cache keeps bundled.
    @State private var pageURL: URL? =
        POVRemoteUpdate.cachedURL ?? POVListView.bundledURL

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
            if let url = pageURL {
                POVWebView(url: url,
                           reloadToken: reloadToken,
                           isLoading: $isLoading,
                           loadFailed: $loadFailed,
                           onMagnetRequest: { code, done in
                               fetchMagnet(code: code,
                                           done: done)
                           },
                           onLTXDetailRequest: { code in
                               // Same sheet as the
                               // 没取到 ed2k alert:
                               // LTXManualPageView's
                               // clipboard hook fills
                               // 首页解析框 on copy.
                               manualLTXCode = code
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
                    + "ed2k（这部可能只有磁链，或 LTX "
                    + "还没收录 ed2k）。"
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
                POVMagnet.remember(code: item.code,
                                   link: link)
                UIPasteboard.general.string = link
                taskStore.pendingParseText = link
                toast = .ok(
                    "ed2k 链接已复制，已填到首页解析框")
            }
        }
        .navigationTitle("主观视角片单")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // 预热 LTX 会话：片单打开时先在后台把
            // 安全会话/连接建好，用户点复制ed2k 时
            // 不用再从冷启动等页面握手（21s 日志）。
            LTXVerifiedPage.prewarm(
                base: POVMagnet.ltxSource().apiBase)
            // 打开片单时检查远程更新；有新版下载缓存
            // 后重载，没网/失败保持缓存或内置兜底。
            if await POVRemoteUpdate.checkAndUpdate(),
               let cached = POVRemoteUpdate.cachedURL {
                pageURL = cached
                loadFailed = false
                isLoading = true
                reloadToken += 1
                toast = .ok("片单已更新到最新版")
            }
        }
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
            } catch is CancellationError {
                // Superseded by a newer 取链 tap
                // (latest-wins): the newer request
                // owns the toast/clipboard now.
                done("")
            } catch {
                PBHaptics.warning()
                if POVMagnet.isGatedError(error) {
                    // Verified in 源管理 yet LTX
                    // still withholds the link until
                    // its in-page check runs: open
                    // the detail page so the user
                    // taps copy there, instead of
                    // sending them back to re-verify
                    // (2026-12-28 device report).
                    toast = .warn(
                        "LTX 这页还要在页面里确认一次，"
                        + "已打开详情页，点复制即可")
                    manualLTXCode = code
                } else {
                    toast = .warn(
                        POVMagnet.failureMessage(
                            for: error))
                }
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
/// does. The detail sheet's 去 LTX 取链接 crosses the
/// pbLTXDetail bridge into the in-app LTX page
/// (verified session, copy auto-fills 首页解析框）;
/// remaining external http(s) links (JavDB etc.) open
/// in the system browser instead of trapping the user
/// in the bundled page with no address bar.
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
    /// 番号 from the detail sheet's 去 LTX 取链接：
    /// opens LTXManualPageView in-app.
    var onLTXDetailRequest: (String) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(isLoading: $isLoading,
                    loadFailed: $loadFailed,
                    onMagnetRequest: onMagnetRequest,
                    onLTXDetailRequest:
                        onLTXDetailRequest)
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
        controller.add(context.coordinator,
                       name: POVDetail.ltxBridgeName)
        controller.addUserScript(Self.copyBridgeScript)
        controller.addUserScript(
            WKUserScript(
                source: POVMagnet.bridgeScript,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true))
        controller.addUserScript(
            WKUserScript(
                source: POVDetail.bridgeScript,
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
        context.coordinator.onLTXDetailRequest =
            onLTXDetailRequest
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
        controller.removeScriptMessageHandler(
            forName: POVDetail.ltxBridgeName)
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
        var onLTXDetailRequest: (String) -> Void
        weak var webView: WKWebView?
        var loadedToken = -1

        init(isLoading: Binding<Bool>,
             loadFailed: Binding<Bool>,
             onMagnetRequest: @escaping (String,
                 @escaping (String) -> Void) -> Void,
             onLTXDetailRequest: @escaping (String)
                 -> Void) {
            _isLoading = isLoading
            _loadFailed = loadFailed
            self.onMagnetRequest = onMagnetRequest
            self.onLTXDetailRequest =
                onLTXDetailRequest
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
            if message.name == POVDetail.ltxBridgeName {
                guard let code = message.body as? String,
                      POVMagnet.isPlausibleCode(code)
                else { return }
                onLTXDetailRequest(code)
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
            // External link (JavDB / 资源库）: hand it
            // to the system browser, keep the bundled
            // page where it is. (The detail sheet's
            // LTX action is a bridge button, not a
            // link, so it never reaches here.)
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

    /// LTX withholds the link until its in-page
    /// check runs in a visible page. Distinct from
    /// "never verified": the UI opens the in-app
    /// LTX page instead of telling the user to
    /// re-verify in 源管理.
    static func gatedError(code: String) -> NSError {
        NSError(
            domain: "POVMagnet", code: -2,
            userInfo: [NSLocalizedDescriptionKey:
                "LTX 详情页还没放行 \(code) 的链接，"
                + "需要在页面里确认一次"])
    }

    static func isGatedError(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == "POVMagnet" && ns.code == -2
    }

    /// Failure copy names the real cause. Only a
    /// genuine verification wall mentions 过验证；
    /// network / not-carried / rate-limit failures
    /// used to get the same "去过验证" guidance,
    /// which sent an already-verified user in
    /// circles (2026-12-28 device report).
    static func failureMessage(for error: Error)
        -> String {
        let ns = error as NSError
        let message = error.localizedDescription
        if ns.domain == NSURLErrorDomain {
            return "没取到 ed2k 链接：网络失败"
                + "（\(message)），检查节点后重试，"
                + "不用重新过验证"
        }
        if isGatedError(error) {
            return "没取到 ed2k 链接：" + message
        }
        return "没取到 ed2k 链接：" + message
    }

    static func notFoundError(code: String) -> NSError {
        NSError(
            domain: "POVMagnet", code: -1,
            userInfo: [NSLocalizedDescriptionKey:
                "LTX/JavDB 都没取到 \(code) 的链接"
                + "（可能未收录这部，或这部只有磁链"
                + "没有 ed2k）"])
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

    /// Grace window for LTX priority: magnets run
    /// in parallel from the start, but a magnet
    /// that arrives inside this window is held
    /// until it expires so a slightly slower LTX
    /// ed2k still wins. After the window a ready
    /// magnet is delivered immediately and the
    /// LTX page is cancelled instead of making
    /// the user wait out its deadline.
    static let magnetGraceSeconds: TimeInterval = 10

    /// Same-code merge + success cache +
    /// latest-wins, keyed by normalized 番号.
    /// Repeated taps / 播放 + 复制磁链 for one
    /// title share one fetch and reuse its link;
    /// a tap for a different title cancels the
    /// previous fetch outright (it used to queue
    /// behind a 50s LTX secure-session wait and
    /// then run its own, so the second tap took
    /// ~100s). Superseded callers get
    /// CancellationError and stay silent.
    @MainActor private static var linkCache:
        [String: String] = [:]
    @MainActor private static var linkInFlight:
        [String: (UUID, Task<String, Error>)] = [:]

    @MainActor
    static func fetchLink(code: String) async throws
        -> String {
        let key = normalized(code)
        let cacheKey = key.isEmpty
            ? code.uppercased() : key
        if let cached = linkCache[cacheKey] {
            return cached
        }
        if let existing = linkInFlight[cacheKey] {
            return try await existing.1.value
        }
        for otherKey in Array(linkInFlight.keys)
        where otherKey != cacheKey {
            linkInFlight[otherKey]?.1.cancel()
            linkInFlight[otherKey] = nil
        }
        let token = UUID()
        let task = Task { @MainActor in
            try await performFetchLink(code: code)
        }
        linkInFlight[cacheKey] = (token, task)
        do {
            let link = try await task.value
            linkCache[cacheKey] = link
            if linkInFlight[cacheKey]?.0 == token {
                linkInFlight[cacheKey] = nil
            }
            return link
        } catch {
            if linkInFlight[cacheKey]?.0 == token {
                linkInFlight[cacheKey] = nil
            }
            throw error
        }
    }

    /// Record a link fetched outside fetchLink
    /// (manual LTX page copy) so the success
    /// cache upgrades a held magnet to the ed2k
    /// the user just copied.
    @MainActor
    static func remember(code: String, link: String) {
        let key = normalized(code)
        linkCache[key.isEmpty
            ? code.uppercased() : key] = link
    }

    /// Best complete link from a magnetsByCode
    /// result: ed2k before magnet, placeholders
    /// never pass.
    static func bestMagnetLink(
        in episodes: [Episode]) -> String? {
        let complete = episodes
            .map { MagnetLinkEpisodes.rawLink($0.url) }
            .filter {
                MagnetLinkEpisodes
                    .isCompleteDownloadLink($0)
            }
        return complete.first(where: isEd2kLink)
            ?? complete.first
    }

    /// Parallel LTX ed2k vs magnetsByCode.
    /// Previously LTX ran alone first (secure
    /// session could burn the full 50s) and only
    /// then did the magnet routes start, so a
    /// gated LTX title took 50s + magnet time
    /// even when a magnet was ready in seconds.
    /// Now both start together: LTX ed2k wins
    /// whenever it lands before delivery; a
    /// magnet ready inside the grace window waits
    /// for LTX until the window ends, then is
    /// delivered and LTX is cancelled; LTX
    /// gated/no-link/network with a magnet ready
    /// delivers the magnet at once. Only when
    /// both sides fail does the caller see an
    /// error (gated keeps its manual-page route).
    /// No verification is bypassed: LTX runs in
    /// the user's own verified session and a
    /// gated page still withholds its link.
    @MainActor
    private static func performFetchLink(
        code: String) async throws -> String {
        let source = ltxSource()
        let race = FetchLinkRace(code: code)
        return try await race.run(base: source.apiBase)
    }

    @MainActor
    private final class FetchLinkRace {
        private let code: String
        private let startedAt = Date()
        private var continuation:
            CheckedContinuation<String, Error>?
        private var finished = false
        private var ltxOutcome:
            LTXVerifiedPage.Outcome?
        private var magnetLink: String?
        private var magnetError: Error?
        private var graceExpired = false
        private var ltxTask: Task<Void, Never>?
        private var magnetTask: Task<Void, Never>?
        private var graceTask: Task<Void, Never>?

        init(code: String) { self.code = code }

        func run(base: String) async throws -> String {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    (cont: CheckedContinuation<
                        String, Error>) in
                    continuation = cont
                    if finished {
                        cont.resume(throwing:
                            CancellationError())
                        return
                    }
                    ltxTask = Task { @MainActor in
                        let outcome = await LTXVerifiedPage
                            .fetchEd2k(base: base,
                                       code: code)
                        ltxDone(outcome)
                    }
                    magnetTask = Task { @MainActor in
                        do {
                            let episodes = try await
                                JavDBClient
                                    .magnetsByCode(code)
                            magnetDone(
                                POVMagnet.bestMagnetLink(
                                    in: episodes))
                        } catch {
                            magnetFailed(error)
                        }
                    }
                    graceTask = Task { @MainActor in
                        try? await Task.sleep(
                            nanoseconds: UInt64(
                                POVMagnet
                                    .magnetGraceSeconds
                                    * 1_000_000_000))
                        if !Task.isCancelled {
                            graceFired()
                        }
                    }
                }
            } onCancel: {
                Task { @MainActor in self.cancel() }
            }
        }

        private func ltxDone(
            _ outcome: LTXVerifiedPage.Outcome) {
            guard !finished else { return }
            switch outcome {
            case .found(let ed2k):
                finish(.success(ed2k),
                       winner: "ltx-ed2k",
                       cancelMagnet: false)
            case .cancelled:
                finish(.failure(CancellationError()),
                       winner: "cancelled")
            case .gated, .noLink, .network:
                ltxOutcome = outcome
                if let magnetLink {
                    finish(.success(magnetLink),
                           winner: "magnet-after-ltx")
                } else if magnetError != nil {
                    finishFailure()
                }
            }
        }

        private func magnetDone(_ link: String?) {
            guard !finished else { return }
            guard let link else {
                magnetFailed(POVMagnet
                    .notFoundError(code: code))
                return
            }
            magnetLink = link
            if ltxOutcome != nil {
                finish(.success(link),
                       winner: "magnet-after-ltx")
            } else if graceExpired {
                finish(.success(link),
                       winner: "magnet-grace")
            }
            // Inside the grace window: hold the
            // magnet so a late LTX ed2k still wins.
        }

        private func magnetFailed(_ error: Error) {
            guard !finished else { return }
            if error is CancellationError {
                finish(.failure(error),
                       winner: "cancelled")
                return
            }
            magnetError = error
            if ltxOutcome != nil {
                finishFailure()
            }
            // LTX still running: it may yet deliver
            // the ed2k before its 15s deadline.
        }

        private func graceFired() {
            guard !finished else { return }
            graceExpired = true
            if let magnetLink {
                finish(.success(magnetLink),
                       winner: "magnet-grace")
            }
        }

        private func cancel() {
            finish(.failure(CancellationError()),
                   winner: "cancelled")
        }

        private func finishFailure() {
            if case .gated? = ltxOutcome {
                finish(.failure(POVMagnet
                        .gatedError(code: code)),
                       winner: "gated")
            } else if let magnetError {
                finish(.failure(magnetError),
                       winner: "failed")
            } else {
                finish(.failure(POVMagnet
                        .notFoundError(code: code)),
                       winner: "failed")
            }
        }

        private func finish(
            _ result: Result<String, Error>,
            winner: String,
            cancelMagnet: Bool = true) {
            guard !finished else { return }
            finished = true
            ltxTask?.cancel()
            graceTask?.cancel()
            if cancelMagnet {
                magnetTask?.cancel()
            }
            // LTX won: the magnet branch is left to
            // finish in the background and populate
            // the magnetsByCode cache instead of
            // cancelling a race another same-code
            // caller may have merged into.
            let waited = Int(Date()
                .timeIntervalSince(startedAt) * 1000)
            AppLog.log(
                "pov fetch code=\(code) "
                + "winner=\(winner) waited=\(waited)ms",
                category: "sources")
            let cont = continuation
            continuation = nil
            cont?.resume(with: result)
        }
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


/// 片单详情层 (user request 2026-12-28): tapping a
/// card's cover (or title) opens an in-page detail
/// sheet instead of jumping straight to 预览图 —
/// big cover, 番号 (tap to copy, native pbCopy
/// bridge), title, actors, year, category, and the
/// actions the user asked for: 去 LTX 取链接 crosses
/// the pbLTXDetail bridge and opens the work's LTX
/// detail page in-app (LTXManualPageView, verified
/// session) so the user fetches the link themself
/// and the copy auto-fills 首页解析框； 复制ed2k
/// reuses the pbMagnet
/// bridge; non-LTX works get a JavDB search jump
/// (same /search?q=&f=all rule JavDBClient uses).
/// 预览图 stays one tap away inside the sheet.
/// The bundled page file ships unchanged: this is
/// an injected overlay, so list scroll position,
/// search, filters and favorites are untouched
/// when it closes. Work data comes from the page's
/// own globals (workByKey / actresses / ltxSet /
/// CATEGORIES) with DOM fields as fallback.
enum POVDetail {

    /// JS→native bridge for 去 LTX 取链接： the page
    /// posts the 番号， native validates it
    /// (POVMagnet.isPlausibleCode) and presents
    /// LTXManualPageView. No LTX URL is built in
    /// the page — the in-app view owns the address
    /// (configured source base honored).
    static let ltxBridgeName = "pbLTXDetail"
    static let javdbBase = "https://javdb.com"

    /// JavDB search jump for works LTX does not
    /// carry; same query shape as JavDBClient.
    static func javdbSearchURL(code: String)
        -> String? {
        guard POVMagnet.isPlausibleCode(code)
        else { return nil }
        return javdbBase + "/search?q=" + code
            + "&f=all"
    }

    static let bridgeScript = """
    (function () {
      if (window.__pbDetailInstalled) return;
      window.__pbDetailInstalled = true;
      var JAVDB_BASE = 'https://javdb.com';
      var root = null;
      var prevOverflow = '';

      function el(tag, cls, text) {
        var n = document.createElement(tag);
        if (cls) n.className = cls;
        if (text != null) n.textContent = text;
        return n;
      }
      function ensureStyle() {
        if (document.getElementById('pb-detail-style'))
          return;
        var st = el('style');
        st.id = 'pb-detail-style';
        st.textContent =
          '#pb-detail{position:fixed;inset:0;z-index:60;'
          + 'background:rgba(0,0,0,.55);display:flex;'
          + 'align-items:flex-end;justify-content:center}'
          + '#pb-detail .pb-panel{background:var(--surface);'
          + 'color:var(--text);width:100%;max-width:40rem;'
          + 'max-height:92dvh;overflow-y:auto;'
          + '-webkit-overflow-scrolling:touch;'
          + 'border-radius:1.25rem 1.25rem 0 0;'
          + 'padding:1rem 1rem calc(1.25rem + '
          + 'max(env(safe-area-inset-bottom,0px),'
          + 'var(--bottom-padding,0px)))}'
          + '@media (min-width:640px){#pb-detail{'
          + 'align-items:center;padding:1rem}'
          + '#pb-detail .pb-panel{border-radius:1.25rem;'
          + 'max-height:90dvh}}'
          + '#pb-detail .pb-head{display:flex;'
          + 'align-items:flex-start;gap:.75rem}'
          + '#pb-detail .pb-head .grow{flex:1;min-width:0}'
          + '#pb-detail .pb-code{font-family:ui-monospace,'
          + 'Menlo,monospace;font-size:1.25rem;'
          + 'font-weight:700;word-break:break-all;'
          + 'cursor:pointer}'
          + '#pb-detail .pb-sub{margin:.25rem 0 0;'
          + 'font-size:.9rem;color:var(--dim);'
          + 'line-height:1.5}'
          + '#pb-detail .pb-close{flex:none;width:2.5rem;'
          + 'height:2.5rem;min-height:2.5rem;'
          + 'border-radius:999px;background:var(--bg);'
          + 'color:var(--dim);font-size:1rem;'
          + 'box-shadow:inset 0 0 0 1px var(--border)}'
          + '#pb-detail .pb-cover{margin-top:1rem;'
          + 'border-radius:var(--radius);overflow:hidden;'
          + 'background:var(--bg);'
          + 'box-shadow:inset 0 0 0 1px var(--border);'
          + 'display:flex;justify-content:center}'
          + '#pb-detail .pb-cover img{max-width:100%;'
          + 'max-height:55dvh;object-fit:contain;'
          + 'display:block}'
          + '#pb-detail .pb-title{margin:.9rem 0 0;'
          + 'font-size:.95rem;line-height:1.6;'
          + 'color:var(--dim)}'
          + '#pb-detail .pb-actions{display:flex;'
          + 'flex-wrap:wrap;gap:.5rem;margin-top:1rem}'
          + '#pb-detail .pb-act{border-radius:999px;'
          + 'padding:.65rem 1.1rem;min-height:2.5rem;'
          + 'font-size:.92rem;font-weight:600;'
          + 'text-decoration:none;display:inline-flex;'
          + 'align-items:center;justify-content:center}'
          + '#pb-detail .pb-primary{background:var(--accent);'
          + 'color:var(--on-accent)}'
          + '#pb-detail .pb-ghost{background:var(--bg);'
          + 'color:var(--accent);'
          + 'box-shadow:inset 0 0 0 1px var(--border)}'
          + '#pb-detail .pb-note{margin:.8rem 0 0;'
          + 'font-size:.82rem;line-height:1.6;'
          + 'color:var(--dim)}'
          + '.card .cover,.card .title{cursor:pointer}';
        document.head.appendChild(st);
      }

      function closeDetail() {
        if (!root) return;
        root.remove();
        root = null;
        document.body.style.overflow = prevOverflow;
      }

      function workData(card) {
        var copyBtn = card.querySelector(
          '[data-act="copy"][data-code]');
        var favBtn = card.querySelector(
          '[data-act="fav"][data-key]');
        var key = favBtn
          ? favBtn.getAttribute('data-key') : '';
        var w = (window.workByKey && key)
          ? window.workByKey[key] : null;
        var code = w ? w.code
          : (copyBtn
            ? copyBtn.getAttribute('data-code') : '');
        if (!code) return null;
        var actors = [];
        if (w && window.actresses) {
          actors = w.actorIdx.map(function (ai) {
            return window.actresses[ai]
              ? window.actresses[ai].name : '';
          }).filter(Boolean);
        } else {
          card.querySelectorAll('.actor-link')
            .forEach(function (a) {
              actors.push(a.textContent);
            });
        }
        var badge = card.querySelector('.badge');
        var yr = card.querySelector('.yr');
        var titleEl = card.querySelector('.title');
        var img = card.querySelector('.cover img');
        var isLTX = !!(card.querySelector('.ltx-link')
          || (w && window.ltxSet
            && window.ltxSet[w.idx]));
        return {
          key: key, code: code, w: w,
          title: w ? w.title
            : (titleEl ? titleEl.textContent : ''),
          actors: actors,
          cat: (w && window.CATEGORIES)
            ? window.CATEGORIES[w.cat]
            : (badge ? badge.textContent : ''),
          year: w ? w.year
            : (yr ? parseInt(yr.textContent, 10) || 0
                  : 0),
          cover: (w && window.coverOf)
            ? window.coverOf(w.key)
            : (img ? img.getAttribute('src') : ''),
          isLTX: isLTX,
          fav: favBtn
            && favBtn.getAttribute('aria-pressed')
              === 'true'
        };
      }

      function openDetail(card) {
        var d = workData(card);
        if (!d) return;
        ensureStyle();
        closeDetail();
        prevOverflow =
          document.body.style.overflow || '';
        document.body.style.overflow = 'hidden';

        root = el('div');
        root.id = 'pb-detail';
        root.setAttribute('role', 'dialog');
        root.setAttribute('aria-modal', 'true');
        root.setAttribute('aria-label',
                          d.code + ' 详情');
        var panel = el('div', 'pb-panel');

        var head = el('div', 'pb-head');
        var grow = el('div', 'grow');
        var codeRow = el('div', 'code-row');
        codeRow.setAttribute('data-pb-magnet', '1');
        var codeSpan = el('span', 'pb-code', d.code);
        codeSpan.title = '点按复制番号';
        var copyBtn = el('button', 'copy', '复制');
        copyBtn.type = 'button';
        copyBtn.setAttribute('data-act', 'copy');
        copyBtn.setAttribute('data-code', d.code);
        copyBtn.setAttribute('aria-label',
                             '复制番号 ' + d.code);
        codeSpan.addEventListener('click', function () {
          copyBtn.click();
        });
        codeRow.appendChild(codeSpan);
        codeRow.appendChild(copyBtn);
        grow.appendChild(codeRow);
        var subParts = [];
        if (d.cat) subParts.push(d.cat);
        if (d.year > 0) subParts.push(d.year + ' 年');
        if (d.actors.length)
          subParts.push(d.actors.join(' · '));
        if (d.isLTX) subParts.push('LTX 版');
        grow.appendChild(
          el('p', 'pb-sub', subParts.join(' · ')));
        head.appendChild(grow);
        var closeBtn = el('button', 'pb-close', '✕');
        closeBtn.type = 'button';
        closeBtn.setAttribute('aria-label', '关闭详情');
        closeBtn.addEventListener('click', closeDetail);
        head.appendChild(closeBtn);
        panel.appendChild(head);

        if (d.cover) {
          var coverBox = el('div', 'pb-cover');
          var img = el('img');
          img.src = d.cover;
          img.alt = d.code + ' 封面';
          img.decoding = 'async';
          img.referrerPolicy = 'no-referrer';
          img.draggable = false;
          img.addEventListener('error', function () {
            coverBox.remove();
          });
          coverBox.appendChild(img);
          panel.appendChild(coverBox);
        }
        if (d.title)
          panel.appendChild(el('p', 'pb-title', d.title));

        var actions = el('div', 'pb-actions');
        if (d.isLTX) {
          // In-app LTX page via bridge, not an
          // external link: the verified session
          // and clipboard auto-fill live natively.
          var ltxBtn = el('button',
            'pb-act pb-primary pb-ltx-detail',
            '去 LTX 取链接');
          ltxBtn.type = 'button';
          ltxBtn.setAttribute('aria-label',
            '在 App 内打开 LTX 详情取链接 ' + d.code);
          ltxBtn.addEventListener('click',
            function () {
              try {
                window.webkit.messageHandlers
                  .pbLTXDetail.postMessage(d.code);
              } catch (err) {
                ltxBtn.textContent = '打开失败';
              }
            });
          actions.appendChild(ltxBtn);
        } else {
          var jump = el('a', 'pb-act pb-primary',
            '去 JavDB 找链接 ↗');
          jump.href = JAVDB_BASE
            + '/search?q=' + d.code + '&f=all';
          jump.target = '_blank';
          jump.rel = 'noopener noreferrer';
          actions.appendChild(jump);
        }

        var magnetBtn = el('button',
          'pb-act pb-ghost pb-magnet', '复制ed2k');
        magnetBtn.type = 'button';
        magnetBtn.setAttribute(
          'data-pb-magnet-code', d.code);
        magnetBtn.setAttribute('aria-label',
                               '复制ed2k ' + d.code);
        actions.appendChild(magnetBtn);

        if (d.w && window.sampleInfo
            && window.sampleInfo(d.w)
            && window.openPreview) {
          var prevBtn = el('button',
            'pb-act pb-ghost', '预览图');
          prevBtn.type = 'button';
          prevBtn.addEventListener('click',
            function () {
              var key = d.key;
              closeDetail();
              window.openPreview(key);
            });
          actions.appendChild(prevBtn);
        }
        if (d.key) {
          var favBtn = el('button', 'pb-act pb-ghost',
            d.fav ? '取消收藏' : '收藏');
          favBtn.type = 'button';
          favBtn.setAttribute('data-act', 'fav');
          favBtn.setAttribute('data-key', d.key);
          favBtn.addEventListener('click', function () {
            setTimeout(function () {
              var now = favBtn.getAttribute(
                'aria-pressed') === 'true';
              favBtn.textContent =
                now ? '取消收藏' : '收藏';
            }, 0);
          });
          actions.appendChild(favBtn);
        }
        panel.appendChild(actions);
        panel.appendChild(el('p', 'pb-note',
          d.isLTX
            ? '点「去 LTX 取链接」在 App 内打开 LTX '
              + '详情页，点它自己的复制磁力/ed2k，'
              + '链接会自动填到首页解析框。'
              + '也可以直接点「复制ed2k」。'
            : '这部不在 LTX 版里，点「去 JavDB '
              + '找链接」到 JavDB 搜这个番号取磁链，'
              + '或直接点「复制ed2k」。'));

        root.appendChild(panel);
        root.addEventListener('click', function (e) {
          if (e.target === root) closeDetail();
        });
        document.body.appendChild(root);
      }

      document.addEventListener('click', function (e) {
        if (!e.target || !e.target.closest) return;
        if (e.target.closest('#pb-detail')) return;
        if (e.target.closest('.fav')) return;
        var hit = e.target.closest(
          '.card .cover, .card .title');
        if (!hit) return;
        var card = hit.closest('.card');
        if (!card) return;
        e.preventDefault();
        e.stopPropagation();
        openDetail(card);
      }, true);
      document.addEventListener('keydown', function (e) {
        if (e.key === 'Escape') closeDetail();
      });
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
    WKNavigationDelegate, WKScriptMessageHandler {
    private var webView: WKWebView?
    private var continuation:
        CheckedContinuation<Outcome, Never>?
    private var timeout: Task<Void, Never>?
    private var attempts = 0
    private var startedAt = Date()
    private var host = ""
    private var clickedCopy = false
    private var reloadedForSession = 0
    private var lastClickAt = Date.distantPast
    private var copyClickCount = 0
    /// Re-click policy (2026-12-30 14:40 device
    /// log, 1.8.220): every fetch clicked at ~3s,
    /// the visible 安全会话未建立 hint appeared
    /// ~3s after the tap and then STAYED, native
    /// reloaded once at click+12s, clicked again,
    /// hint again, failed at waited=30s
    /// (clicks=2 reloads=1, four titles in a row).
    /// The same code succeeded in 1.8.214
    /// (clicks=1 reloads=0, ~3s) only when the
    /// intercept landed before the hint. The hint
    /// is a persistent banner, not proof the tap
    /// failed for good: the session handshake can
    /// finish behind it, and reloading throws that
    /// progress away and re-arms the same early
    /// tap into the same not-ready session.
    /// So: NEVER reload for secureHint. Keep the
    /// page, wait for the hook intercept, and
    /// re-tap LTX's own copy button every few
    /// seconds (hint visible or not) — the first
    /// tap after the session establishes takes
    /// the proven ~3s intercept path. Single
    /// user-requested title only, capped taps.
    /// Bounds (fix B): the old 50s window / 8 taps
    /// made a gated title burn ~51s before the
    /// magnet routes even started. Successes land
    /// by ~3s, so the page now gets 15s total and
    /// 3 taps (~3s early, ~7s, ~11s); a secure
    /// hint still showing at 12s is judged gated
    /// and handed to the manual page / magnet
    /// instead of polling to the deadline.
    nonisolated static let reclickInterval: TimeInterval = 4
    nonisolated static let maxCopyClicks = 3
    nonisolated static let deadlineSeconds: TimeInterval = 15
    nonisolated static let secureGatedSeconds: TimeInterval = 12
    private var lastSecureHint = false
    private var lastGated = false
    private var scanLoopStarted = false
    private var lastScanLogKey = ""
    private var scrolledForLazyRender = false
    // Native diag convergence (1.8.171 log still
    // flooded): the JS cap is per-frame/per-load
    // (hook injects into every subframe, reload
    // re-arms it), so only a native cap bounds the
    // log. Early-click state is applied before the
    // cap check; suppressed lines are counted and
    // summarised in finish(), never silently lost.
    private var diagLogged = 0
    private var diagSuppressed = 0
    private var diagSeenNative: Set<String> = []

    /// Shared process pool: every 取链 used to spin a
    /// fresh web process + TLS + session handshake
    /// (device waited=21s, most of it page load).
    /// Reusing the pool and prewarming the LTX home
    /// page when the 片单 opens keeps the 安全会话
    /// and connection alive for the actual fetch.
    private static let processPool = WKProcessPool()
    private static var prewarmView: WKWebView?
    private static var lastPrewarm: [String: Date] = [:]

    @MainActor
    static func prewarm(base: String) {
        let trimmed = base.hasSuffix("/")
            ? String(base.dropLast()) : base
        guard let url = URL(string: trimmed + "/"),
              let host = url.host else { return }
        if let last = lastPrewarm[host],
           Date().timeIntervalSince(last) < 300 {
            return
        }
        lastPrewarm[host] = Date()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.processPool = processPool
        let view = WKWebView(
            frame: CGRect(x: 0, y: 0,
                          width: 390, height: 844),
            configuration: config)
        view.customUserAgent = SiteCookieStore.browserUA
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        if let window = UIApplication.shared
            .connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) {
            window.insertSubview(view, at: 0)
        }
        prewarmView?.removeFromSuperview()
        prewarmView = view
        Task { @MainActor in
            await SiteCookieStore.seedWebViewStore(
                host: host)
            view.load(URLRequest(url: url))
            // Keep it alive ~45s so the session
            // handshake finishes and a tap within
            // that window reuses the warm page/
            // connection, then drop the view;
            // cookies/connection stay in the shared
            // store + process pool.
            try? await Task.sleep(
                nanoseconds: 45_000_000_000)
            if prewarmView === view {
                view.stopLoading()
                view.removeFromSuperview()
                prewarmView = nil
            }
        }
    }

    /// Why a scan ended, so callers stop blaming
    /// verification for every failure: gated =
    /// LTX withholds the link (in-page check /
    /// login / quota), noLink = page loaded but
    /// carries no complete ed2k, network = load
    /// itself failed.
    enum Outcome {
        case found(String)
        case gated
        case noLink
        case network
        /// Superseded by a newer 取链 (latest-wins
        /// queue) or delivered via magnet grace.
        case cancelled
    }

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
      // Windowed candidate extraction: this runs
      // every 400ms pre-click, and the old version
      // lowercased + regex-scanned the whole
      // innerHTML (MBs) each time, competing with
      // the page JS that must answer the copy tap.
      var found = [], ed2kCount = 0, pos = 0;
      while (found.length < 20 && ed2kCount < 200) {
        var idx = text.indexOf('ed2k', pos);
        if (idx < 0) break;
        ed2kCount++;
        var m = text.slice(idx, idx + 1600).match(
          /ed2k:\/\/\|file\|[^"'<>\s\\]+/i);
        if (m) found.push(m[0]);
        pos = idx + 4;
      }
      return {
        links: found,
        ed2kCount: ed2kCount,
        gated: /"gated"\s*:\s*true/.test(text)
          || text.indexOf('ed2k://|file|...') >= 0
          || /challenges\.cloudflare\.com/i.test(text),
        loginHint: text.indexOf('登录后') >= 0
          || text.indexOf('请先登录') >= 0
          || /\/login/i.test(text),
        // Visible failure phrases only. The old
        // bare '安全会话' substring searched the
        // whole innerHTML (scripts/templates carry
        // the word permanently), so secureHint was
        // true on every scan and native reloaded
        // ~3s after every copy tap, killing the
        // in-flight copy request and restarting
        // the handshake — the 50s secure-session
        // loop in the 2026-12-30 device log
        // (attempts=17 waited=50s; successes were
        // intercepts that landed inside 3s).
        secureHint: (function () {
          var visible = document.body
            ? String(document.body.innerText || '')
            : '';
          return visible.indexOf('安全会话未建立') >= 0
            || visible.indexOf('请重新建立安全会话') >= 0
            || visible.indexOf('重新建立安全会话') >= 0;
        })(),
        hasCopyButton: Array.prototype.some.call(
          document.querySelectorAll('button,a,[role=button]'),
          function (el) {
            return String(el.textContent || '')
              .indexOf('复制 ed2k') >= 0
              || String(el.textContent || '')
              .indexOf('复制ed2k') >= 0;
          }),
        title: document.title || '',
        href: location.href || ''
      };
    })()
    """#


    /// The complete ed2k is NOT in the DOM (device
    /// 2026-12-28: gated=false, ed2kCount=2,
    /// candidates=0, 复制 ed2k button visible): LTX
    /// requests it only when its copy button is
    /// tapped, inside its 安全会话, then writes it to
    /// the clipboard. So intercept exactly that
    /// page-issued result — clipboard write, fetch /
    /// XHR response — and forward a complete ed2k.
    /// Single user-requested title only, never bulk.
    nonisolated static let copyHookScript = """
    (function () {
      if (window.__pbLTXCopyHook) return;
      window.__pbLTXCopyHook = true;
      var re = /ed2k:\\/\\/\\|file\\|[^|<>"'\\s]+\\|\\d+\\|[0-9a-fA-F]{32}\\|\\//;
      function variants(t) {
        var out = [t];
        try { out.push(decodeURIComponent(t)); } catch (e) {}
        out.push(t.replace(/\\u007c/gi, '|')
          .replace(/&#124;/g, '|')
          .replace(/&amp;/g, '&'));
        return out;
      }
      var diagSeen = {}, diagCount = 0;
      function scan(text, via) {
        try {
          var t = String(text || '');
          // Windowed match: fetch/XHR/mutation payloads
          // can be MBs and variants() decode+regex over
          // the whole string ran BEFORE the diag cap,
          // so the cap bounded log lines but not the
          // main-thread work delaying the copy answer.
          // Small payloads keep the old full scan (fully
          // encoded links); large ones scan windows
          // around each 'ed2k' (a complete link is
          // <1600 chars and contains 'ed2k' literally
          // or percent/entity-encoded after it).
          var windows = [];
          if (t.length <= 20000) {
            windows = [t];
          } else {
            var pos = 0;
            while (windows.length < 8) {
              var idx = t.indexOf('ed2k', pos);
              if (idx < 0) break;
              windows.push(t.slice(idx, idx + 1600));
              pos = idx + 4;
            }
          }
          for (var w = 0; w < windows.length; w++) {
            var vs = variants(windows[w]);
            for (var i = 0; i < vs.length; i++) {
              var m = vs[i].match(re);
              if (m) {
                window.webkit.messageHandlers
                  .pbLTXCopy.postMessage(m[0]);
                return;
              }
            }
          }
          // Destination diagnostics (no content).
          // Mutation diag is pure noise (fires on every
          // render tick, length-varying keys defeat
          // dedupe) and is now off entirely; mutation
          // link forwarding above is unchanged. Other
          // channels keep dedupe + cap 6 per frame;
          // the native side caps the total across
          // frames/reloads. Complete ed2k above is
          // forwarded before this, always.
          if (via !== 'mutation'
              && t.length > 0 && diagCount < 6) {
            var ec = t.length <= 20000
              ? t.split('ed2k').length - 1 : -1;
            var pc = t.length <= 20000
              ? t.split('|').length - 1 : -1;
            var key = via + ':' + t.length
              + ':' + ec + ':' + pc;
            if (!diagSeen[key]) {
              diagSeen[key] = true; diagCount++;
              window.webkit.messageHandlers
                .pbLTXCopy.postMessage('diag:' + via
                  + ' len=' + t.length
                  + ' ed2k=' + ec + ' pipe=' + pc);
            }
          }
        } catch (e) {}
      }
      if (navigator.clipboard
          && navigator.clipboard.writeText) {
        var orig = navigator.clipboard.writeText
          .bind(navigator.clipboard);
        navigator.clipboard.writeText = function (t) {
          scan(t, 'clipboard');
          return orig(t).catch(function () {});
        };
      }
      if (window.fetch) {
        var origFetch = window.fetch.bind(window);
        window.fetch = function () {
          return origFetch.apply(null, arguments)
            .then(function (resp) {
              try {
                resp.clone().text().then(function (x) { scan(x, 'fetch'); })
                  .catch(function () {});
              } catch (e) {}
              return resp;
            });
        };
      }
      var origOpen = XMLHttpRequest.prototype.open;
      var origSend = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function () {
        this.__pbLTX = true;
        return origOpen.apply(this, arguments);
      };
      XMLHttpRequest.prototype.send = function () {
        if (this.__pbLTX) {
          this.addEventListener('load', function () {
            try { scan(this.responseText, 'xhr'); }
            catch (e) {}
          });
        }
        return origSend.apply(this, arguments);
      };
      document.addEventListener('copy', function () {
        var el = document.activeElement;
        scan(String((el && el.value) || window.getSelection() || ''), 'copy-event');
      }, true);
      // 1.8.165: 1.8.164 log had NO diag lines at all,
      // so either the hook never installed or none of
      // clipboard/fetch/xhr/copy fired. Install diag
      // proves installation; extra channels cover
      // ClipboardItem.write, execCommand, WebSocket
      // and DOM mutation (link rendered after tap).
      try {
        // Main frame only: hook injects into every
        // subframe and each used to post this line.
        if (window.top === window) {
          window.webkit.messageHandlers.pbLTXCopy
            .postMessage('diag:hook-installed len=0 ed2k=0 pipe=0');
        }
      } catch (e) {}
      if (navigator.clipboard && navigator.clipboard.write) {
        var origWrite = navigator.clipboard.write
          .bind(navigator.clipboard);
        navigator.clipboard.write = function (items) {
          try {
            (items || []).forEach(function (it) {
              (it.types || []).forEach(function (ty) {
                it.getType(ty).then(function (blob) {
                  return blob.text();
                }).then(function (x) {
                  scan(x, 'clipboard-item');
                }).catch(function () {});
              });
            });
          } catch (e) {}
          return origWrite(items).catch(function () {});
        };
      }
      var origExec = document.execCommand
        ? document.execCommand.bind(document) : null;
      if (origExec) {
        document.execCommand = function (cmd) {
          var r = origExec.apply(null, arguments);
          if (String(cmd).toLowerCase() === 'copy') {
            var el = document.activeElement;
            scan(String((el && el.value)
              || window.getSelection() || ''), 'execcommand');
          }
          return r;
        };
      }
      if (window.WebSocket) {
        var OrigWS = window.WebSocket;
        window.WebSocket = function (url, protocols) {
          var ws = protocols
            ? new OrigWS(url, protocols) : new OrigWS(url);
          ws.addEventListener('message', function (ev) {
            if (typeof ev.data === 'string')
              scan(ev.data, 'websocket');
          });
          return ws;
        };
        window.WebSocket.prototype = OrigWS.prototype;
      }
      try {
        var mo = new MutationObserver(function (muts) {
          // One windowed scan per batch at most: the
          // old observer scanned the mutated target's
          // whole textContent for every record, so a
          // rendering page saturated its own main
          // thread (and the diag log) before the copy
          // answer could arrive.
          for (var k = 0; k < muts.length; k++) {
            var m = muts[k], t = '';
            if (m.type === 'attributes'
                && m.target.getAttribute) {
              t = m.target.getAttribute(
                m.attributeName) || '';
            } else if (m.addedNodes
                && m.addedNodes.length) {
              for (var n = 0;
                   n < m.addedNodes.length; n++) {
                t += String(m.addedNodes[n]
                  .textContent || '');
                if (t.length > 20000) break;
              }
            } else if (m.type === 'characterData'
                && m.target) {
              // Text node only; a childList removal's
              // target is the whole container and
              // building its textContent is the cost
              // being avoided.
              t = String(m.target.textContent || '');
            }
            var idx = t.indexOf('ed2k');
            if (idx >= 0) {
              scan(t.slice(Math.max(0, idx - 20),
                           idx + 1600), 'mutation');
              break;
            }
          }
        });
        mo.observe(document.documentElement,
          { subtree: true, childList: true,
            attributes: true, characterData: true });
      } catch (e) {}
    })();
    """

    /// Tap LTX's own 复制 ed2k button once (the only
    /// action that makes the page request the link).
    nonisolated static let clickCopyScript = """
    (function () {
      var els = document.querySelectorAll(
        'button,a,[role=button]');
      for (var i = 0; i < els.length; i++) {
        var label = String(els[i].textContent || '');
        if (/复制\\s*ed2k/i.test(label)) {
          els[i].click();
          return 'clicked:' + label.slice(0, 40);
        }
      }
      return 'not-found:' + els.length;
    })()
    """

    /// Early in-page tap (1.8.170 speed): native used
    /// to wait for didFinish (~17s in the 21s log)
    /// plus 3 scans at 1.5s before tapping. This
    /// watcher runs from document start, polls every
    /// 250ms, and taps LTX's own 复制 ed2k once the
    /// button has been present ~0.8s (session
    /// handshake gets a head start; if it still
    /// answers 安全会话, native reloads once and the
    /// watcher re-arms on the fresh page). Only in
    /// the automatic fetch view — the manual page
    /// keeps the user's own tap. Single title only.
    nonisolated static let earlyClickScript = """
    (function () {
      if (window.__pbLTXEarlyClick) return;
      window.__pbLTXEarlyClick = true;
      var seenAt = 0, tries = 0;
      var timer = setInterval(function () {
        tries++;
        if (tries > 160) { clearInterval(timer); return; }
        var els = document.querySelectorAll(
          'button,a,[role=button]');
        for (var i = 0; i < els.length; i++) {
          var label = String(els[i].textContent || '');
          if (/复制\\s*ed2k/i.test(label)) {
            if (!seenAt) { seenAt = Date.now(); return; }
            if (Date.now() - seenAt < 2500) return;
            // Tap even if the 安全会话 hint is
            // already visible: it is a persistent
            // banner (14:40 log), and postponing
            // for it can starve the first tap
            // forever. Native re-taps every 6s if
            // this tap is refused.
            clearInterval(timer);
            try {
              window.webkit.messageHandlers.pbLTXCopy
                .postMessage('diag:early-click len=0 ed2k=0 pipe=0');
            } catch (e) {}
            els[i].click();
            return;
          }
        }
      }, 250);
    })();
    """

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

    /// Latest-wins queue: two hidden pages share
    /// one LTX 安全会话 and interleaved taps
    /// invalidate each other's handshake, so only
    /// one page runs at a time — but the old
    /// serial queue made a second tap wait out
    /// the first title's full window before even
    /// starting. Now a fetch for a different
    /// 番号 cancels the previous page outright
    /// (teardown is enqueued on the main actor
    /// before the new page loads, so sessions
    /// never interleave), a fetch for the same
    /// 番号 merges into the in-flight one, and a
    /// found ed2k is cached for the session.
    private static var activeFetch:
        (key: String, token: UUID,
         task: Task<Outcome, Never>)?
    private static var foundCache: [String: String] = [:]

    static func fetchEd2k(base: String, code: String)
        async -> Outcome {
        let trimmed = base.hasSuffix("/")
            ? String(base.dropLast()) : base
        guard let url = URL(
            string: trimmed + "/movie/" + code)
        else { return .network }
        let key = trimmed + "|"
            + POVMagnet.normalized(code)
        if let cached = foundCache[key] {
            return .found(cached)
        }
        if let active = activeFetch, active.key == key {
            return await awaitFetch(active.task)
        }
        if let active = activeFetch {
            active.task.cancel()
            activeFetch = nil
        }
        let token = UUID()
        let task = Task { @MainActor in
            if Task.isCancelled {
                return Outcome.cancelled
            }
            let page = LTXVerifiedPage()
            return await page.load(url: url)
        }
        activeFetch = (key, token, task)
        let outcome = await awaitFetch(task)
        if activeFetch?.token == token {
            activeFetch = nil
        }
        if case .found(let ed2k) = outcome {
            foundCache[key] = ed2k
        }
        return outcome
    }

    /// Awaiting an unstructured task ignores the
    /// caller's cancellation; forward it so a
    /// superseded/grace-delivered fetch tears its
    /// page down now instead of at the deadline.
    private static func awaitFetch(
        _ task: Task<Outcome, Never>) async -> Outcome {
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func load(url: URL) async -> Outcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                continuation = cont
                startedAt = Date()
                host = url.host ?? ""
                let config = WKWebViewConfiguration()
                config.websiteDataStore = .default()
                config.processPool = Self.processPool
                config.userContentController.add(
                    self, name: "pbLTXCopy")
                config.userContentController.addUserScript(
                    WKUserScript(
                        source: Self.copyHookScript,
                        injectionTime: .atDocumentStart,
                        forMainFrameOnly: false))
                config.userContentController.addUserScript(
                    WKUserScript(
                        source: Self.earlyClickScript,
                        injectionTime: .atDocumentStart,
                        forMainFrameOnly: true))
                let view = WKWebView(
                    frame: CGRect(x: 0, y: 0,
                                  width: 390, height: 844),
                    configuration: config)
                view.customUserAgent =
                    SiteCookieStore.browserUA
                view.navigationDelegate = self
                webView = view
                // Attach to the key window (invisible,
                // non-interactive): a WKWebView outside
                // any window throttles JS and LTX's
                // in-page check never runs, so the link
                // stayed withheld even after the user
                // verified in 源管理 (2026-12-28).
                view.alpha = 0.01
                view.isUserInteractionEnabled = false
                if let window = UIApplication.shared
                    .connectedScenes
                    .compactMap({ $0 as? UIWindowScene })
                    .flatMap(\.windows)
                    .first(where: \.isKeyWindow) {
                    window.insertSubview(view, at: 0)
                }
                timeout = Task { [weak self] in
                    try? await Task.sleep(
                        nanoseconds: UInt64(
                            Self.deadlineSeconds
                            * 1_000_000_000))
                    guard let self,
                          !Task.isCancelled else { return }
                    self.finish(
                        self.lastSecureHint || self.lastGated
                            ? .gated : .network,
                        reason: self.lastSecureHint
                            ? "secure-session" : "timeout")
                }
                AppLog.log(
                    "LTX verified page loading "
                    + "\(url.host ?? "?")\(url.path)",
                    category: "sources")
                // Same session everywhere: seed the
                // Keychain-saved verification/login
                // cookies into the shared store first.
                Task { @MainActor [weak self] in
                    if let host = url.host {
                        await SiteCookieStore
                            .seedWebViewStore(host: host)
                    }
                    guard let self,
                          self.continuation != nil
                    else { return }
                    AppLog.log(
                        "LTX seed done t="
                        + "\(Int(Date().timeIntervalSince(self.startedAt) * 1000))ms",
                        category: "sources")
                    view.load(URLRequest(url: url))
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.finish(.cancelled,
                            reason: "superseded")
            }
        }
    }

    private func finish(_ value: Outcome,
                        reason: String) {
        guard continuation != nil else { return }
        timeout?.cancel()
        timeout = nil
        webView?.stopLoading()
        webView?.configuration.userContentController
            .removeScriptMessageHandler(
                forName: "pbLTXCopy")
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
        // Cookies this page earned (rotated
        // verification / login) go back to the
        // Keychain so URLSession replays the
        // current session, not a stale one.
        let host = self.host
        if !host.isEmpty {
            Task { @MainActor in
                await SiteCookieStore
                    .harvestWebViewStore(host: host)
            }
        }
        let cont = continuation
        continuation = nil
        let waited = Int(Date()
            .timeIntervalSince(startedAt))
        AppLog.log(
            "LTX verified page done: \(reason) "
            + "attempts=\(attempts) waited=\(waited)s "
            + "clicks=\(copyClickCount) "
            + "reloads=\(reloadedForSession)"
            + (diagSuppressed > 0
                ? " diagSuppressed=\(diagSuppressed)"
                : ""),
            category: "sources")
        cont?.resume(returning: value)
    }

    /// Start scanning at didCommit, not didFinish:
    /// the 21s log spent ~17s waiting for full load
    /// before the first scan, while the copy button
    /// (and the hook) were ready seconds in.
    func webView(_ webView: WKWebView,
                 didCommit navigation: WKNavigation!) {
        AppLog.log(
            "LTX didCommit t="
            + "\(Int(Date().timeIntervalSince(startedAt) * 1000))ms",
            category: "sources")
        startScanLoop(webView)
    }

    func webView(_ webView: WKWebView,
                 didFinish navigation: WKNavigation!) {
        startScanLoop(webView)
    }

    private func startScanLoop(_ webView: WKWebView) {
        guard !scanLoopStarted,
              continuation != nil else { return }
        scanLoopStarted = true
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
                self.finish(.found(complete),
                            reason: "ok")
                return
            }
            let href = dict["href"] as? String ?? ""
            let hostPath = URL(string: href).map {
                "\($0.host ?? "?")\($0.path)"
            } ?? "?"
            // Log only on state change (fast polling
            // would otherwise flood the log).
            let logKey = "\(hostPath)|"
                + "\(dict["ed2kCount"] as? Int ?? -1)|"
                + "\(links.count)|"
                + "\(dict["gated"] as? Bool ?? false)|"
                + "\(dict["secureHint"] as? Bool ?? false)|"
                + "\(dict["hasCopyButton"] as? Bool ?? false)"
            if logKey != self.lastScanLogKey {
                self.lastScanLogKey = logKey
                AppLog.log(
                    "LTX verified page scan "
                    + "#\(self.attempts) at \(hostPath) "
                    + "titleLen=\((dict["title"] as? String ?? "").count) "
                    + "ed2kCount=\(dict["ed2kCount"] as? Int ?? -1) "
                    + "candidates=\(links.count) "
                    + "lengths=\(links.map(\.count)) "
                    + "gated=\(dict["gated"] as? Bool ?? false) "
                    + "loginHint=\(dict["loginHint"] as? Bool ?? false) "
                    + "secureHint=\(dict["secureHint"] as? Bool ?? false) "
                    + "hasCopyButton=\(dict["hasCopyButton"] as? Bool ?? false) "
                    + "copyButtons=\(dict["copyButtons"] as? Int ?? -1) "
                    + "ready=\(dict["readyState"] as? String ?? "?")",
                    category: "sources")
            }
            let gated = dict["gated"] as? Bool ?? false
            let secureHint =
                dict["secureHint"] as? Bool ?? false
            self.lastGated = gated
            self.lastSecureHint = secureHint
            let hasCopyButton =
                dict["hasCopyButton"] as? Bool ?? false
            // Link is requested on copy tap, not in
            // DOM: tap LTX's own button and let the
            // hook forward the result. secureHint
            // NEVER reloads and never blocks a tap
            // (see reclickInterval). The in-page
            // watcher normally taps first (~3s,
            // the 1.8.214 success path) and sets
            // clickedCopy via its diag message;
            // native then re-taps every
            // reclickInterval until the intercept
            // lands or the tap cap / bounds hit.
            let elapsed = Date()
                .timeIntervalSince(self.startedAt)
            let sinceClick = Date()
                .timeIntervalSince(self.lastClickAt)
            if !gated, hasCopyButton,
               self.copyClickCount < Self.maxCopyClicks,
               (!self.clickedCopy
                || sinceClick >= Self.reclickInterval),
               elapsed >= 5 {
                self.clickedCopy = true
                self.copyClickCount += 1
                self.lastClickAt = Date()
                AppLog.log(
                    "LTX tapping page copy button #"
                    + "\(self.copyClickCount)"
                    + " secureHint=\(secureHint)",
                    category: "sources")
                // Re-inject hook first (guard makes it
                // a no-op if already in), then tap and
                // LOG the result: 1.8.164 had neither
                // diag nor click result in the log.
                webView.evaluateJavaScript(
                    Self.copyHookScript)
                webView.evaluateJavaScript(
                    Self.clickCopyScript) { result, error in
                    AppLog.log(
                        "LTX click copy result="
                        + "\(result ?? "nil")"
                        + " error=\(error?.localizedDescription ?? "-")",
                        category: "sources")
                }
            }
            if gated, elapsed >= 8 {
                self.finish(.gated, reason: "gated")
                return
            }
            // Secure-session hint still showing at
            // 12s: the handshake is not landing for
            // this title. Judge gated now (manual
            // page / parallel magnet takes over)
            // instead of polling to the deadline —
            // the old code waited the full 50s here.
            if secureHint,
               elapsed >= Self.secureGatedSeconds {
                self.finish(.gated,
                            reason: "secure-session")
                return
            }
            // No copy button rendered at all (device
            // 2026-12-30 WAAA-669: ed2kCount=0, data
            // arrived in 1.6s, then polling a page
            // with nothing to tap): this title
            // carries no ed2k resource on LTX. Fail
            // at the deadline so the parallel magnet
            // path delivers instead. Scroll once at
            // ~3s first in case the resource block
            // lazy-renders on intersection.
            if !hasCopyButton, !gated,
               self.copyClickCount == 0 {
                if elapsed >= 3,
                   !self.scrolledForLazyRender {
                    self.scrolledForLazyRender = true
                    webView.evaluateJavaScript(
                        "window.scrollTo(0, "
                        + "document.body ? "
                        + "document.body.scrollHeight : 0)")
                }
                if elapsed >= Self.deadlineSeconds {
                    self.finish(.noLink,
                                reason: "no-copy-button")
                    return
                }
            }
            // Full window for the intercept: taps
            // continue behind a persistent hint
            // until the 15s deadline, then hand
            // over to the manual page (.gated) /
            // parallel magnet as before.
            if elapsed >= Self.deadlineSeconds {
                self.finish(
                    gated || secureHint
                        ? .gated : .noLink,
                    reason: secureHint
                        ? "secure-session"
                        : "no-complete-ed2k")
                return
            }
            let clicked = self.clickedCopy
            Task { @MainActor [weak self] in
                // 400ms pre-click while the page
                // settles; after the tap the hook
                // returns success immediately and this
                // loop is only a DOM/secure-hint
                // fallback, so back off to 1.2s and
                // stop competing with the page JS
                // answering the copy request.
                try? await Task.sleep(
                    nanoseconds: clicked
                        ? 1_200_000_000
                        : (elapsed < Self.deadlineSeconds
                            ? 400_000_000
                            : 1_000_000_000))
                guard let self,
                      let view = self.webView,
                      self.continuation != nil
                else { return }
                self.scan(view)
            }
        }
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage) {
        guard let text = message.body as? String
        else { return }
        if text.hasPrefix("diag:") {
            if text.hasPrefix("diag:early-click") {
                clickedCopy = true
                copyClickCount += 1
                lastClickAt = Date()
            }
            if diagLogged < 16,
               !diagSeenNative.contains(text) {
                diagSeenNative.insert(text)
                diagLogged += 1
                AppLog.log(
                    "LTX copy " + text + " t="
                    + "\(Int(Date().timeIntervalSince(startedAt) * 1000))ms",
                    category: "sources")
            } else {
                diagSuppressed += 1
            }
            return
        }
        guard let complete = Self.completeEd2k(
            from: [text]) else { return }
        AppLog.log(
            "LTX copy result intercepted "
            + "len=\(text.count) t="
            + "\(Int(Date().timeIntervalSince(startedAt) * 1000))ms",
            category: "sources")
        finish(.found(complete), reason: "copy-hook")
    }

    func webView(_ webView: WKWebView,
                 didFail navigation: WKNavigation!,
                 withError error: Error) {
        finish(.network, reason: "nav-fail")
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation
                    navigation: WKNavigation!,
                 withError error: Error) {
        finish(.network,
               reason: "nav-fail-provisional")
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
    @State private var reloadToken = 0

    var body: some View {
        NavigationStack {
            LTXManualWebView(code: code, reloadToken: reloadToken,
                             base: POVMagnet.ltxSource().apiBase) { link in
                onCopied(link)
                toast = .ok("已复制页面上的链接")
            }
            .navigationTitle("LTX 详情 · \(code)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("重新建立会话") {
                        reloadToken += 1
                        toast = .ok("正在重新建立安全会话…")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .safeAreaInset(edge: .top) {
                Text("在下方页面里点 LTX 自己的「复制 ed2k」按钮，链接会自动复制并填到首页。若页面提示请重新建立安全会话，点左上角「重新建立会话」等页面刷新完再点复制；要求验证或登录时先在这里完成，登录态会保存复用。")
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
    var reloadToken: Int = 0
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
            context.coordinator.host = url.host ?? ""
            // Seed saved verification/login cookies
            // so this page runs the same session
            // the user verified in 源管理； if they
            // log in here, the copy hook harvests
            // the session back for 取链.
            Task { @MainActor in
                if let host = url.host {
                    await SiteCookieStore
                        .seedWebViewStore(host: host)
                }
                webView.load(URLRequest(url: url))
            }
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView,
                      context: Context) {
        context.coordinator.onCopied = onCopied
        if context.coordinator.reloadToken != reloadToken {
            context.coordinator.reloadToken = reloadToken
            context.coordinator.diagLogged = 0
            context.coordinator.diagSeenNative = []
            AppLog.log("LTX manual page reload for session",
                       category: "sources")
            webView.reload()
        }
    }

    static func dismantleUIView(
        _ webView: WKWebView,
        coordinator: Coordinator) {
        // Whatever session the user earned here
        // (verification / login) goes back to the
        // Keychain even if they never tapped copy.
        if !coordinator.host.isEmpty {
            let host = coordinator.host
            Task { @MainActor in
                await SiteCookieStore
                    .harvestWebViewStore(host: host)
            }
        }
        webView.stopLoading()
        webView.configuration.userContentController
            .removeScriptMessageHandler(
                forName: "pbLTXCopy")
    }

    private static let clipboardHook =
        LTXVerifiedPage.copyHookScript
    final class Coordinator: NSObject,
        WKScriptMessageHandler {
        var onCopied: (String) -> Void
        var host = ""
        var reloadToken = 0
        var diagLogged = 0
        var diagSeenNative: Set<String> = []
        init(onCopied: @escaping (String) -> Void) {
            self.onCopied = onCopied
        }
        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage) {
            guard let text = message.body as? String,
                  !text.isEmpty else { return }
            if text.hasPrefix("diag:") {
                // Same native cap as the automatic
                // fetch: JS cap is per-frame/per-load.
                if diagLogged < 16,
                   !diagSeenNative.contains(text) {
                    diagSeenNative.insert(text)
                    diagLogged += 1
                    AppLog.log(
                        "LTX manual copy " + text,
                        category: "sources")
                }
                return
            }
            AppLog.log(
                "LTX manual page copy tapped, "
                + "len=\(text.count) "
                + "ed2k=\(text.hasPrefix("ed2k://"))",
                category: "sources")
            if !host.isEmpty {
                let host = self.host
                Task { @MainActor in
                    await SiteCookieStore
                        .harvestWebViewStore(host: host)
                }
            }
            onCopied(text)
        }
    }
}
