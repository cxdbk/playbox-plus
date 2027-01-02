import Foundation
import SwiftUI
import CommonCrypto

/// Danmaku: preset sources + custom sources, all
/// editable/deletable; auto-match collects title+episode
/// matches across every enabled source and mounts the
/// one with the most comments, and manual search queries
/// every enabled source.
///
/// Presets (kind fixed, UI shows only name/address/toggle):
///  - 弹幕API-1..5: danmu_api / dandanplay-compatible
///    base URLs (search/episodes -> comment), verified
///    against the live endpoints where reachable.
///  - B站直连: WBI-signed search (media_ft/media_bangumi/
///    video) -> cid -> comment XML. No address needed.
/// Custom sources pick a kind in the UI:
///  - dandan: same compatible-API protocol, own address.
///  - fongmi: template URL with {name}/{episode} (also
///    read from imported TVBox config `danmaku`).
///  - bilibili: B站 direct, no address.
struct DanmakuSource: Identifiable, Codable, Equatable,
    Sendable {
    var id = UUID()
    var name: String
    /// bilibili / fongmi / dandan
    var kind: String
    var url: String = ""
    var enabled: Bool = true
    var builtin: Bool = false

    /// Human-facing kind names/help for custom sources;
    /// presets never show the picker.
    struct KindOption: Identifiable {
        var id: String
        var label: String
        var help: String
        var placeholder: String
    }

    static let kindOptions: [KindOption] = [
        KindOption(
            id: "dandan", label: "弹幕API接口",
            help: "最常用：填弹幕API的根地址，程序自动按"
                + "片名和集数搜索并拉取弹幕。",
            placeholder: "接口根地址，如 "
                + "https://example.com/令牌"),
        KindOption(
            id: "fongmi", label: "搜索模板",
            help: "填带 {name}（片名）和 {episode}（集数）"
                + "占位符的搜索地址；接口返回弹幕文件列表"
                + "或直接返回弹幕文件时选这个。",
            placeholder: "搜索模板，如 https://example.com"
                + "/search?name={name}&episode={episode}"),
        KindOption(
            id: "bilibili", label: "B站弹幕",
            help: "不用填地址，直接搜B站的番剧、影视和"
                + "视频弹幕。",
            placeholder: ""),
    ]

    static func kindOption(_ kind: String) -> KindOption {
        kindOptions.first { $0.id == kind }
            ?? kindOptions[0]
    }
}

struct DanmakuComment: Equatable, Sendable {
    var time: Double
    var mode: Int          // 1 scroll, 4 bottom, 5 top
    var color: UInt32
    var text: String
}

/// Where a candidate's comments live; resolved to actual
/// comments only when the user (or autoMount) mounts it.
enum DanmakuCandidateLocator: Equatable, Hashable,
    Sendable {
    case bilibiliSeason(Int)          // season_id
    case bilibiliVideo(String)        // bvid
    case remoteFile(String)           // danmaku file URL
    case dandanEpisode(base: String, episodeID: Int)
}

/// One manual-search result across the enabled sources.
struct DanmakuCandidate: Identifiable, Equatable, Sendable {
    var id: String
    var sourceName: String
    /// bilibili / fongmi / dandan
    var kind: String
    var title: String
    /// Episode this candidate would mount.
    var episode: Int
    /// Whether `episode` is evidenced: spelled out in
    /// the source label, or structural (B站 season entry,
    /// template queried by episode). False for unlabelled
    /// entries (花絮/特典/正片); auto-match only uses those
    /// as fallback when no strict match exists.
    var episodeExplicit: Bool = true
    /// Total episodes when the source reports it.
    var episodeCount: Int? = nil
    /// Extra context: type/area/author/episode title...
    var detail: String? = nil
    var locator: DanmakuCandidateLocator
}

/// Manual search result: candidates in source order plus
/// human-readable notices (unconfigured/skipped/failed
/// sources) so the UI can say exactly what happened.
struct DanmakuSearchOutcome: Equatable {
    var candidates: [DanmakuCandidate] = []
    var notices: [String] = []
}

/// One auto-mount candidate with its comments fetched,
/// ready to be compared by comment count.
struct DanmakuAutoResult: Equatable, Sendable {
    var candidate: DanmakuCandidate
    var comments: [DanmakuComment]
}

enum DanmakuError: LocalizedError, Equatable {
    case emptyComments
    case invalidURL
    case message(String)

    var errorDescription: String? {
        switch self {
        case .emptyComments:
            return "该候选没有弹幕内容"
        case .invalidURL:
            return "弹幕地址无效"
        case .message(let text):
            return text
        }
    }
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
    /// Bumped by every explicit mount/clear. An auto-mount
    /// fetch that started earlier must not overwrite (or
    /// resurrect) what the user picked by hand while it
    /// was in flight — that read on device as "选了弹幕
    /// 但视频上不显示/变成别的".
    private var mountGeneration = 0

    /// Exact success wording shown in the sheet and as
    /// the on-video HUD after the sheet closes.
    nonisolated static func mountNoticeText(
        count: Int) -> String {
        "已挂载 \(count) 条弹幕"
    }

    /// Preset danmu_api endpoints (dandanplay protocol:
    /// /api/v2/search/episodes -> /api/v2/comment/{id}).
    nonisolated static let presetAPIs: [DanmakuSource] = [
        DanmakuSource(
            name: "弹幕API-1", kind: "dandan",
            url: "https://danmu-api-five-pink.vercel.app"
                + "/999999",
            enabled: true, builtin: true),
        DanmakuSource(
            name: "弹幕API-2", kind: "dandan",
            url: "https://dmk.abai.ccwu.cc/api/v1/abaibai",
            enabled: true, builtin: true),
        DanmakuSource(
            name: "弹幕API-3", kind: "dandan",
            url: "https://dm.660505.xyz:8443/a123456",
            enabled: true, builtin: true),
        DanmakuSource(
            name: "弹幕API-4", kind: "dandan",
            url: "https://dandan.wenjian.de/wenjian",
            enabled: true, builtin: true),
        DanmakuSource(
            name: "弹幕API-5", kind: "dandan",
            url: "https://justdanmu.irisnb.com/iris-danmu",
            enabled: true, builtin: true),
    ]

    nonisolated static let builtins: [DanmakuSource] = presetAPIs + [
        DanmakuSource(name: "B站直连", kind: "bilibili",
                      enabled: true, builtin: true),
    ]

    /// One-time preset seeding for installs that already
    /// saved a source list: missing presets (by address)
    /// go in front, existing sources keep their order and
    /// edits. Once `seeded` is true the list is returned
    /// untouched, so a deleted preset never resurrects.
    nonisolated static func applyingPresets(
        to existing: [DanmakuSource], seeded: Bool)
        -> [DanmakuSource] {
        guard !seeded else { return existing }
        // Drop the old empty placeholder built-ins (never
        // configured); a filled/renamed one is user data
        // and stays.
        let kept = existing.filter { source in
            !(source.builtin
              && source.url.trimmingCharacters(
                  in: .whitespaces).isEmpty
              && ["FongMi弹幕搜索", "弹弹play兼容"]
                  .contains(source.name))
        }
        let present = Set(kept.map {
            DanmakuClient.normalizedBase($0.url)
        })
        let missing = presetAPIs.filter {
            !present.contains(
                DanmakuClient.normalizedBase($0.url))
        }
        return missing + kept
    }

    private init() {
        let defaults = UserDefaults.standard
        enabled = defaults.object(
            forKey: "pb-danmaku-enabled") as? Bool ?? true
        // Clamp persisted display settings: a stored 0
        // (older slider range / corrupted defaults) made
        // mounted danmaku permanently invisible even
        // though the sheet said 已挂载. SubtitleStore
        // already guards its size/opacity this way.
        fontSize = DanmakuLayout.clampedFontSize(
            defaults.object(forKey: "pb-danmaku-size")
                as? Double ?? 17)
        opacity = DanmakuLayout.clampedOpacity(
            defaults.object(forKey: "pb-danmaku-opacity")
                as? Double ?? 0.9)
        speed = DanmakuLayout.clampedSpeed(
            defaults.object(forKey: "pb-danmaku-speed")
                as? Double ?? 1)
        let seeded = defaults.bool(
            forKey: "pb-danmaku-presets-v2")
        var migrated = false
        if let data = defaults.data(forKey: Self.key),
           let decoded = try? JSONDecoder()
               .decode([DanmakuSource].self, from: data) {
            sources = Self.applyingPresets(
                to: decoded, seeded: seeded)
            migrated = !seeded
        } else {
            sources = Self.builtins
        }
        if !seeded {
            defaults.set(true,
                         forKey: "pb-danmaku-presets-v2")
        }
        if migrated { persist() }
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
        mountGeneration += 1
        comments = []
        loadedName = nil
        self.owner = nil
    }

    /// Repair out-of-range display settings in place
    /// (and persist the repair via didSet) so a mount
    /// the user just picked is actually visible.
    func normalizeDisplaySettings() {
        let size = DanmakuLayout.clampedFontSize(fontSize)
        if size != fontSize { fontSize = size }
        let alpha = DanmakuLayout.clampedOpacity(opacity)
        if alpha != opacity { opacity = alpha }
        let rate = DanmakuLayout.clampedSpeed(speed)
        if rate != speed { speed = rate }
    }

    /// Auto-detect + mount for the playing video.
    /// Collects title+episode matches from every enabled
    /// source and mounts the one with the most comments
    /// (see DanmakuClient.fetchBest); no source wins
    /// just by being first. Silent on failure (playback
    /// never blocks on danmaku).
    /// `owner` is the identity clear(owner:) will be
    /// called with on exit; it differs from the search
    /// title in episode mode ("片名 第3集" searched,
    /// episode name owned), and mixing them up leaked
    /// one episode's danmaku onto the next video.
    func autoMount(videoTitle: String,
                   owner: String? = nil) async -> String? {
        guard enabled else { return nil }
        let generation = mountGeneration
        let (name, episode) = Self.splitTitle(videoTitle)
        guard name.count >= 2 else { return nil }
        let enabledSources = sources.filter { $0.enabled }
        guard !enabledSources.isEmpty,
              let result = await DanmakuClient.fetchBest(
                  sources: enabledSources, name: name,
                  episode: episode),
              !result.comments.isEmpty,
              !Task.isCancelled,
              // A manual mount/clear landed while this
              // fetch was in flight: it wins.
              generation == mountGeneration
        else { return nil }
        comments = result.comments.sorted {
            $0.time < $1.time
        }
        loadedName = result.candidate.sourceName
        self.owner = owner ?? videoTitle
        normalizeDisplaySettings()
        return loadedName
    }

    /// Manual search across every enabled source
    /// (concurrently, results kept in source order).
    /// Unconfigured and failing sources land in `notices`
    /// instead of failing the whole search.
    func searchCandidates(name: String, episode: Int) async
        -> DanmakuSearchOutcome {
        let query = name.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return DanmakuSearchOutcome(
                notices: ["先输入片名再搜索"])
        }
        let enabledSources = sources.filter { $0.enabled }
        guard !enabledSources.isEmpty else {
            return DanmakuSearchOutcome(notices: [
                "没有启用的弹幕源，请先在下方开启或添加",
            ])
        }
        var notices: [String] = []
        var configured: [DanmakuSource] = []
        for source in enabledSources {
            if source.kind != "bilibili",
               source.url.trimmingCharacters(
                   in: .whitespaces).isEmpty {
                notices.append(
                    "\(source.name)未配置地址，已跳过")
            } else {
                configured.append(source)
            }
        }
        let targetEpisode = max(episode, 1)
        let results = await withTaskGroup(
            of: (Int, [DanmakuCandidate], String?).self
        ) { group in
            for (index, source) in configured.enumerated() {
                group.addTask {
                    do {
                        let found = try await DanmakuClient
                            .search(source: source,
                                    name: query,
                                    episode: targetEpisode)
                        return (index, found, nil)
                    } catch {
                        return (index, [],
                                "\(source.name)搜索失败："
                                    + error
                                        .localizedDescription)
                    }
                }
            }
            var collected:
                [(Int, [DanmakuCandidate], String?)] = []
            for await result in group {
                collected.append(result)
            }
            return collected.sorted { $0.0 < $1.0 }
        }
        var candidates: [DanmakuCandidate] = []
        for (_, found, notice) in results {
            candidates += found
            if let notice { notices.append(notice) }
        }
        return DanmakuSearchOutcome(
            candidates: DanmakuClient.deduped(candidates),
            notices: notices)
    }

    /// Mount one manually picked candidate. Only replaces
    /// the current comments on success; throws
    /// `DanmakuError.emptyComments` when it has none.
    /// Returns the mounted comment count.
    @discardableResult
    func mount(_ candidate: DanmakuCandidate,
               owner: String? = nil) async throws -> Int {
        let found = try await DanmakuClient.mount(candidate)
        guard !found.isEmpty else {
            throw DanmakuError.emptyComments
        }
        mountGeneration += 1
        comments = found.sorted { $0.time < $1.time }
        loadedName = "\(candidate.sourceName) · "
            + candidate.title
        self.owner = owner
        // Picking a candidate by hand implies showing
        // it: force the switch on and repair any
        // invisible-making display settings, whatever
        // state the sheet was left in before.
        enabled = true
        normalizeDisplaySettings()
        return comments.count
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

    /// Auto-mount order: explicit episode matches first,
    /// then entries whose label named no episode (花絮/
    /// 特典), then explicit other episodes; source order
    /// is kept inside each rank.
    static func autoOrder(_ candidates: [DanmakuCandidate],
                          episode: Int)
        -> [DanmakuCandidate] {
        func rank(_ candidate: DanmakuCandidate) -> Int {
            if candidate.episodeExplicit {
                return candidate.episode == episode ? 0 : 2
            }
            return 1
        }
        return candidates.enumerated().sorted {
            (rank($0.element), $0.offset)
                < (rank($1.element), $1.offset)
        }.map { $0.element }
    }

    /// Comment-fetch budget for one auto-match. The
    /// preset 5 APIs + B站直连 are 6 sources, so the
    /// round-robin plan below normally fetches the best
    /// 2 matches from each; fewer sources may use up to
    /// 4 each, more sources share the same total cap.
    /// Preset APIs can return tens of thousands of
    /// comments per candidate, so this cap (plus the
    /// small concurrency below) is what keeps comparing
    /// counts across sources affordable.
    static let autoMaxCommentFetches = 12
    static let autoMaxFetchesPerSource = 4
    static let autoFallbackMaxCommentFetches = 6
    static let autoCommentFetchConcurrency = 4

    /// Title similarity for auto-match, or nil when the
    /// candidate title does not match the playing title.
    /// Exact > prefix > containment; season expressions
    /// (第二季 / 第2季 / S02 / trailing 2) are compared
    /// separately, and a known season mismatch never
    /// matches. Episode expressions and quality words
    /// in candidate titles ("庆余年第二季 第1集 高清")
    /// are ignored.
    static func autoTitleScore(candidateTitle: String,
                               name: String) -> Int? {
        let candidate = autoTitleParts(candidateTitle)
        let query = autoTitleParts(name)
        guard !candidate.base.isEmpty,
              !query.base.isEmpty else { return nil }
        if let candidateSeason = candidate.season,
           let querySeason = query.season,
           candidateSeason != querySeason {
            return nil
        }
        let lengthGap = abs(candidate.base.count
            - query.base.count)
        var score: Int
        if candidate.base == query.base {
            score = 100
        } else if candidate.base.hasPrefix(query.base)
            || query.base.hasPrefix(candidate.base) {
            score = 84 - min(lengthGap, 12)
        } else if candidate.base.contains(query.base)
            || query.base.contains(candidate.base) {
            score = 68 - min(lengthGap, 16)
        } else {
            return nil
        }
        if candidate.season != nil,
           query.season != nil {
            score += 6
        } else if candidate.season == nil,
                  query.season != nil {
            score -= 10
        } else if candidate.season != nil,
                  query.season == nil {
            score -= 6
        }
        return max(score, 1)
    }

    /// 花絮/特典/预告-style entries are not the episode
    /// itself, however many comments they carry. A
    /// marker the playing title itself carries (the
    /// user really is watching the 花絮) does not count.
    static func isAutoExtra(
        _ candidate: DanmakuCandidate,
        name: String) -> Bool {
        let markers = [
            "花絮", "特典", "预告", "幕后", "采访",
            "发布会", "见面会", "路演", "彩蛋", "番外",
            "删减", "合集", "解说", "盘点", "混剪",
            "直播回放",
        ]
        let text = (candidate.title + " "
            + (candidate.detail ?? "")).lowercased()
        let query = name.lowercased()
        return markers.contains {
            text.contains($0) && !query.contains($0)
        }
    }

    /// Strict auto-match score: title matches, episode
    /// is the requested one with real evidence (spelled
    /// out, or structural for B站 season / template
    /// sources), not an extra, and not past the known
    /// episode total (mounting would clamp to the last
    /// episode = wrong episode). Nil = not eligible to
    /// win while any strict candidate exists.
    static func autoMatchScore(
        _ candidate: DanmakuCandidate, name: String,
        episode: Int) -> Int? {
        guard candidate.episode == episode,
              candidate.episodeExplicit,
              !isAutoExtra(candidate, name: name)
        else { return nil }
        if let total = candidate.episodeCount, total > 0,
           episode > total {
            return nil
        }
        return autoTitleScore(
            candidateTitle: candidate.title, name: name)
    }

    /// Fallback eligibility, used only when no strict
    /// candidate exists at all (title aliases the score
    /// cannot see, a movie's 正片 entry with no episode
    /// label, ...). Explicit wrong episodes and extras
    /// stay excluded even here.
    static func isAutoFallbackCandidate(
        _ candidate: DanmakuCandidate, name: String,
        episode: Int) -> Bool {
        if isAutoExtra(candidate, name: name) {
            return false
        }
        if candidate.episodeExplicit,
           candidate.episode != episode {
            return false
        }
        if let total = candidate.episodeCount, total > 0,
           episode > total {
            return false
        }
        return true
    }

    /// Which candidates' comments to fetch for one
    /// auto-match, given each enabled source's search
    /// results in source order. Strict title+episode
    /// matches only, best title score first per source,
    /// round-robin across sources so every source is
    /// represented before any source gets a second
    /// fetch, capped in total. The fallback pool is
    /// planned only when there is no strict candidate
    /// anywhere, so a 花絮/错集 can never outrank (or
    /// out-count) a real match.
    static func autoFetchPlan(
        groups: [[DanmakuCandidate]], name: String,
        episode: Int) -> [DanmakuCandidate] {
        let strictGroups = groups.map { group in
            group.enumerated().compactMap {
                entry -> (Int, Int, DanmakuCandidate)? in
                guard let score = autoMatchScore(
                    entry.element, name: name,
                    episode: episode) else { return nil }
                return (score, entry.offset, entry.element)
            }.sorted {
                if $0.0 != $1.0 { return $0.0 > $1.0 }
                return $0.1 < $1.1
            }.map { $0.2 }
        }
        if strictGroups.contains(where: { !$0.isEmpty }) {
            return roundRobin(
                dedupedByLocator(strictGroups),
                perSource: autoMaxFetchesPerSource,
                total: autoMaxCommentFetches)
        }
        let fallbackGroups = groups.map { group in
            group.enumerated().compactMap {
                entry -> (Int, Int, Int,
                          DanmakuCandidate)? in
                let candidate = entry.element
                guard isAutoFallbackCandidate(
                    candidate, name: name,
                    episode: episode) else { return nil }
                // Explicit episode match first, then
                // unlabelled entries; title score breaks
                // ties inside each rank.
                let rank = candidate.episodeExplicit
                    && candidate.episode == episode ? 0 : 1
                let score = autoTitleScore(
                    candidateTitle: candidate.title,
                    name: name) ?? 0
                return (rank, score, entry.offset,
                        candidate)
            }.sorted {
                if $0.0 != $1.0 { return $0.0 < $1.0 }
                if $0.1 != $1.1 { return $0.1 > $1.1 }
                return $0.2 < $1.2
            }.map { $0.3 }
        }
        return roundRobin(
            dedupedByLocator(fallbackGroups),
            perSource: 3,
            total: autoFallbackMaxCommentFetches)
    }

    /// Most comments wins; title score, then plan order
    /// (earlier source first) break ties. Sparse results
    /// (<30) are compared like any other: nothing stops
    /// early at "good enough", and the fullest sparse
    /// match still mounts when that is all there is.
    static func bestAutoResult(
        _ results: [DanmakuAutoResult], name: String)
        -> DanmakuAutoResult? {
        results.enumerated()
            .filter { !$0.element.comments.isEmpty }
            .max { lhs, rhs in
                let left = lhs.element
                let right = rhs.element
                if left.comments.count
                    != right.comments.count {
                    return left.comments.count
                        < right.comments.count
                }
                let leftScore = autoTitleScore(
                    candidateTitle: left.candidate.title,
                    name: name) ?? 0
                let rightScore = autoTitleScore(
                    candidateTitle: right.candidate.title,
                    name: name) ?? 0
                if leftScore != rightScore {
                    return leftScore < rightScore
                }
                return lhs.offset > rhs.offset
            }?.element
    }

    /// Auto-mount path across every enabled source:
    /// search them concurrently, plan a capped set of
    /// title+episode matches, fetch their comments in
    /// small concurrent batches, and return the one
    /// with the most comments. A failing source or
    /// candidate is simply skipped (auto-mount is
    /// silent; manual search reports failures).
    static func fetchBest(sources: [DanmakuSource],
                          name: String, episode: Int)
        async -> DanmakuAutoResult? {
        // Enabled + configured, with duplicated sources
        // (same kind/address) searched only once.
        var seenSources = Set<String>()
        let configured = sources.filter { source in
            guard source.enabled,
                  source.kind == "bilibili"
                      || !source.url.trimmingCharacters(
                          in: .whitespaces).isEmpty
            else { return false }
            let key = source.kind + "|"
                + normalizedBase(source.url)
            return seenSources.insert(key).inserted
        }
        guard !configured.isEmpty else { return nil }
        let groups = await withTaskGroup(
            of: (Int, [DanmakuCandidate]).self
        ) { group in
            for (index, source) in configured.enumerated() {
                group.addTask {
                    let found = (try? await search(
                        source: source, name: name,
                        episode: episode)) ?? []
                    return (index, found)
                }
            }
            var collected: [(Int, [DanmakuCandidate])] = []
            for await result in group {
                collected.append(result)
            }
            return collected.sorted { $0.0 < $1.0 }
                .map { $0.1 }
        }
        if Task.isCancelled { return nil }
        let plan = autoFetchPlan(
            groups: groups, name: name, episode: episode)
        guard !plan.isEmpty else { return nil }
        var results: [DanmakuAutoResult] = []
        var start = 0
        while start < plan.count {
            if Task.isCancelled { return nil }
            let end = min(
                start + autoCommentFetchConcurrency,
                plan.count)
            let chunk = Array(plan[start..<end])
            let chunkResults = await withTaskGroup(
                of: (Int, DanmakuAutoResult?).self
            ) { group in
                for (index, candidate) in
                    chunk.enumerated() {
                    group.addTask {
                        guard let comments = try? await
                            mount(candidate),
                              !comments.isEmpty
                        else { return (index, nil) }
                        return (index, DanmakuAutoResult(
                            candidate: candidate,
                            comments: comments))
                    }
                }
                var collected:
                    [(Int, DanmakuAutoResult?)] = []
                for await result in group {
                    collected.append(result)
                }
                return collected.sorted { $0.0 < $1.0 }
                    .compactMap { $0.1 }
            }
            results += chunkResults
            // Keep only the current best between
            // batches: losing candidates can carry tens
            // of thousands of comments each, and the
            // tie-breaks (title score, earlier plan
            // order) are already settled inside it.
            if let best = bestAutoResult(
                results, name: name) {
                results = [best]
            } else {
                results = []
            }
            start = end
        }
        if Task.isCancelled { return nil }
        return bestAutoResult(results, name: name)
    }

    private static func roundRobin(
        _ groups: [[DanmakuCandidate]],
        perSource: Int, total: Int)
        -> [DanmakuCandidate] {
        var plan: [DanmakuCandidate] = []
        for index in 0..<perSource {
            for group in groups {
                guard index < group.count else { continue }
                plan.append(group[index])
                if plan.count >= total { return plan }
            }
        }
        return plan
    }

    /// Same comments behind two sources (duplicated
    /// preset address, same B站 season) are fetched
    /// once, keeping the earlier source's candidate.
    private static func dedupedByLocator(
        _ groups: [[DanmakuCandidate]])
        -> [[DanmakuCandidate]] {
        var seen = Set<DanmakuCandidateLocator>()
        return groups.map { group in
            group.filter {
                seen.insert($0.locator).inserted
            }
        }
    }

    private static func autoTitleParts(_ raw: String)
        -> (base: String, season: Int?) {
        var text = cleanTitle(raw).lowercased()
        var season = autoSeasonNumber(in: text)
        for pattern in [
            "第\\s*[0-9一二两三四五六七八九十]+\\s*[集话期]",
            "s[0-9]+e[0-9]+",
            "episode\\s*[0-9]+",
            "ep\\s*[0-9]+",
            "第\\s*[0-9一二两三四五六七八九十]+\\s*[季部]",
            "season\\s*[0-9]+",
            "[0-9]+\\s*季",
            "\\bs\\s*[0-9]{1,2}\\b",
            "更新至|全集|完整版|高清版|高清|蓝光版|蓝光"
                + "|国语版|中字|字幕版",
        ] {
            text = replacing(pattern: pattern, in: text,
                             with: " ")
        }
        var base = String(String.UnicodeScalarView(
            text.unicodeScalars.filter {
                CharacterSet.alphanumerics.contains($0)
            }))
        if season == nil {
            // Trailing sequel number: 庆余年2 is season
            // 2 of 庆余年. Long digit runs (years) and
            // one-character bases are left alone.
            let trailing = base.reversed().prefix {
                $0.isASCII && $0.isNumber
            }
            if !trailing.isEmpty,
               trailing.count < base.count {
                let prefix = String(
                    base.dropLast(trailing.count))
                let value = Int(
                    String(trailing.reversed())) ?? 0
                if prefix.count >= 2,
                   (2...99).contains(value) {
                    base = prefix
                    season = value
                }
            }
        }
        return (base, season)
    }

    private static func autoSeasonNumber(in text: String)
        -> Int? {
        if let capture = firstCapture(
            pattern: "第\\s*([0-9一二两三四五六七八九十]+)"
                + "\\s*[季部]",
            in: text) {
            return numberValue(capture)
        }
        if let capture = firstCapture(
            pattern: "season\\s*([0-9]{1,2})", in: text) {
            return Int(capture)
        }
        if let capture = firstCapture(
            pattern: "s([0-9]{1,2})e[0-9]+", in: text) {
            return Int(capture)
        }
        if let capture = firstCapture(
            pattern: "\\bs\\s*([0-9]{1,2})(?![0-9e])",
            in: text) {
            return Int(capture)
        }
        if let capture = firstCapture(
            pattern: "([0-9]+)\\s*季", in: text) {
            return Int(capture)
        }
        return nil
    }

    private static func numberValue(_ text: String)
        -> Int? {
        if let value = Int(text) { return value }
        let digits: [Character: Int] = [
            "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
        ]
        if let ten = text.firstIndex(of: "十") {
            let before = text[..<ten]
            let after = text[text.index(after: ten)...]
            guard before.count <= 1, after.count <= 1
            else { return nil }
            let tens = before.first
                .flatMap { digits[$0] } ?? 1
            let ones = after.first
                .flatMap { digits[$0] } ?? 0
            return tens * 10 + ones
        }
        guard text.count == 1, let first = text.first
        else { return nil }
        return digits[first]
    }

    private static func firstCapture(
        pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(
                pattern: pattern),
              let match = regex.firstMatch(
                  in: text,
                  range: NSRange(text.startIndex...,
                                 in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1),
                                in: text)
        else { return nil }
        return String(text[range])
    }

    private static func replacing(
        pattern: String, in text: String,
        with template: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: pattern) else { return text }
        return regex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: template)
    }

    /// Candidates for one source; empty when the source
    /// is unconfigured or simply has no match. Throws
    /// when the source itself failed (network/HTTP/API),
    /// so manual search can report it per source.
    static func search(source: DanmakuSource, name: String,
                       episode: Int) async throws
        -> [DanmakuCandidate] {
        switch source.kind {
        case "bilibili":
            return try await searchBilibili(
                source: source, name: name, episode: episode)
        case "fongmi":
            return try await searchFongmi(
                source: source, name: name, episode: episode)
        case "dandan":
            return try await searchDandan(
                source: source, name: name, episode: episode)
        default:
            return []
        }
    }

    /// Fetch the comments behind one candidate.
    static func mount(_ candidate: DanmakuCandidate)
        async throws -> [DanmakuComment] {
        switch candidate.locator {
        case .bilibiliSeason(let seasonID):
            guard let cid = try await bilibiliCID(
                seasonID: seasonID,
                episode: candidate.episode)
            else { return [] }
            return try await bilibiliComments(cid: cid)
        case .bilibiliVideo(let bvid):
            guard let cid = try await bilibiliCID(
                bvid: bvid, episode: candidate.episode)
            else { return [] }
            return try await bilibiliComments(cid: cid)
        case .remoteFile(let urlText):
            guard let url = URL(string: urlText) else {
                throw DanmakuError.invalidURL
            }
            return parse(try await get(url))
        case .dandanEpisode(let base, let episodeID):
            guard let url = URL(
                string: "\(base)/api/v2/comment/"
                    + "\(episodeID)?format=json")
            else { throw DanmakuError.invalidURL }
            return parse(try await get(url))
        }
    }

    /// Drop later duplicates (same season surfacing in
    /// two B站 search types, etc.), keeping first order.
    static func deduped(_ candidates: [DanmakuCandidate])
        -> [DanmakuCandidate] {
        var seen = Set<String>()
        return candidates.filter { seen.insert($0.id).inserted }
    }

    /// B站 search titles embed <em class="keyword"> tags
    /// and HTML entities; strip both for display/matching.
    static func cleanTitle(_ raw: String) -> String {
        var text = raw
        if let regex = try? NSRegularExpression(
            pattern: "<[^>]+>") {
            text = regex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: "")
        }
        for (entity, replacement) in [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"),
            ("&apos;", "'"), ("&nbsp;", " "),
        ] {
            text = text.replacingOccurrences(
                of: entity, with: replacement)
        }
        return text
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// Episode number spelled out in a label like
    /// "第3话"/"S01E03"/"庆余年_01", else nil.
    static func explicitEpisodeNumber(in label: String)
        -> Int? {
        let patterns = [
            "第\\s*(\\d+)\\s*[集话期]",
            "[Ss]\\d+[Ee](\\d+)",
            "\\b[Ee][Pp]?(\\d+)\\b",
            "[_\\-](\\d{1,3})$",
            "^(\\d{1,3})$",
        ]
        let trimmed = label.trimmingCharacters(
            in: .whitespaces)
        for pattern in patterns {
            if let regex = try? NSRegularExpression(
                pattern: pattern),
               let match = regex.firstMatch(
                   in: trimmed,
                   range: NSRange(trimmed.startIndex...,
                                  in: trimmed)),
               let range = Range(match.range(at: 1),
                                 in: trimmed),
               let number = Int(trimmed[range]) {
                return number
            }
        }
        return nil
    }

    static func episodeNumber(in label: String,
                              fallback: Int) -> Int {
        explicitEpisodeNumber(in: label) ?? fallback
    }

    /// JSON numbers arrive as Int or String depending on
    /// the source; accept both.
    static func intValue(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let text = value as? String { return Int(text) }
        return nil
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
            let hint: String
            switch http.statusCode {
            case 401, 403:
                hint = "接口拒绝访问（HTTP "
                    + "\(http.statusCode)，地址或令牌"
                    + "可能已失效）"
            case 404:
                hint = "接口地址不存在（HTTP 404）"
            case 429:
                hint = "请求太频繁（HTTP 429），稍后再试"
            case 500...599:
                hint = "弹幕服务暂时不可用（HTTP "
                    + "\(http.statusCode)）"
            default:
                hint = "HTTP \(http.statusCode)"
            }
            throw NSError(
                domain: "Danmaku", code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: hint])
        }
        return data
    }

    private static func json(_ data: Data) -> Any? {
        try? JSONSerialization.jsonObject(with: data)
    }

    // MARK: FongMi template

    static func fongmiSearchURL(template: String,
                                name: String,
                                episode: Int) -> URL? {
        let trimmed = template.trimmingCharacters(
            in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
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
        return URL(string: urlText)
    }

    private static func searchFongmi(
        source: DanmakuSource, name: String,
        episode: Int) async throws -> [DanmakuCandidate] {
        guard let url = fongmiSearchURL(
            template: source.url, name: name,
            episode: episode) else { return [] }
        let data = try await get(url)
        return parseFongmiCandidates(
            data: data, source: source, name: name,
            episode: episode, searchURL: url)
    }

    /// [{name,url}] (optionally wrapped in data/list/
    /// results) -> one candidate per danmaku file; a
    /// response that already is a danmaku file becomes a
    /// single candidate pointing back at the search URL.
    static func parseFongmiCandidates(
        data: Data, source: DanmakuSource, name: String,
        episode: Int, searchURL: URL) -> [DanmakuCandidate] {
        let payload = json(data)
        var list = payload as? [[String: Any]]
        if list == nil, let dict = payload as? [String: Any] {
            for key in ["data", "list", "results"] {
                if let wrapped = dict[key]
                    as? [[String: Any]] {
                    list = wrapped
                    break
                }
            }
        }
        if let list {
            let candidates: [DanmakuCandidate] =
                list.prefix(20).compactMap { item in
                    guard let fileURL = (item["url"]
                        as? String) ?? (item["link"]
                        as? String),
                          URL(string: fileURL) != nil
                    else { return nil }
                    let rawTitle = (item["name"] as? String)
                        ?? (item["title"] as? String) ?? name
                    let title = cleanTitle(rawTitle)
                    // The template was queried with the
                    // requested episode, so an unlabelled
                    // file counts as that episode; a file
                    // whose name spells out another
                    // episode is recorded as such, so
                    // auto-match can exclude the wrong
                    // episode instead of trusting the
                    // query.
                    let explicit = explicitEpisodeNumber(
                        in: title)
                    return DanmakuCandidate(
                        id: "fongmi-\(source.id)-\(fileURL)",
                        sourceName: source.name,
                        kind: source.kind,
                        title: title.isEmpty ? name : title,
                        episode: explicit ?? episode,
                        episodeExplicit: true,
                        locator: .remoteFile(fileURL))
                }
            if !candidates.isEmpty { return deduped(candidates) }
        }
        if !parse(data).isEmpty {
            return [DanmakuCandidate(
                id: "fongmi-\(source.id)-\(searchURL)",
                sourceName: source.name, kind: source.kind,
                title: name, episode: episode,
                detail: "直接弹幕文件",
                locator: .remoteFile(searchURL.absoluteString))]
        }
        return []
    }

    // MARK: dandanplay-compatible

    static func normalizedBase(_ base: String) -> String {
        var root = base.trimmingCharacters(in: .whitespaces)
        while root.hasSuffix("/") { root.removeLast() }
        return root
    }

    static func dandanSearchURL(base: String, name: String,
                                episode: Int) -> URL? {
        let root = normalizedBase(base)
        guard !root.isEmpty else { return nil }
        let encoded = name.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? name
        return URL(
            string: "\(root)/api/v2/search/episodes"
                + "?anime=\(encoded)&episode=\(episode)")
    }

    private static func searchDandan(
        source: DanmakuSource, name: String,
        episode: Int) async throws -> [DanmakuCandidate] {
        guard let searchURL = dandanSearchURL(
            base: source.url, name: name, episode: episode)
        else { return [] }
        let data = try await get(searchURL)
        if let dict = json(data) as? [String: Any],
           (dict["success"] as? Bool) == false {
            let detail = (dict["errorMessage"] as? String)
                ?? ""
            throw DanmakuError.message(
                detail.isEmpty
                    ? "弹幕接口返回失败" : detail)
        }
        return parseDandanCandidates(
            data: data, source: source, base: source.url,
            episode: episode)
    }

    /// {animes:[{animeTitle,typeDescription,startDate,
    /// episodeCount,episodes:[{episodeId,episodeTitle}]}]}
    /// -> one candidate per episode entry.
    static func parseDandanCandidates(
        data: Data, source: DanmakuSource, base: String,
        episode: Int) -> [DanmakuCandidate] {
        let root = normalizedBase(base)
        guard !root.isEmpty,
              let dict = json(data) as? [String: Any],
              let animes = dict["animes"]
                  as? [[String: Any]] else { return [] }
        var candidates: [DanmakuCandidate] = []
        for anime in animes.prefix(10) {
            let rawTitle = (anime["animeTitle"] as? String)
                ?? (anime["title"] as? String) ?? ""
            let title = cleanTitle(rawTitle)
            guard !title.isEmpty,
                  let episodes = anime["episodes"]
                      as? [[String: Any]] else { continue }
            let total = intValue(anime["episodeCount"])
            var detailParts: [String] = []
            if let type = anime["typeDescription"] as? String,
               !type.isEmpty {
                detailParts.append(type)
            }
            if let start = anime["startDate"] as? String,
               start.count >= 4 {
                detailParts.append(String(start.prefix(4)))
            }
            for entry in episodes {
                guard let episodeID = intValue(
                    entry["episodeId"]) else { continue }
                let episodeTitle = cleanTitle(
                    entry["episodeTitle"] as? String ?? "")
                var parts = detailParts
                if !episodeTitle.isEmpty {
                    parts.append(episodeTitle)
                }
                let explicit = explicitEpisodeNumber(
                    in: episodeTitle)
                candidates.append(DanmakuCandidate(
                    id: "dandan-\(source.id)-\(episodeID)",
                    sourceName: source.name,
                    kind: source.kind, title: title,
                    episode: explicit ?? episode,
                    episodeExplicit: explicit != nil,
                    episodeCount: total,
                    detail: parts.isEmpty
                        ? nil : parts.joined(separator: " · "),
                    locator: .dandanEpisode(
                        base: root, episodeID: episodeID)))
                if candidates.count >= 20 {
                    return deduped(candidates)
                }
            }
        }
        return deduped(candidates)
    }

    // MARK: Bilibili direct

    private static func searchBilibili(
        source: DanmakuSource, name: String,
        episode: Int) async throws -> [DanmakuCandidate] {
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
        else {
            throw DanmakuError.message("B站接口返回异常")
        }
        let mixin = mixinKey(
            img: fileStem(img), sub: fileStem(sub))

        var candidates: [DanmakuCandidate] = []
        var lastError: Error?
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
            do {
                let resultData = try await get(
                    url,
                    referer: "https://search.bilibili.com/")
                guard let root = json(resultData)
                        as? [String: Any] else {
                    lastError = DanmakuError.message(
                        "B站搜索返回异常")
                    continue
                }
                let code = intValue(root["code"]) ?? -1
                guard code == 0 else {
                    lastError = DanmakuError.message(
                        "B站搜索失败（code \(code)）")
                    continue
                }
                guard let payload = root["data"]
                        as? [String: Any],
                      let items = payload["result"]
                          as? [[String: Any]]
                else { continue }
                // Top 3 per search type is plenty for
                // the capped auto-match plan and keeps
                // manual results readable.
                candidates += parseBilibiliCandidates(
                    items: Array(items.prefix(3)), type: type,
                    source: source, episode: episode)
            } catch {
                lastError = error
            }
        }
        let unique = deduped(candidates)
        // No candidates + a real failure = report the
        // failure, not a misleading "no results".
        if unique.isEmpty, let lastError { throw lastError }
        return unique
    }

    /// One B站 search type's items -> candidates. Media
    /// items carry season_id; video items carry bvid.
    static func parseBilibiliCandidates(
        items: [[String: Any]], type: String,
        source: DanmakuSource, episode: Int)
        -> [DanmakuCandidate] {
        items.compactMap { item in
            var title = cleanTitle(
                item["title"] as? String ?? "")
            if title.isEmpty {
                title = cleanTitle(
                    item["org_title"] as? String ?? "")
            }
            guard !title.isEmpty else { return nil }
            if type == "video" {
                guard let bvid = item["bvid"] as? String,
                      !bvid.isEmpty else { return nil }
                var parts: [String] = []
                if let author = item["author"] as? String,
                   !author.isEmpty {
                    parts.append(cleanTitle(author))
                }
                if let duration = item["duration"] as? String,
                   !duration.isEmpty {
                    parts.append(duration)
                }
                // A video upload only evidences the
                // episode its title spells out; without
                // one it may be a 花絮/compilation, so
                // auto-match treats it as unlabelled
                // (fallback only), and a spelled-out
                // other episode is recorded as such.
                let explicit = explicitEpisodeNumber(
                    in: title)
                return DanmakuCandidate(
                    id: "bilibili-\(source.id)-video-"
                        + "\(bvid)-\(episode)",
                    sourceName: source.name,
                    kind: source.kind, title: title,
                    episode: explicit ?? episode,
                    episodeExplicit: explicit != nil,
                    detail: parts.isEmpty
                        ? nil : parts.joined(separator: " · "),
                    locator: .bilibiliVideo(bvid))
            }
            guard let seasonID = intValue(item["season_id"])
            else { return nil }
            var parts: [String] = []
            for key in ["season_type_name", "areas",
                        "styles", "index_show"] {
                if let value = item[key] as? String,
                   !value.isEmpty {
                    parts.append(cleanTitle(value))
                }
            }
            // "全46集" / "更新至12集": the known total
            // lets auto-match refuse an episode past the
            // end instead of clamping to the last one.
            let total = (item["index_show"] as? String)
                .flatMap {
                    firstCapture(
                        pattern: "([0-9]+)\\s*集", in: $0)
                }
                .flatMap { Int($0) }
            return DanmakuCandidate(
                id: "bilibili-\(source.id)-season-"
                    + "\(seasonID)-\(episode)",
                sourceName: source.name, kind: source.kind,
                title: title, episode: episode,
                episodeCount: total,
                detail: parts.isEmpty
                    ? nil : parts.joined(separator: " · "),
                locator: .bilibiliSeason(seasonID))
        }
    }

    private static func bilibiliCID(seasonID: Int,
                                    episode: Int) async throws
        -> Int? {
        guard let url = URL(string:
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
        return intValue(episodes[index]["cid"])
    }

    private static func bilibiliCID(bvid: String,
                                    episode: Int) async throws
        -> Int? {
        guard let url = URL(string:
            "https://api.bilibili.com/x/player/"
                + "pagelist?bvid=\(bvid)"),
              let data = try? await get(
                  url, referer: "https://www.bilibili.com/"),
              let root = json(data) as? [String: Any],
              let pages = root["data"] as? [[String: Any]],
              !pages.isEmpty
        else { return nil }
        // Multi-part videos: episode picks the part
        // (episode 1 = first page, as before).
        let index = min(max(episode - 1, 0), pages.count - 1)
        return intValue(pages[index]["cid"])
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
              time.isFinite, time >= 0,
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

/// Pure danmaku rendering maths, split out of the
/// overlay so the "mounted but nothing on screen"
/// failure modes are unit-testable without a device:
/// invisible persisted settings, comments still
/// off-screen seconds after their timestamp, the
/// newest-120 cap keeping only just-entered (still
/// off-screen) comments, and lane positions outside
/// a short landscape frame.
enum DanmakuLayout {
    static let maxActive = 120

    static func clampedFontSize(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 17 }
        return min(max(value, 12), 28)
    }

    static func clampedOpacity(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 0.9 }
        return min(max(value, 0.2), 1)
    }

    static func clampedSpeed(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 1 }
        return min(max(value, 0.5), 2)
    }

    /// Seconds a scrolling comment takes to cross.
    static func travelDuration(speed: Double) -> Double {
        11 / clampedSpeed(speed)
    }

    /// Top/bottom comments sit still; ~6s is the usual
    /// dwell (the old flat 14s window left them parked
    /// long after scrolling ones had left).
    static func dwellDuration(speed: Double) -> Double {
        6 / clampedSpeed(speed)
    }

    static func visibleDuration(mode: Int,
                                speed: Double) -> Double {
        mode == 1 ? travelDuration(speed: speed)
            : dwellDuration(speed: speed)
    }

    /// Comments on screen at `time`. `comments` must be
    /// sorted by time (mount/auto-mount sort). Binary
    /// search bounds the window instead of filtering
    /// tens of thousands per frame, and an over-full
    /// window is stride-sampled across its whole span:
    /// taking the newest 120 (the old code) kept only
    /// comments that had just entered at the right edge
    /// and dropped every mid-screen one, so dense
    /// stretches could look empty.
    static func activeComments(
        _ comments: [DanmakuComment], at time: Double,
        speed: Double) -> [DanmakuComment] {
        guard time.isFinite, !comments.isEmpty else {
            return []
        }
        let window = max(travelDuration(speed: speed),
                         dwellDuration(speed: speed))
        // First index with comment.time > time - window.
        var low = 0, high = comments.count
        while low < high {
            let mid = (low + high) / 2
            if comments[mid].time <= time - window {
                low = mid + 1
            } else {
                high = mid
            }
        }
        var active: [DanmakuComment] = []
        var index = low
        while index < comments.count,
              comments[index].time <= time {
            let item = comments[index]
            if time - item.time
                < visibleDuration(mode: item.mode,
                                  speed: speed) {
                active.append(item)
            }
            index += 1
        }
        guard active.count > maxActive else { return active }
        let stride = Double(active.count) / Double(maxActive)
        return (0..<maxActive).map {
            active[min(Int(Double($0) * stride),
                       active.count - 1)]
        }
    }

    /// Rough rendered width so a comment can start
    /// exactly at the right edge (fully off-screen by
    /// half its own width) instead of a fixed 160pt
    /// beyond it, which delayed entry by 2-3s in
    /// portrait and made a fresh mount look empty.
    static func estimatedTextWidth(_ text: String,
                                   fontSize: Double)
        -> CGFloat {
        let size = clampedFontSize(fontSize)
        var units = 0.0
        for scalar in text.unicodeScalars {
            if scalar.value == 32 {
                units += 0.3
            } else if scalar.value >= 0x1100 {
                units += 1 // CJK / full-width
            } else {
                units += 0.55
            }
        }
        return CGFloat(units * size + 8)
    }

    /// Centre x for a comment of `age` seconds. Age 0
    /// puts its left edge on the right screen edge, so
    /// it is entering immediately; age == travel puts
    /// its right edge on the left screen edge.
    static func xPosition(mode: Int, age: Double,
                          width: CGFloat, textWidth: CGFloat,
                          speed: Double) -> CGFloat {
        guard mode == 1 else { return width / 2 }
        let duration = travelDuration(speed: speed)
        let progress = min(max(age / duration, 0), 1)
        let start = width + textWidth / 2
        return start - (width + textWidth)
            * CGFloat(progress)
    }

    /// Stable lane (FNV-1a over text + timestamp):
    /// String.hashValue is per-process randomised and
    /// abs(Int.min) would trap; this is neither.
    static func lane(for item: DanmakuComment,
                     lanes: Int) -> Int {
        guard lanes > 1 else { return 0 }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in item.text.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
        }
        hash = (hash ^ UInt64(bitPattern:
            Int64(min(max(item.time, 0), 1e12) * 1000)))
            &* 0x100000001b3
        return Int(hash % UInt64(lanes))
    }

    static func laneCount(height: CGFloat,
                          laneHeight: Double) -> Int {
        let usable = Double(height) - 140
        guard laneHeight > 0, usable > 0 else { return 3 }
        return min(max(Int(usable / laneHeight), 3), 8)
    }

    /// Centre y, always inside the frame even on a
    /// short landscape / split-screen height.
    static func yPosition(mode: Int, lane: Int,
                          laneHeight: Double,
                          height: CGFloat) -> CGFloat {
        let half = CGFloat(laneHeight) / 2
        let raw: CGFloat
        if mode == 4 {
            raw = height - 96
                - CGFloat(laneHeight) * (CGFloat(lane) + 0.5)
        } else {
            raw = 48
                + CGFloat(laneHeight) * (CGFloat(lane) + 0.5)
        }
        return min(max(raw, half + 8),
                   max(height - half - 8, half + 8))
    }

    /// Smooth playback clock for the overlay: the
    /// controller only polls the kernel every 0.5s, so
    /// raw currentTime made danmaku jump twice a second
    /// (and freeze between polls). Extrapolate from the
    /// last polled anchor at the playback rate, capped
    /// so a buffering kernel (time not advancing while
    /// isPlaying stays true on VLC/mpv) cannot run the
    /// danmaku ahead of the picture. Paused = frozen at
    /// the anchor, exactly like the picture.
    static func effectiveTime(anchorTime: Double,
                              anchorDate: Date, now: Date,
                              isPlaying: Bool,
                              rate: Double) -> Double {
        guard isPlaying else { return anchorTime }
        let elapsed = max(now.timeIntervalSince(anchorDate),
                          0)
        let safeRate = rate.isFinite && rate > 0 ? rate : 1
        return anchorTime
            + min(elapsed * safeRate, 0.75 * safeRate)
    }
}

/// Scrolling danmaku overlay for every kernel. It is
/// declared above the backend/gesture/bars overlays in
/// PlayerView (only the panel + lock sit above it) and
/// never takes touches, so no kernel surface or
/// gesture layer can cover or swallow it.
struct DanmakuOverlay: View {
    var currentTime: Double
    var isPlaying: Bool = true
    var rate: Double = 1
    @ObservedObject private var store = DanmakuStore.shared
    @State private var anchorTime: Double = 0
    @State private var anchorDate = Date()

    var body: some View {
        Group {
            if store.enabled, !store.comments.isEmpty {
                TimelineView(.animation(
                    minimumInterval: 1.0 / 30.0,
                    paused: !isPlaying)) { context in
                    canvas(at: DanmakuLayout.effectiveTime(
                        anchorTime: anchorTime,
                        anchorDate: anchorDate,
                        now: context.date,
                        isPlaying: isPlaying, rate: rate))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            anchorTime = currentTime
            anchorDate = Date()
        }
        .onChange(of: currentTime) { time in
            anchorTime = time
            anchorDate = Date()
        }
        .onChange(of: isPlaying) { _ in
            anchorTime = currentTime
            anchorDate = Date()
        }
    }

    private func canvas(at time: Double) -> some View {
        let fontSize = DanmakuLayout.clampedFontSize(
            store.fontSize)
        let opacity = DanmakuLayout.clampedOpacity(
            store.opacity)
        let speed = DanmakuLayout.clampedSpeed(store.speed)
        let items = DanmakuLayout.activeComments(
            store.comments, at: time, speed: speed)
        return GeometryReader { geo in
            let laneHeight = fontSize + 8
            let lanes = DanmakuLayout.laneCount(
                height: geo.size.height,
                laneHeight: laneHeight)
            ZStack {
                ForEach(Array(items.enumerated()),
                        id: \.offset) { _, item in
                    Text(item.text)
                        .font(.system(size: fontSize,
                                      weight: .semibold))
                        .foregroundStyle(color(item.color))
                        .shadow(
                            color: isDark(item.color)
                                ? .white.opacity(0.85)
                                : .black.opacity(0.85),
                            radius: 1, x: 1, y: 1)
                        .lineLimit(1)
                        .fixedSize()
                        .opacity(opacity)
                        .position(
                            x: DanmakuLayout.xPosition(
                                mode: item.mode,
                                age: time - item.time,
                                width: geo.size.width,
                                textWidth: DanmakuLayout
                                    .estimatedTextWidth(
                                        item.text,
                                        fontSize: fontSize),
                                speed: speed),
                            y: DanmakuLayout.yPosition(
                                mode: item.mode,
                                lane: DanmakuLayout.lane(
                                    for: item, lanes: lanes),
                                laneHeight: laneHeight,
                                height: geo.size.height))
                }
            }
        }
    }

    private func color(_ value: UInt32) -> Color {
        Color(red: Double((value >> 16) & 0xFF) / 255,
              green: Double((value >> 8) & 0xFF) / 255,
              blue: Double(value & 0xFF) / 255)
    }

    /// Black/dark danmaku needs a light shadow or it
    /// vanishes into dark scenes.
    private func isDark(_ value: UInt32) -> Bool {
        let r = Double((value >> 16) & 0xFF)
        let g = Double((value >> 8) & 0xFF)
        let b = Double(value & 0xFF)
        return 0.299 * r + 0.587 * g + 0.114 * b < 48
    }
}

/// Danmaku settings + source management (built-ins are
/// editable/deletable like custom sources).
struct DanmakuSheetView: View {
    var videoTitle: String
    /// Identity the mount is owned by (see
    /// DanmakuStore.autoMount); defaults to videoTitle.
    var ownerTitle: String?
    /// Called with the mounted count on every manual
    /// mount/rematch success, so the player can flash
    /// 「已挂载 N 条弹幕」 on the video once this sheet
    /// closes (the in-sheet caption alone was easy to
    /// miss, and the HUD would expire under the sheet).
    var onMounted: ((Int) -> Void)?
    @ObservedObject private var store = DanmakuStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""
    @State private var newKind = "dandan"
    @State private var newURL = ""
    @State private var message: String?
    @State private var searching = false
    @State private var searchName: String
    @State private var searchEpisode: Int
    @State private var candidates: [DanmakuCandidate] = []
    @State private var searchMessage: String?
    @State private var searchingCandidates = false
    @State private var mountingID: String?

    init(videoTitle: String, ownerTitle: String? = nil,
         onMounted: ((Int) -> Void)? = nil) {
        self.videoTitle = videoTitle
        self.ownerTitle = ownerTitle
        self.onMounted = onMounted
        // Prefill manual search with the playing title,
        // episode suffix split off into the stepper.
        let split = DanmakuStore.splitTitle(videoTitle)
        _searchName = State(initialValue: split.0)
        _searchEpisode = State(initialValue: split.1)
    }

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
                        .disabled(mountingID != nil || searching)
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
                    .disabled(searching || mountingID != nil)
                    .accessibilityIdentifier("danmaku-rematch")
                    if let message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Section {
                    TextField("片名", text: $searchName)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { runSearch() }
                        .accessibilityIdentifier(
                            "danmaku-search-field")
                    Stepper(
                        "集数：第 \(searchEpisode) 集",
                        value: $searchEpisode, in: 1...9999)
                        .accessibilityIdentifier(
                            "danmaku-search-episode")
                    Button {
                        runSearch()
                    } label: {
                        if searchingCandidates {
                            HStack {
                                ProgressView()
                                Text("搜索中…")
                            }
                        } else {
                            Label("搜索弹幕",
                                  systemImage: "magnifyingglass")
                        }
                    }
                    .disabled(searchingCandidates
                              || mountingID != nil
                              || searchName
                                  .trimmingCharacters(
                                      in: .whitespaces)
                                  .isEmpty)
                    .accessibilityIdentifier(
                        "danmaku-search-button")
                    if let searchMessage {
                        Text(searchMessage)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier(
                                "danmaku-search-message")
                    }
                    ForEach(candidates) { candidate in
                        Button {
                            mountCandidate(candidate)
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading,
                                       spacing: 3) {
                                    Text(candidate.title)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    Text(candidateSubtitle(
                                        candidate))
                                        .font(.caption)
                                        .foregroundStyle(
                                            .secondary)
                                        .lineLimit(2)
                                }
                                Spacer()
                                if mountingID == candidate.id {
                                    ProgressView()
                                } else {
                                    Image(systemName:
                                        "text.bubble")
                                        .foregroundStyle(
                                            .secondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(mountingID != nil
                                  || searchingCandidates
                                  || searching)
                        .accessibilityIdentifier(
                            "danmaku-search-result")
                        .accessibilityLabel(
                            "\(candidate.title)，"
                                + candidateSubtitle(candidate))
                    }
                } header: {
                    Text("手动搜索弹幕")
                } footer: {
                    Text("跨所有已启用的弹幕源搜索，点候选即可挂载到当前视频；自动匹配不准时用这里手动选。")
                }
                Section("弹幕显示（字号/透明度/速度）") {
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
                                    Text("预置")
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
                            if !source.builtin {
                                Picker("源类型",
                                       selection: $source.kind) {
                                    ForEach(DanmakuSource
                                        .kindOptions) { option in
                                        Text(option.label)
                                            .tag(option.id)
                                    }
                                }
                                Text(DanmakuSource
                                    .kindOption(source.kind)
                                    .help)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if source.kind != "bilibili" {
                                TextField(
                                    DanmakuSource
                                        .kindOption(source.kind)
                                        .placeholder,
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
                    Text("弹幕源（共 \(store.sources.count) 个，预置也可编辑/删除）")
                } footer: {
                    Text("预置源已定好类型，只需开关或改"
                         + "名称/地址。自动挂载按顺序尝试"
                         + "启用的源，手动搜索会同时搜所有"
                         + "启用源；左滑删除、点右上角编辑可"
                         + "拖动排序，删掉的预置源不会自动"
                         + "回来。导入 TVBox 配置带 danmaku "
                         + "字段时会自动加入。")
                }
                Section("自定义添加") {
                    TextField("源名称", text: $newName)
                    Picker("源类型", selection: $newKind) {
                        ForEach(DanmakuSource
                            .kindOptions) { option in
                            Text(option.label).tag(option.id)
                        }
                    }
                    Text(DanmakuSource.kindOption(newKind).help)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if newKind != "bilibili" {
                        TextField(
                            DanmakuSource.kindOption(newKind)
                                .placeholder,
                            text: $newURL)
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
            .pbGlassList()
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

    private func candidateSubtitle(
        _ candidate: DanmakuCandidate) -> String {
        var parts = [candidate.sourceName,
                     candidate.episodeExplicit
                         ? "第\(candidate.episode)集"
                         : "集数未标明"]
        if let total = candidate.episodeCount, total > 0 {
            parts.append("共\(total)集")
        }
        if let detail = candidate.detail, !detail.isEmpty {
            parts.append(detail)
        }
        return parts.joined(separator: " · ")
    }

    private func runSearch() {
        let query = searchName.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            candidates = []
            searchMessage = "先输入片名再搜索"
            return
        }
        searchingCandidates = true
        searchMessage = nil
        let episode = searchEpisode
        Task {
            let outcome = await store.searchCandidates(
                name: query, episode: episode)
            candidates = outcome.candidates
            var lines = outcome.notices
            if outcome.candidates.isEmpty {
                lines.insert(
                    "没有找到候选弹幕，换个片名或集数再试",
                    at: 0)
            } else {
                lines.insert(
                    "找到 \(outcome.candidates.count) 个候选，点一个挂载",
                    at: 0)
            }
            searchMessage = lines.joined(separator: "\n")
            searchingCandidates = false
        }
    }

    private func mountCandidate(_ candidate: DanmakuCandidate) {
        mountingID = candidate.id
        searchMessage = nil
        Task {
            do {
                // store.mount forces 显示弹幕 on and
                // repairs invisible display settings.
                let count = try await store.mount(
                    candidate,
                    owner: ownerTitle ?? videoTitle)
                searchMessage =
                    DanmakuStore.mountNoticeText(count: count)
                    + "（\(candidate.title) · "
                    + "\(candidate.sourceName)）"
                onMounted?(count)
            } catch {
                searchMessage = "挂载失败："
                    + error.localizedDescription
                    + "，换一个候选试试"
            }
            mountingID = nil
        }
    }

    private func rematch() {
        searching = true
        message = nil
        // Explicitly asking to rematch implies showing
        // the result; autoMount's enabled guard used to
        // turn this into a misleading 没匹配到 when the
        // toggle happened to be off.
        store.enabled = true
        Task {
            store.clear()
            if let name = await store.autoMount(
                videoTitle: videoTitle,
                owner: ownerTitle ?? videoTitle) {
                let count = store.comments.count
                message =
                    DanmakuStore.mountNoticeText(count: count)
                    + "（\(name)）"
                onMounted?(count)
            } else {
                message = "没匹配到弹幕（源未配置或无结果）"
            }
            searching = false
        }
    }
}
