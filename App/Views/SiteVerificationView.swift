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

    /// JavDB opens its effective domain (custom domain
    /// from 源管理 first, else the source address) so
    /// verification happens on the domain requests
    /// actually use; cookies are saved per that host.
    private var baseURL: URL? {
        source.kind == "javdb"
            ? JavDBClient.effectiveBaseURL(source: source)
            : SourceClients.baseURL(source.apiBase)
    }

    private var host: String {
        baseURL?.host ?? ""
    }

    // Split out of body (CI #139): the inline
    // concatenation made the whole body expression
    // too complex for the type checker.
    private var headerMessage: String {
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
                if let url = baseURL {
                    SiteWebView(holder: holder, url: url)
                        .accessibilityIdentifier(
                            "site-verify-webview")
                } else {
                    Text("站点地址无效，先在源管理填域名。")
                        .foregroundStyle(.orange)
                        .padding()
                    Spacer()
                }
                actionRow
            }
            .pbToast($toast)
            .navigationTitle("\(source.name) 过验证")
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
                saved = SiteCookieStore.hasSaved(
                    host: host)
            }
        }
    }

    private var actionRow: some View {
        HStack(spacing: 10) {
            Button {
                saveCookies()
            } label: {
                Label(saved
                      ? "已保存，可重新保存"
                      : "保存验证 cookie",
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
                            if source.kind == "javdb" {
                                JavDBClient.workingHost =
                                    finalHost
                            }
                        } else if source.kind == "javdb" {
                            JavDBClient.workingHost = host
                        }
                        saved = true
                        PBHaptics.success()
                        toast = .ok(
                            "验证 cookie 已保存到钥匙串，"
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

private struct SiteWebView: UIViewRepresentable {
    let holder: WebViewHolder
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(
            frame: .zero, configuration: config)
        // Same UA as source requests: clearance cookies
        // are bound to the UA that earned them.
        webView.customUserAgent =
            SiteCookieStore.browserUA
        holder.webView = webView
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView,
                      context: Context) {}
}
