import Foundation
import SwiftUI

/// PlayBox+ 后台接入（admin.cxdbks.cc.cd，服务端
/// `server/admin/admin.py`）：
///  - 启动拉 `/api/config`，把后台启用的视频源热更新
///    合并进 `VideoSourceStore`（后台是它下发那批源的
///    真相来源：改名/改地址/改类型/排序即时生效，后台
///    禁用或删除的源本地同步移除；用户自加源与未被后台
///    接管的预置源原样保留）。
///  - 启动拉 `/api/announcements`，未读公告在
///    ContentView 顶部横幅展示，点「知道了」记已读，
///    同一条不再重复弹（内容改过则重新弹）。
///  - 反馈同时提交 `/api/feedback`（与 TG 中转双通道，
///    任一成功即成功，见 FeedbackView）。
/// 全部失败静默（只记日志），不阻塞启动、不弹窗报错：
/// 后台不可达时 App 照常使用本地源。

struct AdminAnnouncement: Identifiable, Equatable,
                          Decodable, Sendable {
    let id: String
    let title: String
    let content: String
    let enabled: Bool?

    init(id: String, title: String, content: String,
         enabled: Bool? = true) {
        self.id = id.isEmpty
            ? "ann-\(Self.stableHash(title + "\n" + content))"
            : id
        self.title = title
        self.content = content
        self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, content, enabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawID = try c.decodeIfPresent(
            FlexibleString.self, forKey: .id)?.value ?? ""
        let title = try c.decodeIfPresent(
            String.self, forKey: .title) ?? ""
        let content = try c.decodeIfPresent(
            String.self, forKey: .content) ?? ""
        let enabled = try c.decodeIfPresent(
            FlexibleBool.self, forKey: .enabled)?.value
        self.init(id: rawID, title: title,
                  content: content, enabled: enabled)
    }

    /// 已读键带内容指纹：后台改了同一条公告的内容，
    /// 指纹变了，会重新展示一次。
    var readKey: String {
        "\(id)#\(Self.stableHash(title + "\n" + content))"
    }

    /// FNV-1a，稳定跨启动（不用 Swift 的随机化 hash）。
    static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}

/// `/api/config` 里一条源（服务端字段：
/// id/name/type/url/note/sort/enabled；接口只返回
/// enabled 的，已按 sort 排好）。
struct AdminRemoteSource: Equatable, Decodable, Sendable {
    var id: String
    var name: String
    var type: String
    var url: String
    var note: String
    var sort: Int
    var enabled: Bool
    /// 备用域名列表（javdb 等多域名源）：后台热推，
    /// App 轮换时读取，免发包换域名。
    var mirrors: [String]

    private enum CodingKeys: String, CodingKey {
        case id, name, type, url, note, sort, enabled
        case mirrors
    }

    init(id: String, name: String, type: String,
         url: String, note: String, sort: Int = 0,
         enabled: Bool = true,
         mirrors: [String] = []) {
        self.id = id
        self.name = name
        self.type = type
        self.url = url
        self.note = note
        self.sort = sort
        self.enabled = enabled
        self.mirrors = mirrors
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(
            FlexibleString.self, forKey: .id)?.value ?? ""
        name = try c.decodeIfPresent(
            String.self, forKey: .name) ?? ""
        type = try c.decodeIfPresent(
            String.self, forKey: .type) ?? ""
        url = try c.decodeIfPresent(
            String.self, forKey: .url) ?? ""
        note = try c.decodeIfPresent(
            String.self, forKey: .note) ?? ""
        sort = try c.decodeIfPresent(
            FlexibleInt.self, forKey: .sort)?.value ?? 0
        enabled = try c.decodeIfPresent(
            FlexibleBool.self, forKey: .enabled)?.value ?? true
        mirrors = try c.decodeIfPresent(
            [String].self, forKey: .mirrors) ?? []
    }
}

private struct AdminConfigResponse: Decodable {
    var ok: Bool
    var sources: [AdminRemoteSource]
    var updated: Int?
}

private struct AdminAnnouncementsResponse: Decodable {
    var ok: Bool
    var announcements: [AdminAnnouncement]
}

/// 后台表单里 sort/enabled/id 偶尔会被写成字符串，
/// 解码时宽容一点，别因为一条脏数据整批热更新失败。
private struct FlexibleString: Decodable {
    var value: String
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) {
            value = s
        } else if let i = try? c.decode(Int.self) {
            value = String(i)
        } else {
            value = ""
        }
    }
}

private struct FlexibleInt: Decodable {
    var value: Int
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int.self) {
            value = i
        } else if let s = try? c.decode(String.self) {
            value = Int(s.trimmingCharacters(
                in: .whitespaces)) ?? 0
        } else {
            value = 0
        }
    }
}

private struct FlexibleBool: Decodable {
    var value: Bool
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) {
            value = b
        } else if let i = try? c.decode(Int.self) {
            value = i != 0
        } else if let s = try? c.decode(String.self) {
            value = ["true", "1", "on", "yes"]
                .contains(s.lowercased())
        } else {
            value = false
        }
    }
}

@MainActor
final class AdminBackend: ObservableObject {
    static let shared = AdminBackend()

    static let baseURLString = "https://admin.cxdbks.cc.cd"

    /// 未读公告（ContentView 顶部横幅逐条展示）。
    @Published private(set) var pendingAnnouncements:
        [AdminAnnouncement] = []

    private var started = false
    private let defaults = UserDefaults.standard
    private static let sourceMapKey = "pb-admin-source-map-v1"
    private static let configUpdatedKey =
        "pb-admin-config-updated-v1"
    private static let announcementReadKey =
        "pb-admin-announcement-read-v1"

    private init() {}

    /// UI 测试不打后台：公告横幅/源热更新会破坏
    /// 模拟器自测的确定性（mock 源同理不合并）。
    nonisolated static var isUITest: Bool {
        ProcessInfo.processInfo.arguments.contains {
            $0.hasPrefix("--uitest")
        }
    }

    /// 启动时调一次（PlayBoxPlusApp.onAppear）：
    /// 配置与公告并行拉，互不阻塞。
    func start() {
        guard !started, !Self.isUITest else { return }
        started = true
        Task { await refresh() }
    }

    func refresh() async {
        async let config: AdminConfigResponse? =
            fetch(path: "/api/config")
        async let announcements: AdminAnnouncementsResponse? =
            fetch(path: "/api/announcements")
        let (configResult, announcementResult) =
            await (config, announcements)
        if let configResult, configResult.ok {
            applyConfig(configResult)
        }
        if let announcementResult, announcementResult.ok {
            applyAnnouncements(announcementResult.announcements)
        }
    }

    private func fetch<T: Decodable>(path: String) async -> T? {
        guard let url = URL(
            string: Self.baseURLString + path) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json",
                         forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared
                .data(for: request)
            let code = (response as? HTTPURLResponse)?
                .statusCode ?? 0
            guard code == 200 else {
                AppLog.log("admin \(path) HTTP \(code)",
                           category: "admin", level: .warning)
                return nil
            }
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            AppLog.log("admin \(path) failed: "
                       + error.localizedDescription,
                       category: "admin", level: .warning)
            return nil
        }
    }

    // MARK: - 源配置热更新

    private func applyConfig(_ config: AdminConfigResponse) {
        guard !VideoSourceStore.isMock else { return }
        let store = VideoSourceStore.shared
        let mapping = defaults.dictionary(
            forKey: Self.sourceMapKey) as? [String: String] ?? [:]
        let result = Self.merge(
            existing: store.sources,
            remote: config.sources,
            mapping: mapping,
            deletedKeys: VideoSourceStore
                .deletedSourceKeys())
        if store.sources != result.sources {
            store.sources = result.sources
        }
        // 当前选中的源被后台下线移除：清选中，
        // currentSource 自动落到第一个可用源。
        if let selected = store.selectedID,
           !result.sources.contains(where: { $0.id == selected }) {
            store.selectedID = nil
        }
        // JavDB 备用域名热推：存本地供轮换读取。
        if let javdb = config.sources.first(where: {
            Self.normalizedKind($0.type) == "javdb"
                && !$0.mirrors.isEmpty
        }) {
            JavDBClient.remoteHosts = javdb.mirrors
        }
        defaults.set(result.mapping, forKey: Self.sourceMapKey)
        if let updated = config.updated {
            defaults.set(updated, forKey: Self.configUpdatedKey)
        }
        AppLog.log("admin config applied: "
                   + "\(config.sources.count) remote source(s)",
                   category: "admin")
    }

    /// 纯合并（可单测）：后台源排最前（按 sort），
    /// 其余本地源保持原序跟在后面。
    /// - 认领顺序：上次映射的本地 UUID → 地址完全相同
    ///   的现有源 → 同名预置源（后台改预置源地址/类型
    ///   就靠这条接管）。认领后 id 不变，选中状态、
    ///   收藏里的 sourceID 都不受影响。
    /// - 上次由后台下发、这次不在配置里的源移除
    ///   （后台禁用/删除即下线）。
    /// - 本地开关状态保留：用户在源管理关掉的源，
    ///   热更新不强行打开（地址从空变有、或 token
    ///   类已配置时才自动启用）。
    /// - 用户删掉的源（墓碑）不重建：以前删除后台
    ///   管理的源只活到下次启动，合并时 candidate
    ///   为 nil 就新建回来（2026-12-30「清掉又
    ///   回来」）。墓碑命中直接跳过该远程源，且
    ///   不写入 mapping，后台下线/用户手动重加
    ///   （清墓碑）后才可能再出现。
    nonisolated static func merge(
        existing: [VideoSource],
        remote: [AdminRemoteSource],
        mapping: [String: String],
        deletedKeys: Set<String> = []
    ) -> (sources: [VideoSource], mapping: [String: String]) {
        let ordered = remote.enumerated()
            .sorted { lhs, rhs in
                lhs.element.sort != rhs.element.sort
                    ? lhs.element.sort < rhs.element.sort
                    : lhs.offset < rhs.offset
            }
            .map(\.element)

        var managed: [VideoSource] = []
        var newMapping: [String: String] = [:]
        var claimed: Set<UUID> = []
        var seenKeys: Set<String> = []

        for item in ordered {
            let name = item.name.trimmingCharacters(
                in: .whitespacesAndNewlines)
            let apiBase = item.url.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard item.enabled, !name.isEmpty,
                  isValidSourceURL(apiBase) else { continue }
            let key = item.id.isEmpty
                ? "\(name)|\(apiBase)" : item.id
            guard seenKeys.insert(key).inserted else { continue }
            let kind = normalizedKind(item.type)
            if VideoSourceStore.isTombstoned(
                name: name, apiBase: apiBase,
                kind: kind, remoteID: item.id,
                deletedKeys: deletedKeys) {
                continue
            }

            let candidate = mapping[key]
                .flatMap(UUID.init(uuidString:))
                .flatMap { id in
                    existing.first {
                        $0.id == id && !claimed.contains($0.id)
                    }
                }
                ?? existing.first {
                    !claimed.contains($0.id)
                        && !$0.apiBase.isEmpty
                        && $0.apiBase == apiBase
                }
                ?? existing.first {
                    !claimed.contains($0.id) && $0.preset
                        && $0.name.lowercased()
                            == name.lowercased()
                }

            let source: VideoSource
            if var updated = candidate {
                let wasUnconfigured = updated.apiBase.isEmpty
                updated.name = name
                updated.apiBase = apiBase
                updated.kind = kind
                if !item.note.isEmpty {
                    updated.note = item.note
                }
                if VideoSourceStore.isTokenKind(kind) {
                    // 后台推了接口域名的 ONE/TXVlog
                    // 直接启用可选（用户反馈选不了）；
                    // 没填 token 时加载会明确提示，
                    // 不再强制禁用。选中状态不被抢占：
                    // currentSource 仍优先 selectedID。
                    updated.enabled = true
                } else if wasUnconfigured {
                    updated.enabled = true
                }
                source = updated
            } else {
                var created = VideoSource(
                    name: name, apiBase: apiBase,
                    enabled: true, preset: true,
                    kind: kind, note: item.note)
                if VideoSourceStore.isTokenKind(kind) {
                    created.enabled = true
                }
                source = created
            }
            claimed.insert(source.id)
            managed.append(source)
            newMapping[key] = source.id.uuidString
        }

        let managedIDs = Set(managed.map(\.id))
        let previouslyManagedIDs = Set(
            mapping.values.compactMap(UUID.init(uuidString:)))
        let rest = existing.filter {
            !managedIDs.contains($0.id)
                && !previouslyManagedIDs.contains($0.id)
        }
        return (managed + rest, newMapping)
    }

    nonisolated static func normalizedKind(
        _ raw: String) -> String {
        switch raw.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased() {
        case "", "maccms", "cms", "采集", "采集源":
            return "maccms"
        case "html", "网页":
            return "html"
        case "huangguo", "黄果":
            return "huangguo"
        case "jable":
            return "jable"
        case "japonx":
            return "japonx"
        case "ltx", "jasna-ltx", "jasnaltx":
            return "ltx"
        case "javdb":
            return "javdb"
        case "one":
            return "one"
        case "txapi", "txvlog":
            return "txapi"
        case "private":
            return "private"
        default:
            // 后台填了 App 不认识的类型：按采集接口
            // 处理，好过生成一个永远打不开的源。
            return "maccms"
        }
    }

    nonisolated static func isValidSourceURL(
        _ raw: String) -> Bool {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return false }
        return true
    }

    // MARK: - 公告

    private func applyAnnouncements(
        _ announcements: [AdminAnnouncement]) {
        let readKeys = Set(defaults.stringArray(
            forKey: Self.announcementReadKey) ?? [])
        pendingAnnouncements = announcements.filter {
            $0.enabled != false
                && (!$0.title.isEmpty || !$0.content.isEmpty)
                && !readKeys.contains($0.readKey)
        }
    }

    func markAnnouncementRead(_ announcement: AdminAnnouncement) {
        var readKeys = defaults.stringArray(
            forKey: Self.announcementReadKey) ?? []
        if !readKeys.contains(announcement.readKey) {
            readKeys.append(announcement.readKey)
        }
        // 只留最近 200 条已读记录，防无限膨胀。
        defaults.set(Array(readKeys.suffix(200)),
                     forKey: Self.announcementReadKey)
        pendingAnnouncements.removeAll {
            $0.readKey == announcement.readKey
        }
    }

    // MARK: - 反馈提交后台

    enum FeedbackError: LocalizedError {
        case rejected(String)
        case network(String)

        var errorDescription: String? {
            switch self {
            case .rejected(let message):
                return "后台拒绝：\(message)"
            case .network(let message):
                return "后台发送失败：\(message)"
            }
        }
    }

    /// POST /api/feedback（multipart：text/category
    /// 字段 + photo/log 文件，与 TG 中转同格式）。
    /// 服务端上限：图片 5MB、日志 1MB；超限的图片
    /// 这条通道就不带（TG 通道仍带原图），日志截尾。
    static func submitFeedback(
        text: String, photoJPEG: Data?,
        logText: Data?, category: String) async throws {
        guard let url = URL(
            string: baseURLString + "/api/feedback")
        else { throw FeedbackError.network("地址无效") }
        let photo = photoJPEG.flatMap {
            $0.count <= 5 * 1024 * 1024 ? $0 : nil
        }
        let log = logText.map { Data($0.suffix(1024 * 1024)) }
        let boundary = "PlayBoxFeedback-\(UUID().uuidString)"
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type")
        request.httpBody = TelegramFeedback.multipartBody(
            boundary: boundary,
            fields: [("text", text),
                     ("category", category)],
            photo: photo, log: log)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared
                .data(for: request)
        } catch {
            throw FeedbackError.network(
                error.localizedDescription)
        }
        struct Reply: Decodable {
            let ok: Bool
            let error: String?
        }
        let reply = try? JSONDecoder().decode(
            Reply.self, from: data)
        if reply?.ok == true { return }
        if let message = reply?.error {
            throw FeedbackError.rejected(message)
        }
        let code = (response as? HTTPURLResponse)?
            .statusCode ?? 0
        throw FeedbackError.network("后台返回 \(code)")
    }
}

/// 未读公告横幅（ContentView 顶部 overlay）：
/// 逐条展示，「知道了」/关闭记已读后展示下一条。
struct AdminAnnouncementBanner: View {
    let announcement: AdminAnnouncement
    let remainingCount: Int
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "megaphone.fill")
                    .foregroundStyle(PBTheme.accent)
                    .frame(width: 30, height: 30)
                    .background(PBTheme.accent.opacity(0.16),
                                in: Circle())
                Text(announcement.title.isEmpty
                     ? "公告" : announcement.title)
                    .font(.headline)
                    .frame(maxWidth: .infinity,
                           alignment: .leading)
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier(
                    "admin-announcement-close")
                .accessibilityLabel("关闭公告")
            }
            if !announcement.content.isEmpty {
                Text(announcement.content)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(8)
                    .fixedSize(horizontal: false,
                               vertical: true)
            }
            HStack {
                if remainingCount > 1 {
                    Text("还有 \(remainingCount - 1) 条公告")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("知道了") { onDismiss() }
                    .buttonStyle(.pbProminent())
                    .accessibilityIdentifier(
                        "admin-announcement-dismiss")
            }
        }
        .padding(14)
        .frame(maxWidth: 560, alignment: .leading)
        .pbGlassSurface(cornerRadius: 20)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("admin-announcement")
    }
}
