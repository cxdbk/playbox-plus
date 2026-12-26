import Foundation
import SwiftUI
import CommonCrypto

/// Danmaku (v1.8.67): built-in public sources + custom
/// sources, all editable/deletable; auto-detects the
/// playing title/episode and mounts matching danmaku.
///
/// Built-ins:
///  - B站直连: WBI-signed search (media_ft/media_bangumi/
///    video) -> cid -> comment XML. No key needed.
///  - FongMi 弹幕搜索: template URL with {name}/{episode}
///    (also read from imported TVBox config `danmaku`).
///  - 弹弹play兼容: danmu_api / dandanplay-style base URL
///    (search/episodes -> comment). User fills own
///    instance address; no third-party token is baked in.
struct DanmakuSource: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    /// bilibili / fongmi / dandan
    var kind: String
    var url: String = ""
    var enabled: Bool = true
    var builtin: Bool = false
}

struct DanmakuComment: Equatable {
    var time: Double
    var mode: Int          // 1 scroll, 4 bottom, 5 top
    var color: UInt32
    var text: String
}

@MainActor
final class DanmakuStore: ObservableObject {
    static let shared = DanmakuStore()
    private static let key = "pb-danmaku-sources-v1"

    @Published var sources: [DanmakuSource] {
        didSet { persist() }
    }
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(
                enabled, forKey: "pb-danmaku-enabled")
        }
    }
    @Published var fontSize: Double {
        didSet {
            UserDefaults.standard.set(
                fontSize, forKey: "pb-danmaku-size")
        }
    }
    @Published var opacity: Double {
        didSet {
            UserDefaults.standard.set(
                opacity, forKey: "pb-danmaku-opacity")
        }
    }
    @Published var speed: Double {
        didSet {
            UserDefaults.standard.set(
                speed, forKey: "pb-danmaku-speed")
        }
    }
    @Published private(set) var comments: [DanmakuComment] = []
    @Published private(set) var loadedName: String?
    private var owner: String?

    static let builtins: [DanmakuSource] = [
        DanmakuSource(name: "B站直连", kind: "bilibili",
                      enabled: true, builtin: true),
        DanmakuSource(name: "FongMi弹幕搜索", kind: "fongmi",
                      enabled: true, builtin: true),
        DanmakuSource(name: "弹弹play兼容", kind: "dandan",
                      enabled: true, builtin: true),
    ]

    private init() {
        let defaults = UserDefaults.standard
        enabled = defaults.object(
            forKey: "pb-danmaku-enabled") as? Bool ?? true
        fontSize = defaults.object(
            forKey: "pb-danmaku-size") as? Double ?? 17
        opacity = defaults.object(
            forKey: "pb-danmaku-opacity") as? Double ?? 0.9
        speed = defaults.object(
            forKey: "pb-danmaku-speed") as? Double ?? 1
        if let data = defaults.data(forKey: Self.key),
           let decoded = try? JSONDecoder()
               .decode([DanmakuSource].self, from: data) {
            sources = decoded
        } else {
            sources = Self.builtins
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(sources) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    func add(name: String, kind: String, url: String) {
        sources.append(DanmakuSource(
            name: name.isEmpty ? "自定义弹幕源" : name,
            kind: kind, url: url))
    }

    /// Imported TVBox config top-level `danmaku` template
    /// becomes a custom FongMi source (deduped by URL).
    func registerConfigTemplate(_ template: String) {
        guard !template.isEmpty,
              !sources.contains(where: {
                  $0.url == template
              }) else { return }
        sources.insert(DanmakuSource(
            name: "配置弹幕源", kind: "fongmi",
            url: template), at: 0)
    }

    func clear(owner: String? = nil) {
        if let owner, self.owner != owner { return }
        comments = []
        loadedName = nil
        self.owner = nil
    }

    /// Auto-detect + mount for the playing video. Tries
    /// enabled sources in order; first hit wins. Silent
    /// on failure (playback never blocks on danmaku).
    func autoMount(videoTitle: String) async -> String? {
        guard enabled else { return nil }
        let (name, episode) = Self.splitTitle(videoTitle)
        guard name.count >= 2 else { return nil }
        for source in sources where source.enabled {
            if Task.isCancelled { return nil }
            do {
                let found = try await DanmakuClient.fetch(
                    source: source, name: name,
                    episode: episode)
                if !found.isEmpty {
                    comments = found.sorted {
                        $0.time < $1.time
                    }
                    loadedName = source.name
                    owner = videoTitle
                    return source.name
                }
            } catch {
                continue
            }
        }
        return nil
    }

    /// "庆余年 第3集" -> ("庆余年", 3); "片名 S01E03" too.
    nonisolated static func splitTitle(
        _ title: String) -> (String, Int) {
        var name = title
        var episode = 1
        let patterns = [
            "第\\s*(\\d+)\\s*[集话期]",
            "[Ss]\\d+[Ee](\\d+)",
            "\\b[Ee][Pp]?(\\d+)\\b",
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(
                pattern: pattern),
               let match = regex.firstMatch(
                   in: title,
                   range: NSRange(title.startIndex...,
                                  in: title)),
               let range = Range(match.range(at: 1),
                                 in: title),
               let number = Int(title[range]) {
                episode = number
                if let full = Range(match.range, in: title) {
                    name = String(title[..<full.lowerBound])
                }
                break
            }
        }
        name = name.trimmingCharacters(
            in: CharacterSet(charactersIn: " -_·:："))
        return (name.isEmpty ? title : name, episode)
    }
}

enum DanmakuClient {
    static let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 "
        + "like Mac OS X) AppleWebKit/605.1.15"

    static func fetch(source: DanmakuSource, name: String,
                      episode: Int) async throws
        -> [DanmakuComment] {
        switch source.kind {
        case "bilibili":
            return try await fetchBilibili(
                name: name, episode: episode)
        case "fongmi":
            return try await fetchFongmi(
                template: source.url, name: name,
                episode: episode)
        case "dandan":
            return try await fetchDandan(
                base: source.url, name: name,
                episode: episode)
        default:
            return []
        }
    }

    private static func get(_ url: URL,
                            referer: String? = nil) async throws
        -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(ua, forHTTPHeaderField: "User-Agent")
        if let referer {
            request.setValue(referer,
                             forHTTPHeaderField: "Referer")
        }
        let (data, response) = try await URLSession.shared
            .data(for: request)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw NSError(
                domain: "Danmaku", code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey:
                           "HTTP \(http.statusCode)"])
        }
        return data
    }

    private static func json(_ data: Data) -> Any? {
        try? JSONSerialization.jsonObject(with: data)
    }

    // MARK: FongMi template

    private static func fetchFongmi(
        template: String, name: String,
        episode: Int) async throws -> [DanmakuComment] {
        let trimmed = template.trimmingCharacters(
            in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }
        let encodedName = name.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? name
        let urlText: String
        if trimmed.contains("{name}") {
            urlText = trimmed
                .replacingOccurrences(of: "{name}",
                                      with: encodedName)
                .replacingOccurrences(
                    of: "{episode}",
                    with: "\(episode)")
        } else {
            let separator = trimmed.contains("?") ? "&" : "?"
            urlText = trimmed + separator
                + "name=\(encodedName)&episode=\(episode)"
        }
        guard let url = URL(string: urlText) else { return [] }
        let data = try await get(url)
        // [{name,url}] -> fetch first danmaku file.
        if let list = json(data) as? [[String: Any]],
           let first = list.first,
           let fileURL = (first["url"] as? String)
               .flatMap(URL.init(string:)) {
            return parse(try await get(fileURL))
        }
        return parse(data)
    }

    // MARK: dandanplay-compatible

    private static func fetchDandan(
        base: String, name: String,
        episode: Int) async throws -> [DanmakuComment] {
        var root = base.trimmingCharacters(in: .whitespaces)
        while root.hasSuffix("/") { root.removeLast() }
        guard !root.isEmpty else { return [] }
        let encoded = name.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? name
        guard let searchURL = URL(
            string: "\(root)/api/v2/search/episodes"
                + "?anime=\(encoded)&episode=\(episode)")
        else { return [] }
        let searchData = try await get(searchURL)
        guard let dict = json(searchData) as? [String: Any],
              let animes = dict["animes"]
                  as? [[String: Any]] else { return [] }
        for anime in animes {
            guard let episodes = anime["episodes"]
                    as? [[String: Any]],
                  let first = episodes.first,
                  let episodeID = first["episodeId"] as? Int,
                  let commentURL = URL(
                      string: "\(root)/api/v2/comment/"
                          + "\(episodeID)?format=json")
            else { continue }
            let comments = parse(try await get(commentURL))
            if !comments.isEmpty { return comments }
        }
        return []
    }

    // MARK: Bilibili direct

    private static func fetchBilibili(
        name: String, episode: Int) async throws
        -> [DanmakuComment] {
        // Seed buvid cookie, then WBI keys.
        _ = try? await get(URL(string:
            "https://www.bilibili.com/")!)
        let navData = try await get(URL(string:
            "https://api.bilibili.com/x/web-interface/nav")!,
            referer: "https://www.bilibili.com/")
        guard let nav = json(navData) as? [String: Any],
              let data = nav["data"] as? [String: Any],
              let wbi = data["wbi_img"] as? [String: Any],
              let img = wbi["img_url"] as? String,
              let sub = wbi["sub_url"] as? String
        else { return [] }
        let mixin = mixinKey(
            img: fileStem(img), sub: fileStem(sub))

        for type in ["media_ft", "media_bangumi", "video"] {
            let params: [String: String] = [
                "search_type": type,
                "keyword": name,
                "page": "1",
            ]
            let signed = wbiSign(params, mixin: mixin)
            guard let url = URL(string:
                "https://api.bilibili.com/x/web-interface/"
                    + "wbi/search/type?" + signed)
            else { continue }
            guard let resultData = try? await get(
                url, referer: "https://search.bilibili.com/"),
                  let root = json(resultData)
                      as? [String: Any],
                  (root["code"] as? Int) == 0,
                  let payload = root["data"]
                      as? [String: Any],
                  let items = payload["result"]
                      as? [[String: Any]],
                  !items.isEmpty
            else { continue }
            for item in items.prefix(3) {
                if let cid = try await cid(
                    for: item, type: type, episode: episode),
                   let comments = try? await bilibiliComments(
                       cid: cid), !comments.isEmpty {
                    return comments
                }
            }
        }
        return []
    }

    private static func cid(for item: [String: Any],
                            type: String,
                            episode: Int) async throws
        -> Int? {
        if type == "video" {
            guard let bvid = item["bvid"] as? String,
                  let url = URL(string:
                    "https://api.bilibili.com/x/player/"
                        + "pagelist?bvid=\(bvid)"),
                  let data = try? await get(
                      url,
                      referer: "https://www.bilibili.com/"),
                  let root = json(data) as? [String: Any],
                  let pages = root["data"]
                      as? [[String: Any]],
                  let first = pages.first
            else { return nil }
            return first["cid"] as? Int
        }
        // media_ft / media_bangumi: season -> episodes.
        guard let seasonID = item["season_id"] as? Int,
              let url = URL(string:
                "https://api.bilibili.com/pgc/view/web/"
                    + "season?season_id=\(seasonID)"),
              let data = try? await get(
                  url, referer: "https://www.bilibili.com/"),
              let root = json(data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let episodes = result["episodes"]
                  as? [[String: Any]], !episodes.isEmpty
        else { return nil }
        let index = min(max(episode - 1, 0),
                        episodes.count - 1)
        return episodes[index]["cid"] as? Int
    }

    private static func bilibiliComments(cid: Int) async throws
        -> [DanmakuComment] {
        let url = URL(string:
            "https://comment.bilibili.com/\(cid).xml")!
        return parse(try await get(
            url, referer: "https://www.bilibili.com/"))
    }

    private static func fileStem(_ url: String) -> String {
        let name = (url as NSString).lastPathComponent
        return (name as NSString).deletingPathExtension
    }

    private static func mixinKey(img: String,
                                 sub: String) -> String {
        let table = [
            46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31,
            58, 3, 45, 35, 27, 43, 5, 49, 33, 9, 42, 19,
            29, 28, 14, 39, 12, 38, 41, 13, 37, 48, 7, 16,
            24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
            22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36,
            20, 34, 44, 52,
        ]
        let raw = Array(img + sub)
        return String(table.compactMap {
            $0 < raw.count ? raw[$0] : nil
        }.prefix(32))
    }

    private static func wbiSign(_ params: [String: String],
                                mixin: String) -> String {
        var all = params
        all["wts"] = "\(Int(Date().timeIntervalSince1970))"
        let query = all.keys.sorted().map { key in
            let value = (all[key] ?? "")
                .filter { !"!'()*".contains($0) }
            let encoded = value.addingPercentEncoding(
                withAllowedCharacters:
                    .alphanumerics.union(
                        CharacterSet(charactersIn: "-_.~")))
                ?? value
            return "\(key)=\(encoded)"
        }.joined(separator: "&")
        return query + "&w_rid=" + md5Hex(query + mixin)
    }

    static func md5Hex(_ text: String) -> String {
        var digest = [UInt8](
            repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        let bytes = Array(text.utf8)
        CC_MD5(bytes, CC_LONG(bytes.count), &digest)
        return digest.map { String(format: "%02x", $0) }
            .joined()
    }

    // MARK: Parsing (B站 XML / dandan JSON)

    static func parse(_ data: Data) -> [DanmakuComment] {
        if let dict = json(data) as? [String: Any],
           let list = dict["comments"] as? [[String: Any]] {
            return list.compactMap { item in
                guard let p = item["p"] as? String,
                      let text = item["m"] as? String
                else { return nil }
                return comment(p: p, text: text)
            }
        }
        let text = String(data: data, encoding: .utf8) ?? ""
        var comments: [DanmakuComment] = []
        let pattern = "<d p=\"([^\"]+)\">([^<]*)</d>"
        guard let regex = try? NSRegularExpression(
            pattern: pattern) else { return [] }
        let ns = text as NSString
        for match in regex.matches(
            in: text, range: NSRange(location: 0,
                                     length: ns.length)) {
            let p = ns.substring(with: match.range(at: 1))
            let body = ns.substring(with: match.range(at: 2))
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
            if let parsed = comment(p: p, text: body) {
                comments.append(parsed)
            }
        }
        return comments
    }

    private static func comment(p: String, text: String)
        -> DanmakuComment? {
        let fields = p.split(separator: ",")
        guard fields.count >= 3,
              let time = Double(fields[0]),
              let mode = Int(fields[1]) else { return nil }
        // 4 fields: time,mode,color,uid (dandan);
        // 8 fields: time,mode,size,color,... (B站).
        let colorField = fields.count >= 8
            ? fields[3] : fields[2]
        let color = UInt32(colorField) ?? 0xFFFFFF
        let clean = text.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return DanmakuComment(
            time: time,
            mode: [1, 4, 5].contains(mode) ? mode : 1,
            color: color, text: clean)
    }
}

/// Scrolling danmaku overlay for every kernel.
struct DanmakuOverlay: View {
    var currentTime: Double
    @ObservedObject private var store = DanmakuStore.shared

    var body: some View {
        GeometryReader { geo in
            if store.enabled, !store.comments.isEmpty {
                let lanes = 8
                let laneHeight = store.fontSize + 8
                ForEach(active.indices, id: \.self) { index in
                    let item = active[index]
                    Text(item.text)
                        .font(.system(
                            size: store.fontSize,
                            weight: .semibold))
                        .foregroundStyle(Color(
                            red: Double((item.color >> 16)
                                        & 0xFF) / 255,
                            green: Double((item.color >> 8)
                                          & 0xFF) / 255,
                            blue: Double(item.color & 0xFF)
                                / 255))
                        .shadow(color: .black.opacity(0.8),
                                radius: 1, x: 1, y: 1)
                        .lineLimit(1)
                        .fixedSize()
                        .opacity(store.opacity)
                        .position(
                            x: xPosition(item,
                                         width: geo.size.width),
                            y: yPosition(item, lanes: lanes,
                                         laneHeight: laneHeight,
                                         height: geo.size.height))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var active: [DanmakuComment] {
        store.comments.filter {
            $0.time <= currentTime
                && currentTime - $0.time < 14
        }.suffix(120).map { $0 }
    }

    private func xPosition(_ item: DanmakuComment,
                           width: CGFloat) -> CGFloat {
        if item.mode != 1 { return width / 2 }
        let travel = width + 320
        let duration = 11 / max(store.speed, 0.2)
        let progress = (currentTime - item.time) / duration
        return width + 160 - travel * CGFloat(progress)
    }

    private func yPosition(_ item: DanmakuComment,
                           lanes: Int, laneHeight: Double,
                           height: CGFloat) -> CGFloat {
        let lane = abs(item.text.hashValue) % lanes
        if item.mode == 4 {
            return height - laneHeight * Double(lane + 1) - 90
        }
        return laneHeight * Double(lane) + 56
    }
}

/// Danmaku settings + source management (built-ins are
/// editable/deletable like custom sources).
struct DanmakuSheetView: View {
    var videoTitle: String
    @ObservedObject private var store = DanmakuStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""
    @State private var newKind = "fongmi"
    @State private var newURL = ""
    @State private var message: String?
    @State private var searching = false

    var body: some View {
        NavigationStack {
            List {
                Section("弹幕") {
                    Toggle("显示弹幕", isOn: $store.enabled)
                        .accessibilityIdentifier(
                            "danmaku-enabled")
                    if let name = store.loadedName {
                        Label("已挂载：\(name)（\(store.comments.count) 条）",
                              systemImage: "text.bubble.fill")
                            .accessibilityIdentifier(
                                "danmaku-loaded")
                        Button(role: .destructive) {
                            store.clear()
                        } label: {
                            Label("移除弹幕", systemImage: "trash")
                        }
                    } else {
                        Text("未挂载（播放时自动检测片源挂载）")
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        rematch()
                    } label: {
                        if searching {
                            HStack {
                                ProgressView()
                                Text("匹配中…")
                            }
                        } else {
                            Label("重新匹配当前视频",
                                  systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(searching)
                    .accessibilityIdentifier("danmaku-rematch")
                    if let message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Section("显示") {
                    HStack {
                        Text("字号 \(Int(store.fontSize))")
                        Slider(value: $store.fontSize,
                               in: 12...28, step: 1)
                    }
                    HStack {
                        Text("不透明度 \(Int(store.opacity * 100))%")
                        Slider(value: $store.opacity,
                               in: 0.2...1, step: 0.05)
                    }
                    HStack {
                        Text(String(format: "速度 %.1fx",
                                    store.speed))
                        Slider(value: $store.speed,
                               in: 0.5...2, step: 0.1)
                    }
                }
                Section {
                    ForEach($store.sources) { $source in
                        VStack(alignment: .leading,
                               spacing: 6) {
                            HStack {
                                TextField("源名称",
                                          text: $source.name)
                                    .font(.headline)
                                if source.builtin {
                                    Text("内置")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            Color.accentColor
                                                .opacity(0.18),
                                            in: Capsule())
                                }
                                Spacer()
                                Toggle("", isOn: $source.enabled)
                                    .labelsHidden()
                            }
                            Picker("类型", selection: $source.kind) {
                                Text("B站直连").tag("bilibili")
                                Text("FongMi搜索").tag("fongmi")
                                Text("弹弹play兼容").tag("dandan")
                            }
                            .pickerStyle(.segmented)
                            if source.kind != "bilibili" {
                                TextField(
                                    source.kind == "fongmi"
                                        ? "搜索模板，如 https://example.com/search?name={name}&episode={episode}"
                                        : "接口地址，如 https://example.com",
                                    text: $source.url)
                                    .font(.caption)
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(
                                        .never)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .onMove { store.sources.move(
                        fromOffsets: $0, toOffset: $1) }
                    .onDelete { store.sources.remove(
                        atOffsets: $0) }
                } header: {
                    Text("弹幕源（共 \(store.sources.count) 个，内置也可编辑/删除）")
                } footer: {
                    Text("自动挂载按顺序尝试启用的源。FongMi 模板支持 {name}/{episode} 占位符；导入 TVBox 配置带 danmaku 字段时会自动加入。")
                }
                Section("自定义添加") {
                    TextField("源名称", text: $newName)
                    Picker("类型", selection: $newKind) {
                        Text("B站直连").tag("bilibili")
                        Text("FongMi搜索").tag("fongmi")
                        Text("弹弹play兼容").tag("dandan")
                    }
                    .pickerStyle(.segmented)
                    if newKind != "bilibili" {
                        TextField("接口地址/模板", text: $newURL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    Button {
                        store.add(name: newName,
                                  kind: newKind, url: newURL)
                        newName = ""
                        newURL = ""
                        message = "已添加弹幕源"
                    } label: {
                        Label("添加弹幕源",
                              systemImage: "plus.circle")
                    }
                    .accessibilityIdentifier("danmaku-add")
                }
            }
            .navigationTitle("弹幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    EditButton()
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .accessibilityIdentifier("danmaku-done")
                }
            }
        }
    }

    private func rematch() {
        searching = true
        message = nil
        Task {
            store.clear()
            if let name = await store.autoMount(
                videoTitle: videoTitle) {
                message = "已挂载：\(name)"
            } else {
                message = "没匹配到弹幕（源未配置或无结果）"
            }
            searching = false
        }
    }
}
