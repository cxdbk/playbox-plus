import SwiftUI
import WebKit

/// App 内过验证 (v1.8.96): opens the gated site
/// (LTX / JavDB) in a WKWebView so the USER passes
/// Cloudflare/Turnstile verification or logs in
/// themselves — nothing is bypassed or solved
/// automatically. "保存验证 cookie" copies the web
/// view's cookies for that host into the Keychain;
/// source requests then reuse them with the same UA.
/// Cookie values are never shown, logged or stored
/// anywhere else.
struct SiteVerificationView: View {
    let source: VideoSource
    var onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var holder = WebViewHolder()
    @State private var toast: PBToast?
    @State private var saved = false
    @State private var hostIndex = 0
    @State private var loadState: LoadState = .loading
    @State private var attempt = 0
    /// Classification of the page currently shown
    /// (v1.8.183): region/challenge pages must not
    /// be remembered as the working host, and
    /// cookies are only saved from a normal page.
    @State private var pageClass:
        JavDBClient.PageClass?
    /// One auto-rotation per attempt: redirect
    /// chains fire several finish events and must
    /// not burn through every domain at once.
    @State private var rotatedAttempt = -1

    enum LoadState: Equatable {
        case loading, loaded, allFailed
    }

    /// JavDB opens its effective domain (custom domain
    /// from 源管理 first, else the source address) so
    /// verification happens on the domain requests
    /// actually use; cookies are saved per that host.
    private var baseURL: URL? {
        source.kind == "javdb"
            ? JavDBClient.effectiveBaseURL(source: source)
            : SourceClients.baseURL(source.apiBase)
    }

    /// Domains the verification page can rotate
    /// through: JavDB gets custom > working > source
    /// address > backend mirrors > built-ins (same
    /// order requests use); other sources just their
    /// own address.
    private var candidateURLs: [URL] {
        if source.kind == "javdb" {
            let hosts = JavDBClient.candidateHosts(
                source: source)
            if !hosts.isEmpty {
                return hosts.compactMap {
                    URL(string: "https://\($0)")
                }
            }
        }
        return baseURL.map { [$0] } ?? []
    }

    private var currentURL: URL? {
        let urls = candidateURLs
        guard !urls.isEmpty else { return nil }
        return urls[min(hostIndex, urls.count - 1)]
    }

    private var host: String {
        currentURL?.host ?? ""
    }

    private var statusText: String {
        let total = candidateURLs.count
        switch loadState {
        case .loading:
            return "正在打开 \(host)"
                + (total > 1
                   ? "（第 \(hostIndex + 1)/\(total) 个域名）…"
                   : "…")
        case .loaded:
            switch pageClass {
            case .loginWall:
                return "已打开 \(host)，当前是登录页："
                    + "登录完成、跳到正常页面后再保存"
            case .challenge:
                return "已打开 \(host)，当前是验证拦截页："
                    + "在下方过完验证、跳到正常页面后再保存"
            case .regionBlocked:
                return "\(host) 地区封锁：换节点地区，"
                    + "或点「换域名」/填自定义域名"
            default:
                return "已打开 \(host)，在下方过验证 / 登录"
            }
        case .allFailed:
            return "域名都打不开（白屏/加载失败）。"
                + "换个节点地区，或点「换域名」重试，"
                + "或回源管理填自定义域名。"
        }
    }

    /// White screen / load failure / timeout: move to
    /// the next domain automatically; after the last
    /// one, stop and say so instead of spinning.
    private func rotateOrFail(reason: String) {
        let total = candidateURLs.count
        pageClass = nil
        if hostIndex + 1 < total {
            hostIndex += 1
            attempt += 1
            loadState = .loading
            saved = hasSavedForSource
            toast = .warn(
                "\(reason)，自动换域名 \(host)")
        } else {
            loadState = .allFailed
        }
    }

    private func manualRotate() {
        let total = candidateURLs.count
        guard total > 1 else { return }
        hostIndex = (hostIndex + 1) % total
        attempt += 1
        pageClass = nil
        loadState = .loading
        saved = hasSavedForSource
    }

    // Split out of body (CI #139): the inline
    // concatenation made the whole body expression
    // too complex for the type checker.
    private var isLoginSource: Bool {
        source.kind == "japonx"
    }

    /// JaponX saved state means a login save, not
    /// just an absorbed anonymous session cookie.
    private var hasSavedForSource: Bool {
        isLoginSource
            ? SiteCookieStore.hasLoginSaved(host: host)
            : SiteCookieStore.hasSaved(host: host)
    }

    private var headerMessage: String {
        if isLoginSource {
            // No verified /login route (SPA shell):
            // open the site itself and let the user
            // tap its own 登录 entry — never guess a
            // login URL, never prefill an account.
            return "在下方网页里点站点自己的「登录」，"
                + "用自己的账号登录（没有账号先注册，"
                + "如有年龄确认先点确认）。登录完成、"
                + "回到正常页面后点「保存登录 cookie」。"
                + "之后 JaponX 列表、详情和取流都会带"
                + "这份 cookie（存钥匙串，不回显），"
                + "VIP 片按你的账号权限播放。"
        }
        var text = "在下方网页里自己过验证 / 登录，完成后点"
            + "「保存验证 cookie」。之后该源请求会"
            + "复用这份 cookie（存钥匙串，不回显）。"
        if source.kind == "javdb" {
            text += "当前打开域名：\(host)。若页面显示"
                + "版权/地区禁止访问，是当前节点地区"
                + "被封，不是验证问题：请换一个地区"
                + "的节点，或回源管理给 JavDB 填一个"
                + "能打开的自定义域名再来过验证。"
        }
        return text
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text(headerMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity,
                           alignment: .leading)
                    .padding(12)
                statusRow
                if let url = currentURL {
                    ZStack {
                        SiteWebView(
                            holder: holder, url: url,
                            attempt: attempt,
                            onEvent: handleEvent)
                            .accessibilityIdentifier(
                                "site-verify-webview")
                        if loadState == .loading {
                            ProgressView()
                                .controlSize(.large)
                                .padding(16)
                                .background(
                                    .ultraThinMaterial,
                                    in: RoundedRectangle(
                                        cornerRadius: 14))
                        }
                    }
                } else {
                    Text("站点地址无效，先在源管理填域名。")
                        .foregroundStyle(.orange)
                        .padding()
                    Spacer()
                }
                actionRow
            }
            .pbToast($toast)
            .navigationTitle(isLoginSource
                ? "\(source.name) 登录"
                : "\(source.name) 过验证")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(
                    placement: .topBarTrailing) {
                    Button("完成") {
                        // Auto-save on the way out too:
                        // verifying then tapping 完成
                        // without 保存 was a silent
                        // no-op session.
                        saveCookies { dismiss() }
                    }
                        .accessibilityIdentifier(
                            "site-verify-done")
                }
            }
            .onAppear {
                saved = hasSavedForSource
            }
            .task(id: attempt) {
                // Stuck white screen: no finish event
                // within 15s counts as failed domain.
                try? await Task.sleep(
                    nanoseconds: 15_000_000_000)
                guard !Task.isCancelled,
                      loadState == .loading else {
                    return
                }
                rotateOrFail(reason: "加载超时")
            }
        }
    }

    private var statusRow: some View {
        HStack(spacing: 8) {
            if loadState == .loading {
                ProgressView()
                    .controlSize(.small)
            }
            Text(statusText)
                .font(.caption)
                .foregroundStyle(
                    loadState == .allFailed
                        ? .orange : .secondary)
                .lineLimit(2)
            Spacer()
            if candidateURLs.count > 1 {
                Button {
                    manualRotate()
                } label: {
                    Label("换域名",
                          systemImage:
                            "arrow.triangle.2.circlepath")
                        .font(.caption)
                }
                .buttonStyle(.pbBordered())
                .accessibilityIdentifier(
                    "site-verify-rotate")
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    /// Classify the loaded page from its probe.
    /// Region/challenge/login are told apart so a
    /// blocked domain is rotated away (JavDB) and
    /// never remembered as working, instead of the
    /// old "any finished load = success".
    private func classify(
        _ probe: SitePageProbe)
        -> JavDBClient.PageClass {
        if JavDBClient.isRegionBlocked(
            html: probe.text) {
            return .regionBlocked
        }
        let intermediate = probe.htmlLength < 8192
            && probe.title.isEmpty
            && probe.cardCount == 0
            && probe.scriptCount > 0
        if intermediate
            || GatedSiteFetch.isChallenge(
                status: 200,
                body: probe.title + " " + probe.text) {
            return .challenge
        }
        // Text login markers only for JavDB: LTX
        // pages can carry a 需要登录 banner while
        // otherwise normal, and blocking its save
        // would strand the verification session.
        // A visible password field blocks anywhere.
        if probe.hasVisiblePassword
            || (source.kind == "javdb"
                && JavDBClient.isLoginWall(
                    html: probe.text)) {
            return .loginWall
        }
        return .normal
    }

    private func handleEvent(_ event: SiteWebEvent) {
        switch event {
        case .started:
            if loadState != .allFailed {
                loadState = .loading
            }
        case .loaded(let probe):
            let pageClass = classify(probe)
            self.pageClass = pageClass
            AppLog.log(
                "site verify loaded host=\(host) "
                + "class=\(pageClass.rawValue) "
                + "title=\(probe.title.prefix(40))",
                category: "sources")
            // JavDB blocked domain: rotate to the
            // next mirror automatically and do NOT
            // write workingHost — remembering a
            // region/challenge domain made every
            // later request start on a dead host.
            // Other sources keep the page: their
            // challenge is what the user solves here.
            if source.kind == "javdb",
               pageClass == .regionBlocked
                || pageClass == .challenge {
                guard rotatedAttempt != attempt
                else { return }
                rotatedAttempt = attempt
                rotateOrFail(
                    reason: pageClass == .regionBlocked
                        ? "\(host) 地区封锁"
                        : "\(host) 验证拦截")
                return
            }
            loadState = .loaded
            // Remember the domain that actually
            // served a normal page so requests try
            // it early. Login/challenge pages do
            // not qualify yet; the post-login
            // navigation re-fires loaded as normal.
            if source.kind == "javdb",
               pageClass == .normal, !host.isEmpty {
                JavDBClient.workingHost = host
            }
        case .blank:
            rotateOrFail(reason: "页面白屏")
        case .failed:
            rotateOrFail(reason: "加载失败")
        }
    }

    private var actionRow: some View {
        VStack(spacing: 10) {
        HStack(spacing: 10) {
            Button {
                saveCookies()
            } label: {
                Label(saved
                      ? "已保存，可重新保存"
                      : (isLoginSource
                         ? "保存登录 cookie"
                         : "保存验证 cookie"),
                      systemImage: "key.fill")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.pbProminent())
            .accessibilityIdentifier(
                "site-verify-save")
            Button(role: .destructive) {
                SiteCookieStore.clear(host: host)
                saved = false
                toast = .ok("已清除保存的 cookie")
            } label: {
                Label("清除", systemImage: "trash")
                    .padding(.vertical, 6)
            }
            .buttonStyle(.pbBordered())
            .accessibilityIdentifier(
                "site-verify-clear")
        }
        // Copy the saved cookie header to the
        // clipboard at the user's request. The value
        // goes only to the pasteboard: never shown,
        // logged, or included in feedback.
        Button {
            if let header = SiteCookieStore
                .savedHeader(host: host),
               !header.isEmpty {
                UIPasteboard.general.string = header
                PBHaptics.success()
                toast = .ok(
                    "已保存 cookie 已复制到剪贴板")
            } else {
                PBHaptics.warning()
                toast = .warn(
                    "还没有保存的 cookie，先过验证"
                    + "并点「保存验证 cookie」")
            }
        } label: {
            Label("复制已保存 cookie",
                  systemImage: "doc.on.doc")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
        .buttonStyle(.pbBordered())
        .disabled(!saved)
        .accessibilityIdentifier(
            "site-verify-copy-cookie")
        }
        .padding(12)
    }

    private func saveCookies(
        then done: (() -> Void)? = nil) {
        guard !host.isEmpty,
              let webView = holder.webView else {
            toast = .warn("网页还没加载好，稍等再保存")
            done?()
            return
        }
        let host = self.host
        // Confirm a normal page before saving
        // (v1.8.183): saving from a region-block /
        // challenge / login page used to report
        // success with a useless cookie, and the
        // user only found out back in the source
        // list. Re-probe fresh — the page may have
        // navigated since the last loaded event.
        webView.evaluateJavaScript(
            SitePageProbeJS.script) { value, _ in
            let probe = SitePageProbeJS.parse(value)
            DispatchQueue.main.async {
                let pageClass = probe.map {
                    self.classify($0)
                }
                self.pageClass = pageClass
                guard pageClass == .normal else {
                    PBHaptics.warning()
                    self.toast = .warn(
                        Self.saveBlockedMessage(
                            pageClass))
                    AppLog.log(
                        "site verify save refused "
                        + "host=\(host) class="
                        + (pageClass?.rawValue
                           ?? "unknown"),
                        category: "sources",
                        level: .warning)
                    done?()
                    return
                }
                self.saveCookiesFromNormalPage(
                    host: host, webView: webView,
                    done: done)
            }
        }
    }

    private static func saveBlockedMessage(
        _ pageClass: JavDBClient.PageClass?)
        -> String {
        switch pageClass {
        case .regionBlocked:
            return "当前是地区封锁页，没保存 cookie："
                + "换节点地区或换域名，打开正常页面后再保存"
        case .challenge:
            return "当前还是验证拦截页，没保存 cookie："
                + "在网页里过完验证、跳到正常页面后再保存"
        case .loginWall:
            return "当前还是登录页，没保存 cookie："
                + "登录完成、跳到正常页面后再保存"
        default:
            return "当前页面还不正常，没保存 cookie："
                + "等页面加载完成后再保存"
        }
    }

    private func saveCookiesFromNormalPage(
        host: String, webView: WKWebView,
        done: (() -> Void)?) {
        // document.cookie catches cookies the HTTP
        // cookie store has not flushed yet right after
        // verification; store cookies (incl. HttpOnly)
        // merge over it.
        webView.evaluateJavaScript("document.cookie") {
            value, _ in
            let docCookie = value as? String ?? ""
            webView.configuration.websiteDataStore
                .httpCookieStore.getAllCookies { cookies in
                    let storeHeader = SiteCookieStore
                        .header(
                            cookies: cookies.map {
                                (name: $0.name,
                                 value: $0.value,
                                 domain: $0.domain)
                            },
                            host: host)
                    let header = SiteCookieStore
                        .mergedHeader(
                            defaults: [:],
                            saved: [docCookie, storeHeader]
                                .filter { !$0.isEmpty }
                                .joined(separator: "; "))
                        ?? ""
                    DispatchQueue.main.async {
                        guard !header.isEmpty else {
                            toast = .warn(
                                "没拿到该站点的 cookie，"
                                + "先在网页里过完验证再保存")
                            done?()
                            return
                        }
                        SiteCookieStore.save(
                            header: header, host: host)
                        if self.isLoginSource {
                            SiteCookieStore
                                .markLoginSaved(host: host)
                        }
                        // Redirects can land on www./a
                        // mirror: save under the actual
                        // final host too, and point
                        // JavDB rotation at it, so the
                        // saved session is the one
                        // requests reuse.
                        if let finalHost = holder.webView?
                            .url?.host?.lowercased(),
                           finalHost != host {
                            SiteCookieStore.save(
                                header: header,
                                host: finalHost)
                            if self.isLoginSource {
                                SiteCookieStore
                                    .markLoginSaved(
                                        host: finalHost)
                            }
                            if source.kind == "javdb" {
                                JavDBClient.workingHost =
                                    finalHost
                            }
                        } else if source.kind == "javdb" {
                            JavDBClient.workingHost = host
                        }
                        saved = true
                        PBHaptics.success()
                        toast = .ok(self.isLoginSource
                            ? "登录 cookie 已保存到钥匙串，"
                                + "回 JaponX 点 VIP 片试试"
                            : "验证 cookie 已保存到钥匙串，"
                                + "回视频源刷新试试")
                        onSaved()
                        done?()
                    }
                }
        }
    }
}

final class WebViewHolder: ObservableObject {
    var webView: WKWebView?
}

enum SiteWebEvent {
    case started
    case loaded(SitePageProbe)
    case blank, failed
}

/// Snapshot of the verification page used for
/// classification. Text is a short sample for
/// marker matching only — never logged whole,
/// never stored.
struct SitePageProbe: Decodable {
    var title: String
    var text: String
    var htmlLength: Int
    var scriptCount: Int
    var cardCount: Int
    var hasVisiblePassword: Bool
}

enum SitePageProbeJS {
    static let script = #"""
        JSON.stringify({
          title: document.title || '',
          text: (document.body
            ? document.body.innerText : '')
            .slice(0, 3000),
          htmlLength: document.documentElement
            ? document.documentElement
                .innerHTML.length : 0,
          scriptCount: document.scripts.length,
          cardCount: document.querySelectorAll(
            'a[href*="/v/"]').length,
          hasVisiblePassword: Array.from(
            document.querySelectorAll(
              'input[type="password"]'))
            .some(function(e) {
              return e.offsetParent !== null; })
        })
        """#

    static func parse(_ value: Any?) -> SitePageProbe? {
        guard let json = value as? String,
              let data = json.data(using: .utf8)
        else { return nil }
        return try? JSONDecoder().decode(
            SitePageProbe.self, from: data)
    }
}

private struct SiteWebView: UIViewRepresentable {
    let holder: WebViewHolder
    let url: URL
    let attempt: Int
    var onEvent: (SiteWebEvent) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onEvent: onEvent)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(
            frame: .zero, configuration: config)
        // Same UA as source requests: clearance cookies
        // are bound to the UA that earned them.
        webView.customUserAgent =
            SiteCookieStore.browserUA
        webView.navigationDelegate = context.coordinator
        holder.webView = webView
        context.coordinator.loadedAttempt = attempt
        // Seed Keychain-saved cookies into the
        // shared store so this page, the 片单
        // hidden page and the LTX manual page all
        // run one session.
        Task { @MainActor in
            if let host = url.host {
                await SiteCookieStore
                    .seedWebViewStore(host: host)
            }
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView,
                      context: Context) {
        context.coordinator.onEvent = onEvent
        if context.coordinator.loadedAttempt != attempt {
            context.coordinator.loadedAttempt = attempt
            context.coordinator.blankChecked = false
            webView.load(URLRequest(url: url))
        }
    }

    final class Coordinator: NSObject,
        WKNavigationDelegate {
        var onEvent: (SiteWebEvent) -> Void
        var loadedAttempt = -1
        var blankChecked = false

        init(onEvent: @escaping (SiteWebEvent) -> Void) {
            self.onEvent = onEvent
        }

        func webView(
            _ webView: WKWebView,
            didStartProvisionalNavigation
                navigation: WKNavigation!) {
            onEvent(.started)
        }

        func webView(
            _ webView: WKWebView,
            didFinish navigation: WKNavigation!) {
            // Probe the finished page for
            // classification. White screen and JS
            // intermediate pages get one recheck
            // after 2s: challenge widgets / bounce
            // scripts can land late and must not be
            // rotated away mid-flight.
            probePage(webView, retry: true)
        }

        private func probePage(
            _ webView: WKWebView, retry: Bool) {
            webView.evaluateJavaScript(
                SitePageProbeJS.script) {
                [weak self] value, _ in
                guard let self else { return }
                guard let probe = SitePageProbeJS
                    .parse(value) else {
                    if retry {
                        self.reprobe(webView)
                    } else if !self.blankChecked {
                        self.blankChecked = true
                        self.onEvent(.blank)
                    }
                    return
                }
                let blank = probe.text.count < 20
                    && probe.htmlLength < 500
                let intermediate =
                    probe.htmlLength < 8192
                    && probe.title.isEmpty
                    && probe.cardCount == 0
                    && probe.scriptCount > 0
                if (blank || intermediate) && retry {
                    self.reprobe(webView)
                } else if blank && !self.blankChecked {
                    self.blankChecked = true
                    self.onEvent(.blank)
                } else {
                    self.onEvent(.loaded(probe))
                }
            }
        }

        private func reprobe(_ webView: WKWebView) {
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 2) {
                [weak self, weak webView] in
                guard let self, let webView
                else { return }
                self.probePage(webView, retry: false)
            }
        }

        func webView(
            _ webView: WKWebView,
            didFail navigation: WKNavigation!,
            withError error: Error) {
            reportFailure(error)
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation
                navigation: WKNavigation!,
            withError error: Error) {
            reportFailure(error)
        }

        private func reportFailure(_ error: Error) {
            // Our own rotation cancels the previous
            // load; that is not a domain failure.
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain,
               ns.code == NSURLErrorCancelled {
                return
            }
            onEvent(.failed)
        }
    }
}
