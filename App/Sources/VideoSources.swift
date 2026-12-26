import Foundation

/// v1.8.31 视频源聚合.
///
/// Reverse-engineering notes (~/workspace/playbox-reverse):
/// the original PlayBox ships ~9 source adapters (hongguo,
/// one, mrds, txvlog, insav, supjav, getav, perverzija, hddj),
/// each with its own crypto/signing/host-pool layer — their
/// endpoints are NOT confirmable from strings alone and most
/// rotate. Faking those endpoints would ship dead buttons, so
/// this build instead provides:
///  - preset source slots for those families, disabled until
///    the user fills in a working collection API address;
///  - full MacCMS （苹果CMS) collection-API compatibility
///    (`api.php/provide/vod/?ac=detail&wd=…`), the format the
///    vast majority of Chinese video-source APIs speak;
///  - aggregate search across enabled sources, detail with
///    episode lists, playback through the existing kernels,
///    and download-to-local for direct MP4/HLS links.
struct VideoSource: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    /// MacCMS collection API base, e.g.
    /// https://example.com/api.php/provide/vod/
    var apiBase: String
    var enabled: Bool = true
    /// True for the preset family slots (needs user config).
    var preset: Bool = false
}

struct SourceVideo: Identifiable, Equatable {
    var id: String { "\(sourceID)-\(vodID)" }
    var sourceID: UUID
    var sourceName: String
    var vodID: String
    var title: String
    var poster: String
    var remarks: String
    var year: String
    var area: String
    var typeName: String
    var intro: String
    /// Play lines: line name -> episodes.
    var lines: [PlayLine]
}

struct PlayLine: Identifiable, Equatable {
    var id: String { name }
    var name: String
    var episodes: [Episode]
}

struct Episode: Identifiable, Equatable {
    var id: String { url }
    var name: String
    var url: String
}

@MainActor
final class VideoSourceStore: ObservableObject {
    static let shared = VideoSourceStore()
    private static let key = "pb-video-sources-v1"

    @Published var sources: [VideoSource] {
        didSet { persist() }
    }

    static var isMock: Bool {
        ProcessInfo.processInfo.arguments
            .contains("--uitest-sources")
    }

    private init() {
        if Self.isMock {
            _sources = Published(initialValue: [
                VideoSource(name: "演示源",
                            apiBase: "mock://demo",
                            enabled: true),
            ])
            return
        }
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let decoded = try? JSONDecoder()
               .decode([VideoSource].self, from: data),
           !decoded.isEmpty {
            _sources = Published(initialValue: decoded)
        } else {
            _sources = Published(initialValue: Self.presets)
        }
    }

    /// Preset slots mirroring the original app's source
    /// families. Disabled with empty API until configured —
    /// an enabled-but-dead source is worse than an honest
    /// "待配置" slot.
    static let presets: [VideoSource] = [
        "红果短剧", "ONE", "MRDS", "TXVlog", "INSAV",
        "SupJav", "GetAV", "Perverzija", "HDDJ",
    ].map {
        VideoSource(name: $0, apiBase: "", enabled: false,
                    preset: true)
    }

    private func persist() {
        guard !Self.isMock,
              let data = try? JSONEncoder().encode(sources)
        else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }

    var activeSources: [VideoSource] {
        sources.filter { $0.enabled && !$0.apiBase.isEmpty }
    }

    func add(name: String, apiBase: String) {
        sources.append(VideoSource(
            name: name.isEmpty ? "自定义源" : name,
            apiBase: apiBase.trimmingCharacters(
                in: .whitespacesAndNewlines),
            enabled: true))
    }

    func move(from: IndexSet, to: Int) {
        sources.move(fromOffsets: from, toOffset: to)
    }

    func delete(at offsets: IndexSet) {
        sources.remove(atOffsets: offsets)
    }

    /// Aggregate search: every enabled source in parallel,
    /// failures reported per-source instead of failing all.
    func search(_ keyword: String) async
        -> (results: [SourceVideo], errors: [String]) {
        if Self.isMock {
            return ([Self.mockVideo], [])
        }
        let active = activeSources
        guard !active.isEmpty else {
            return ([], ["没有已启用的视频源，先在源管理里填接口地址并启用"])
        }
        return await withTaskGroup(
            of: (Int, [SourceVideo], String?).self
        ) { group in
            for (index, source) in active.enumerated() {
                group.addTask {
                    do {
                        let videos = try await MacCMSClient
                            .search(source: source,
                                    keyword: keyword)
                        return (index, videos, nil)
                    } catch {
                        return (index, [],
                                "\(source.name)：\(error.localizedDescription)")
                    }
                }
            }
            var byIndex: [Int: [SourceVideo]] = [:]
            var errors: [String] = []
            for await (index, videos, error) in group {
                byIndex[index] = videos
                if let error { errors.append(error) }
            }
            let results = active.indices
                .flatMap { byIndex[$0] ?? [] }
            return (results, errors)
        }
    }

    static var mockVideo: SourceVideo {
        let sample = Bundle.main.url(
            forResource: "uitest-sample", withExtension: "mp4")
        return SourceVideo(
            sourceID: UUID(), sourceName: "演示源",
            vodID: "1", title: "演示影片",
            poster: "", remarks: "HD", year: "2026",
            area: "大陆", typeName: "电影",
            intro: "UI 测试演示条目",
            lines: [PlayLine(name: "演示线路", episodes: [
                Episode(name: "第1集",
                        url: sample?.absoluteString ?? ""),
            ])])
    }
}

enum MacCMSClient {
    struct Response: Decodable {
        var code: Int?
        var list: [Item]?
    }
    struct Item: Decodable {
        var vod_id: FlexibleID?
        var vod_name: String?
        var vod_pic: String?
        var vod_remarks: String?
        var vod_year: String?
        var vod_area: String?
        var type_name: String?
        var vod_content: String?
        var vod_play_from: String?
        var vod_play_url: String?
    }
    /// vod_id arrives as Int on some sites, String on others.
    struct FlexibleID: Decodable {
        var value: String
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let i = try? c.decode(Int.self) {
                value = String(i)
            } else {
                value = (try? c.decode(String.self)) ?? ""
            }
        }
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        var base = source.apiBase
        if !base.hasSuffix("/") && !base.contains("?") {
            base += "/"
        }
        let separator = base.contains("?") ? "&" : "?"
        let encoded = keyword.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? keyword
        guard let url = URL(
            string: "\(base)\(separator)ac=detail&wd=\(encoded)")
        else {
            throw NSError(domain: "MacCMS", code: -1,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "接口地址无效"])
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared
            .data(for: request)
        if let http = response as? HTTPURLResponse,
           http.statusCode != 200 {
            throw NSError(domain: "MacCMS", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "HTTP \(http.statusCode)"])
        }
        let decoded = try JSONDecoder().decode(
            Response.self, from: data)
        return (decoded.list ?? []).map {
            video(from: $0, source: source)
        }
    }

    static func video(from item: Item,
                      source: VideoSource) -> SourceVideo {
        SourceVideo(
            sourceID: source.id, sourceName: source.name,
            vodID: item.vod_id?.value ?? "",
            title: item.vod_name ?? "未命名",
            poster: item.vod_pic ?? "",
            remarks: item.vod_remarks ?? "",
            year: item.vod_year ?? "",
            area: item.vod_area ?? "",
            typeName: item.type_name ?? "",
            intro: stripHTML(item.vod_content ?? ""),
            lines: parseLines(from: item.vod_play_from ?? "",
                              urls: item.vod_play_url ?? ""))
    }

    /// MacCMS play format: lines split by $$$, episodes by #,
    /// each episode "name$url".
    static func parseLines(from: String,
                           urls: String) -> [PlayLine] {
        let names = from.components(separatedBy: "$$$")
        let groups = urls.components(separatedBy: "$$$")
        return groups.enumerated().compactMap { index, group in
            let episodes = group.components(separatedBy: "#")
                .compactMap { part -> Episode? in
                    let pieces = part.components(separatedBy: "$")
                    guard pieces.count >= 2,
                          pieces[1].hasPrefix("http")
                    else { return nil }
                    return Episode(name: pieces[0],
                                   url: pieces[1])
                }
            guard !episodes.isEmpty else { return nil }
            let name = index < names.count
                && !names[index].isEmpty
                ? names[index] : "线路\(index + 1)"
            return PlayLine(name: name, episodes: episodes)
        }
    }

    static func stripHTML(_ text: String) -> String {
        text.replacingOccurrences(
            of: "<[^>]+>", with: "",
            options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
