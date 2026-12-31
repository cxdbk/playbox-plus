import Foundation
import CommonCrypto
import CryptoKit

/// 视频源：通用采集客户端（v1.8.39 大改）。
///
/// 采集方式学自开源影视 App / TVBox 生态的通用形态：
/// 苹果CMS（MacCMS）采集接口是事实标准——
///   分类: ?ac=list            -> class[{type_id,type_name}]
///   列表: ?ac=detail&t=<分类>&pg=<页> -> list + pagecount
///   搜索: ?ac=detail&wd=<关键词>
///   详情: ?ac=detail&ids=<vod_id>
/// 播放地址在 vod_play_from/vod_play_url（$$$ 分线路、
/// # 分集、$ 分集名与地址）。TVBox/影视仓配置 JSON 的
/// sites[] 里 type 0/1/4 就是这类采集站，可直接导入。
/// 不再预置任何资源站：用户在左上角选源里添加自己的
/// 采集接口或导入配置。
struct VideoSource: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    /// MacCMS collection API base, e.g.
    /// https://example.com/api.php/provide/vod/
    var apiBase: String
    var enabled: Bool = true
    /// True for the preset family slots (needs user config).
    var preset: Bool = false
    /// maccms | html | txapi | private | js | py
    /// js = CatPaw/TVBox JS spider (index.js URL,
    /// run in JavaScriptCore, see SpiderSources);
    /// py = TVBox .py spider executed by the admin
    /// server. apiBase fragment carries site/ext/md5.
    /// Reverse (same 1.5.2/12 IPA): html families expose
    /// search paths (/?s=, /search?keyword=, /zh/search?q=,
    /// /index.php?search=) + detail pages with m3u8/mp4;
    /// txvlog exposes /txapi/* JSON paths; hongguo/one/
    /// insav need SignV5/AES signing whose keys are not in
    /// strings, so they stay "private" (honest dead-end
    /// until a working collection API is filled in).
    var kind: String = "maccms"
    var note: String = ""

    enum CodingKeys: String, CodingKey {
        case id, name, apiBase, enabled, preset, kind, note
    }
    init(id: UUID = UUID(), name: String, apiBase: String,
         enabled: Bool = true, preset: Bool = false,
         kind: String = "maccms", note: String = "") {
        self.id = id; self.name = name; self.apiBase = apiBase
        self.enabled = enabled; self.preset = preset
        self.kind = kind; self.note = note
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        apiBase = try c.decodeIfPresent(String.self, forKey: .apiBase) ?? ""
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        preset = try c.decodeIfPresent(Bool.self, forKey: .preset) ?? false
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "maccms"
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
    }
}

/// Codable so the 视频源 navigation path can be persisted
/// in SceneStorage and restored after the process is
/// reclaimed in the background (二级界面切别的软件复制
/// 再回来自己退出). The full snapshot (incl. play lines)
/// is stored: detail pages for most source kinds do not
/// refetch lines, so restoring identity alone would land
/// on an empty detail page.
struct SourceVideo: Identifiable, Equatable, Hashable,
                    Codable, Sendable {
    var id: String { "\(sourceID)-\(vodID)" }

    // Identity-only equality/hash: this value IS the
    // navigation route. Synthesized hashing over every
    // field meant a list refresh (poster fallback,
    // remarks, lines arriving) produced a "different"
    // value for the same item, and SwiftUI popped the
    // detail stack back to the grid mid-visit (LTX
    // 点封面进详情取磁链跳回首页）. Snapshot content
    // still travels in the value; only identity
    // decides sameness.
    static func == (lhs: SourceVideo,
                    rhs: SourceVideo) -> Bool {
        lhs.sourceID == rhs.sourceID
            && lhs.vodID == rhs.vodID
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(sourceID)
        hasher.combine(vodID)
    }
    var sourceID: UUID
    var sourceName: String
    var vodID: String
    var title: String
    var poster: String
    /// Second cover URL tried when `poster` fails
    /// (LTX covers live on a static host some nodes
    /// cannot reach; the item's shot image can).
    var posterFallback: String = ""
    var remarks: String
    var year: String
    var area: String
    var typeName: String
    var intro: String
    /// Play lines: line name -> episodes.
    var lines: [PlayLine]
    var sourceKind: String = ""

    enum CodingKeys: String, CodingKey {
        case sourceID, sourceName, vodID, title, poster
        case posterFallback
        case remarks, year, area, typeName, intro, lines
        case sourceKind
    }

    init(sourceID: UUID, sourceName: String, vodID: String,
         title: String, poster: String, remarks: String,
         year: String, area: String, typeName: String,
         intro: String, lines: [PlayLine],
         sourceKind: String = "") {
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.vodID = vodID
        self.title = title
        self.poster = poster
        self.remarks = remarks
        self.year = year
        self.area = area
        self.typeName = typeName
        self.intro = intro
        self.lines = lines
        self.sourceKind = sourceKind
    }

    // Tolerant decode: a path stored by an older build
    // (missing newer fields) must still restore instead
    // of dropping the whole stack. Identity fields
    // (sourceID/vodID/title) stay required.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sourceID = try c.decode(UUID.self, forKey: .sourceID)
        sourceName = try c.decodeIfPresent(
            String.self, forKey: .sourceName) ?? ""
        vodID = try c.decode(String.self, forKey: .vodID)
        title = try c.decode(String.self, forKey: .title)
        poster = try c.decodeIfPresent(
            String.self, forKey: .poster) ?? ""
        posterFallback = try c.decodeIfPresent(
            String.self, forKey: .posterFallback) ?? ""
        remarks = try c.decodeIfPresent(
            String.self, forKey: .remarks) ?? ""
        year = try c.decodeIfPresent(
            String.self, forKey: .year) ?? ""
        area = try c.decodeIfPresent(
            String.self, forKey: .area) ?? ""
        typeName = try c.decodeIfPresent(
            String.self, forKey: .typeName) ?? ""
        intro = try c.decodeIfPresent(
            String.self, forKey: .intro) ?? ""
        lines = try c.decodeIfPresent(
            [PlayLine].self, forKey: .lines) ?? []
        sourceKind = try c.decodeIfPresent(
            String.self, forKey: .sourceKind) ?? ""
    }
}

struct PlayLine: Identifiable, Equatable, Hashable,
                 Codable, Sendable {
    var id: String { name }
    var name: String
    var episodes: [Episode]
}

struct Episode: Identifiable, Equatable, Hashable,
                Codable, Sendable {
    var id: String { url }
    var name: String
    var url: String
}

struct SourceCategory: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
}

/// Playback quality priority (user 2026-12-31:
/// 真播放优先，1080p 就够）: the detail 播放
/// button and quality-variant episode lists pick
/// the highest quality at or under 1080p first
/// (1080 > 720 > 480 …), unknown labels next, and
/// over-cap variants (1440/4K/8K) last — they stay
/// tappable in the grid, they are just never the
/// default. Episode order inside a series line is
/// preserved: sorting only applies where episodes
/// are quality variants of one title (JaponX), and
/// bestEpisode() only scans past the first episode
/// of a line when its episodes look like quality
/// variants, never for 第N集 series.
enum PlaybackQuality {
    static let capHeight = 1080

    /// Pixel height named by a quality label, nil
    /// when the label carries no quality signal.
    /// Fixture-tested.
    static func height(fromLabel label: String)
        -> Int? {
        let text = label.lowercased()
        for (marker, height) in [
            ("4320", 4320), ("8k", 4320),
            ("2160", 2160), ("4k", 2160),
            ("1440", 1440), ("2k", 1440),
            ("1080", 1080), ("720", 720),
            ("576", 576), ("480", 480),
            ("360", 360), ("240", 240),
        ] where text.contains(marker) {
            return height
        }
        if text.contains("fhd")
            || text.contains("full hd")
            || text.contains("fullhd")
            || text.contains("蓝光")
            || text.contains("超清") {
            return 1080
        }
        if text.contains("高清") || text == "hd"
            || text.contains(" hd")
            || text.hasPrefix("hd ") {
            return 720
        }
        if text.contains("标清")
            || text.contains("流畅") {
            return 480
        }
        return nil
    }

    /// Sort rank, lower plays first: at/under cap
    /// by height desc, then unknown, then over cap
    /// by height asc. Fixture-tested.
    static func rank(height: Int?) -> Int {
        guard let height else { return 5_000 }
        if height <= capHeight { return -height }
        return 10_000 + height
    }

    static func rank(label: String) -> Int {
        rank(height: height(fromLabel: label))
    }

    /// Stable quality sort for variant lists
    /// (JaponX qualities). Fixture-tested.
    static func sorted(_ episodes: [Episode])
        -> [Episode] {
        episodes.enumerated().sorted {
            let a = rank(label: $0.element.name)
            let b = rank(label: $1.element.name)
            return a != b ? a < b
                : $0.offset < $1.offset
        }.map(\.element)
    }

    /// A real stream the player can open (direct
    /// http or a placeholder play() resolves in
    /// place), never a magnet/ed2k/cloudlink or a
    /// magnet-fetch placeholder.
    static func isPlayableStream(_ url: String)
        -> Bool {
        let lower = url.lowercased()
        if MagnetLinkEpisodes.isDownloadLink(lower) {
            return false
        }
        return lower.hasPrefix("http://")
            || lower.hasPrefix("https://")
            || lower.hasPrefix("japonx://")
            || lower.hasPrefix("huangguo://")
            || lower.hasPrefix("htmlpage://")
            || lower.hasPrefix("tokendetail://")
    }

    /// The episode the detail 播放 button plays:
    /// best line by quality rank (line name, then
    /// its candidate episode), first episode of a
    /// series line, best variant of a quality-
    /// variant line. nil when the source provides
    /// no playable stream (JavDB/LTX magnet-only).
    /// Fixture-tested.
    static func bestEpisode(
        lines: [PlayLine]) -> Episode? {
        var best: (rank: Int, line: Int,
                   episode: Episode)?
        for (index, line) in lines.enumerated() {
            let playable = line.episodes.filter {
                isPlayableStream($0.url)
            }
            guard let first = playable.first
            else { continue }
            let variants = playable.count > 1
                && playable.filter {
                    height(fromLabel: $0.name) != nil
                }.count >= 2
                && !playable.contains {
                    $0.name.contains("集")
                }
            let candidate = variants
                ? (sorted(playable).first ?? first)
                : first
            let lineRank = min(
                rank(label: line.name),
                rank(label: candidate.name))
            if best == nil
                || lineRank < best!.rank {
                best = (lineRank, index, candidate)
            }
        }
        return best?.episode
    }
}

@MainActor
final class VideoSourceStore: ObservableObject {
    static let shared = VideoSourceStore()
    private static let key = "pb-video-sources-v1"
    private static let deletedKey =
        "pb-deleted-sources-v1"

    // MARK: - Deleted-source tombstones
    //
    // 2026-12-30 device report: 看不了的源清掉又回来.
    // Three resurrection paths existed and none of
    // them remembered a user deletion:
    // 1. preset seed blocks re-inserted a preset
    //    whenever a NEW seed flag shipped (Jable
    //    restore v1.8.183 re-seeded a source the
    //    audit had purged);
    // 2. the admin merge recreated any remote
    //    source missing locally, so deleting a
    //    backend-managed source (LTX/JavDB) lasted
    //    only until the next launch;
    // 3. deleting every source persisted an empty
    //    list, which init read as "fresh install"
    //    and restored all presets.
    // A deletion now records tombstone identity
    // keys; seeds and the admin merge skip anything
    // tombstoned, and only an explicit user re-add
    // (add / config import) clears the tombstone.
    nonisolated static func tombstoneKeys(
        name: String, apiBase: String, kind: String,
        remoteID: String = "") -> Set<String> {
        var keys: Set<String> = []
        let host = URL(string: apiBase)?.host?
            .lowercased() ?? ""
        let bareHost = host.hasPrefix("www.")
            ? String(host.dropFirst(4)) : host
        let cleanName = name.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased()
        if !bareHost.isEmpty {
            // No host-only key: two sources can share
            // a host (custom + preset), and deleting
            // one must not tombstone the other.
            if !cleanName.isEmpty {
                keys.insert(
                    "name:\(cleanName)|host:\(bareHost)")
            }
            if !kind.isEmpty {
                keys.insert(
                    "kind:\(kind.lowercased())"
                    + "|host:\(bareHost)")
            }
        } else if !cleanName.isEmpty {
            keys.insert("name:\(cleanName)")
        }
        if !remoteID.isEmpty {
            keys.insert("remote:\(remoteID)")
        }
        return keys
    }

    nonisolated static func tombstoneKeys(
        for source: VideoSource) -> Set<String> {
        tombstoneKeys(name: source.name,
                      apiBase: source.apiBase,
                      kind: source.kind)
    }

    nonisolated static func isTombstoned(
        name: String, apiBase: String, kind: String,
        remoteID: String = "",
        deletedKeys: Set<String>) -> Bool {
        !tombstoneKeys(name: name, apiBase: apiBase,
                       kind: kind, remoteID: remoteID)
            .isDisjoint(with: deletedKeys)
    }

    nonisolated static func deletedSourceKeys()
        -> Set<String> {
        Set(UserDefaults.standard.stringArray(
            forKey: deletedKey) ?? [])
    }

    private static func saveDeletedSourceKeys(
        _ keys: Set<String>) {
        UserDefaults.standard.set(
            Array(keys).sorted(), forKey: deletedKey)
    }

    static func recordDeleted(_ removed: [VideoSource]) {
        guard !removed.isEmpty else { return }
        var keys = deletedSourceKeys()
        for source in removed {
            keys.formUnion(tombstoneKeys(for: source))
        }
        saveDeletedSourceKeys(keys)
        AppLog.log(
            "sources deleted, tombstoned: "
            + removed.map(\.name).joined(separator: ","),
            category: "sources")
    }

    /// Explicit user re-add wins over the tombstone.
    static func clearTombstones(
        for added: [VideoSource]) {
        guard !added.isEmpty else { return }
        var keys = deletedSourceKeys()
        let before = keys.count
        for source in added {
            keys.subtract(tombstoneKeys(for: source))
        }
        if keys.count != before {
            saveDeletedSourceKeys(keys)
        }
    }

    @Published var sources: [VideoSource] {
        didSet { persist() }
    }

    nonisolated static var isMock: Bool {
        ProcessInfo.processInfo.arguments
            .contains("--uitest-sources")
    }

    private init() {
        _selectedID = Published(initialValue:
            UserDefaults.standard.string(
                forKey: "pb-source-selected")
                .flatMap(UUID.init(uuidString:)))
        if Self.isMock {
            _sources = Published(initialValue: [
                VideoSource(name: "演示源",
                            apiBase: "mock://demo",
                            enabled: true),
            ])
            return
        }
        // A stored list is authoritative even when
        // empty: deleting every source used to read
        // as "fresh install" and restore all presets
        // on the next launch (2026-12-30 report).
        // Only a missing/corrupt store seeds presets.
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let decoded = try? JSONDecoder()
               .decode([VideoSource].self, from: data) {
            let deletedKeys = Self.deletedSourceKeys()
            // v1.8.39: drop the removed preset resource
            // stations and the hongguo SDK source from
            // existing installs; keep user-added sources.
            let removedHosts = ["lziapi.com", "ffzyapi.com",
                "bfzyapi.com", "jszyapi.com",
                "guangsuapi.com", "hongniuzy2.com",
                "apibdzy.com", "moduapi.cc"]
            let merged = decoded.filter { source in
                // v1.8.67: 采集源1/3 removed (device:
                // unplayable / stuttering), keep 采集源2.
                // 2026-12-28 source audit: Perverzija
                // player changed, play resolution only
                // reaches preview clips — preset removed
                // (user-added copies are kept).
                !(source.preset
                  && ["采集源1", "采集源3", "GetAV",
                      "INSAV", "MRDS", "HDDJ",
                      "Perverzija", "SupJav",
                      "ONE", "TXVlog"]
                      .contains(source.name))
                    && source.kind != "hongguo"
                    && source.name != "红果短剧"
                    && !removedHosts.contains {
                        source.apiBase.contains($0)
                    }
                    // User-deleted sources stay deleted
                    // even if a stale copy is still in
                    // the stored list (e.g. an admin
                    // merge from before tombstones).
                    && !Self.isTombstoned(
                        name: source.name,
                        apiBase: source.apiBase,
                        kind: source.kind,
                        deletedKeys: deletedKeys)
            }
            // v1.8.41: seed presets incl. ONE slot
            // once into existing installs (user deletions
            // afterwards are respected via the seed flag).
            var seeded = merged
            if !UserDefaults.standard.bool(
                forKey: "pb-presets-v1844") {
                UserDefaults.standard.set(
                    true, forKey: "pb-presets-v1844")
                for preset in Self.presets where !seeded
                    .contains(where: {
                        $0.name == preset.name
                            || (!$0.apiBase.isEmpty
                                && $0.apiBase == preset.apiBase)
                    }) {
                    seeded.append(preset)
                }
            }
            // v1.8.51: seed Huangguo preset once.
            if !UserDefaults.standard.bool(
                forKey: "pb-huangguo-v1851") {
                UserDefaults.standard.set(
                    true, forKey: "pb-huangguo-v1851")
                if !seeded.contains(where: {
                    $0.name == "黄果" }) {
                    if let preset = Self.presets.first(
                        where: { $0.name == "黄果" }) {
                        seeded.insert(preset, at: 0)
                    }
                }
            }
            // Jable: user asked to add it back as a
            // preset 2026-12-30 with faster playback
            // (parallel host race + stream cache +
            // detail prefetch in JableClient). Seed
            // once into existing installs; this
            // explicit re-add clears any old
            // tombstone, but the flag + tombstone
            // sweep below keep a later user deletion
            // deleted.
            if !UserDefaults.standard.bool(
                forKey: "pb-jable-v2") {
                UserDefaults.standard.set(
                    true, forKey: "pb-jable-v2")
                if !seeded.contains(where: {
                    $0.kind == "jable" }),
                   let preset = Self.presets.first(
                       where: { $0.kind == "jable" }) {
                    Self.clearTombstones(for: [preset])
                    if let idx = seeded.firstIndex(
                        where: { $0.kind == "japonx" }) {
                        seeded.insert(preset, at: idx)
                    } else {
                        seeded.append(preset)
                    }
                }
            }
            // JaponX seed (user-requested 2026-12-29):
            // insert ahead of LTX so existing installs
            // match the fresh-install preset order.
            if !UserDefaults.standard.bool(
                forKey: "pb-japonx-v1") {
                UserDefaults.standard.set(
                    true, forKey: "pb-japonx-v1")
                if !seeded.contains(where: {
                    $0.kind == "japonx" }) {
                    if let preset = Self.presets.first(
                        where: { $0.kind == "japonx" }) {
                        if let idx = seeded.firstIndex(
                            where: { $0.kind == "ltx" }) {
                            seeded.insert(preset, at: idx)
                        } else {
                            seeded.append(preset)
                        }
                    }
                }
            }
            // v1.8.96: seed LTX + JavDB magnet sources
            // once (verification cookies live in
            // Keychain, see MagnetSources).
            // v1.8.111: new flag — the seeded list was
            // never persisted (initial-value assignment
            // skips didSet), so on installs where no
            // source change happened before relaunch the
            // flag was set but LTX/JavDB vanished, verify
            // entry included. Re-seed once and persist.
            if !UserDefaults.standard.bool(
                forKey: "pb-ltx-javdb-v18111") {
                UserDefaults.standard.set(
                    true, forKey: "pb-ltx-javdb-v18111")
                for preset in Self.presets where
                    ["ltx", "javdb"].contains(preset.kind)
                    && !seeded.contains(where: {
                        $0.name == preset.name
                            || $0.kind == preset.kind
                    }) {
                    seeded.append(preset)
                }
            }
            if !UserDefaults.standard.bool(
                forKey: "pb-publicarchive-v1249") {
                UserDefaults.standard.set(
                    true, forKey: "pb-publicarchive-v1249")
                if let preset = Self.presets.first(
                    where: {
                        $0.kind == "publicarchive"
                    }),
                   !seeded.contains(where: {
                       $0.kind == "publicarchive"
                   }) {
                    seeded.insert(preset, at: 0)
                }
            }
            if !UserDefaults.standard.bool(
                forKey: "pb-nasalibrary-v1250") {
                UserDefaults.standard.set(
                    true, forKey: "pb-nasalibrary-v1250")
                if let preset = Self.presets.first(
                    where: {
                        $0.kind == "nasalibrary"
                    }),
                   !seeded.contains(where: {
                       $0.kind == "nasalibrary"
                   }) {
                    let idx = seeded.firstIndex(where: {
                        $0.kind == "publicarchive"
                    }).map { $0 + 1 } ?? 0
                    seeded.insert(preset, at: idx)
                }
            }
            for kind in ["peertube", "wikimedia"]
            where !UserDefaults.standard.bool(
                forKey: "pb-\(kind)-v1256") {
                UserDefaults.standard.set(
                    true, forKey: "pb-\(kind)-v1256")
                if let preset = Self.presets.first(
                    where: { $0.kind == kind }),
                   !seeded.contains(where: {
                       $0.kind == kind
                   }) {
                    seeded.insert(
                        preset,
                        at: min(2, seeded.count))
                }
            }
            // Final tombstone sweep: no seed block
            // above (or added later with a fresh flag)
            // may resurrect a user-deleted source.
            // Re-read keys: the Jable explicit re-add
            // seed above clears its own tombstone.
            let finalDeletedKeys =
                Self.deletedSourceKeys()
            seeded.removeAll { source in
                Self.isTombstoned(
                    name: source.name,
                    apiBase: source.apiBase,
                    kind: source.kind,
                    deletedKeys: finalDeletedKeys)
            }
            _sources = Published(initialValue: seeded)
            // Persist migrations/seeds immediately:
            // initial-value assignment does not fire
            // didSet, so without this the seeded presets
            // (LTX/JavDB included) existed only for one
            // launch while their one-time flags stayed set.
            if let data = try? JSONEncoder()
                .encode(seeded) {
                UserDefaults.standard.set(
                    data, forKey: Self.key)
            }
        } else {
            _sources = Published(initialValue: Self.presets)
        }
    }

    /// Verified collection presets (v1.8.40): each was
    /// curl-checked 2026-12-26 for ac=list categories,
    /// ac=detail list and wd search returning real titles
    /// with m3u8 play URLs and posters. Neutral names;
    /// the removed resource-station batch stays removed.
    /// Candidates that failed verification (dead host,
    /// non-JSON, search unsupported/ignored) are excluded.
    nonisolated static let presets: [VideoSource] = [
        // 公版直链 (2026-12-31): Internet Archive
        // 公版/CC 馆藏, 直链 mp4 真在线播放
        // (优先 ≤1080p), API 实测 200。置顶保证
        // 打开视频源就有能播的。
        VideoSource(
            name: "公版直链",
            apiBase: "https://archive.org",
            enabled: true, preset: true,
            kind: "publicarchive",
            note: "Internet Archive 公版/CC 馆藏，"
                + "直链在线播放（1080p 内优先）"),
        // NASA 影像库 (2026-12-31): 政府公开影像,
        // images-api 公开 API, mp4 直链真在线播放。
        VideoSource(
            name: "NASA 影像",
            apiBase: "https://images-api.nasa.gov",
            enabled: true, preset: true,
            kind: "nasalibrary",
            note: "NASA 公开影像库，mp4 直链在线播放"),
        VideoSource(
            name: "PeerTube 公开",
            apiBase: "https://search.joinpeertube.org",
            enabled: true, preset: true,
            kind: "peertube",
            note: "PeerTube 联邦公开视频，HLS 在线播放"),
        VideoSource(
            name: "Wikimedia 视频",
            apiBase: "https://commons.wikimedia.org",
            enabled: true, preset: true,
            kind: "wikimedia",
            note: "Wikimedia Commons CC/公版视频直链"),
        // Huangguo (v1.8.51, not Hongguo): official
        // site JSON API live-checked 2026-12-26 —
        // category list, search and detail episodes
        // return real data; plaintext play endpoint
        // returns empty video_url (playback moved to
        // an encrypted channel), so resolve surfaces
        // that honestly instead of faking a stream.
        VideoSource(
            name: "黄果",
            apiBase: "https://huangguoai.io",
            enabled: true, preset: true, kind: "huangguo",
            note: "已验证分类/列表/搜索/选集，播放待真机"),
        VideoSource(
            name: "采集源2",
            apiBase: "https://360zy.com/api.php/provide/vod/",
            enabled: true, preset: true),
        // Jable: back as a preset at the user's
        // request 2026-12-30, with playback-speed
        // work in JableClient (parallel apex/www
        // race, working-host memory, resolved-stream
        // cache, detail-page prefetch). Challenge
        // wall still surfaces honestly with the
        // 过验证/换节点 guidance.
        VideoSource(
            name: "Jable",
            apiBase: "https://jable.tv",
            enabled: true, preset: true, kind: "jable",
            note: "在线播放；被拦截时到源管理过验证"
                + "或换节点"),
        // JaponX (user-requested 2026-12-29, live-
        // checked same day): embedded-JSON catalog,
        // 主观视角 (tag 285) is the default category;
        // free items play anonymously, VIP items
        // refuse without login (surfaced honestly).
        VideoSource(
            name: "JaponX",
            apiBase: "https://japonx.net",
            enabled: true, preset: true, kind: "japonx",
            note: "只显示免费片；主观视角·免费置顶，"
                + "免费片可直接播"),
        // ONE: cloud-issued token (v1.8.43 deep-dive).
        // Original strings confirm a gate host pool with
        // /box/api/splash + /v1/one/token; gate requires
        // time(ms)+uuid headers, then a signature check
        // ("违规请求" when unsigned, verified live
        // 2026-12-26). OneCloudClient fetches/caches the
        // cloud token and surfaces the gate message
        // honestly until the sign algorithm is recovered.
        // Original-app families (v1.8.44): each candidate
        // was live-checked 2026-12-26. GetAV behind
        // bot-wall 403 from this network, HDDJ detail
        // pages carry only netdisk links (no stream),
        // TXVlog/INSAV/MRDS need signed/private APIs not
        // recovered. Perverzija verified end to end on
        // 2026-12-26 but its player changed: rechecked
        // 2026-12-28, list/search/detail still 200 yet
        // the player iframe no longer exposes the m3u8
        // loader pattern and the detail-page fallback
        // only reaches ~0.1MB preview clips, so the
        // preset is removed (migration above purges
        // existing preset copies).
        // SupJav rechecked 2026-12-26 and 2026-12-28:
        // homepage, /search?keyword= and detail return
        // 200 with parseable single-quoted video cards;
        // detail pages embed a player iframe. Player
        // host still 403s from the build VM, so playback
        // needs device check. Burst retries draw 502s,
        // so HTML WP/search probes are single/double
        // attempt (see HTMLSourceClient).
        // Jable (v1.8.52): user-supplied XPath config
        // embedded locally in JableClient (no remote
        // config fetch). Config itself parses cleanly;
        // the site 403s / drops connections from the
        // build network (bot wall, checked 2026-12-26),
        // so list/search/play need device verification.
        // LTX (v1.8.96): SSR __LTX_INIT__ JSON list /
        // actor / detail; magnet link gated for
        // anonymous sessions, falls back to the item's
        // JavDB detail page. Verification via 源管理
        // 「过验证」 (cookie saved to Keychain).
        VideoSource(
            name: "LTX",
            apiBase: "https://ltxlib.dpdns.org",
            enabled: true, preset: true, kind: "ltx",
            note: "番号库，磁链经 JavDB 取；被验证拦截时到源管理过验证"),
        // JavDB (v1.8.96): search/latest/detail magnet
        // HTML; needs over18 + verification/login
        // cookie from 源管理「过验证」. Region-blocked
        // nodes rotate mirror domains / custom domain
        // (see JavDBClient in MagnetSources).
        VideoSource(
            name: "JavDB",
            apiBase: "https://javdb.com",
            enabled: true, preset: true, kind: "javdb",
            note: "磁链源，详情点播放取链（JavDB+"
                + "备用源）；版权地区禁止时换节点，"
                + "或在源管理填 JavDB 自定义域名"),
    ]

    private func persist() {
        guard !Self.isMock,
              let data = try? JSONEncoder().encode(sources)
        else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }

    var activeSources: [VideoSource] {
        sources.filter { $0.enabled && !$0.apiBase.isEmpty }
    }

    /// ONE/TXVlog manual token (v1.8.48): user pastes
    /// their own token + interface domain in source
    /// management; token lives only in Keychain.
    nonisolated static func isTokenKind(_ kind: String) -> Bool {
        kind == "one" || kind == "txapi"
    }
    nonisolated static func tokenKey(kind: String) -> String {
        "pb-source-token-\(kind)"
    }
    nonisolated static func manualToken(kind: String) -> String? {
        let value = KeychainStore.get(tokenKey(kind: kind))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }
    func setManualToken(_ raw: String, for source: VideoSource) {
        let token = TokenAPIClient.extractPastedToken(
            raw, kind: source.kind)
        KeychainStore.set(token.isEmpty ? nil : token,
                          forKey: Self.tokenKey(kind: source.kind))
        if !token.isEmpty,
           let index = sources.firstIndex(where: { $0.id == source.id }),
           !sources[index].apiBase.isEmpty {
            sources[index].enabled = true
        }
        objectWillChange.send()
    }
    func clearManualToken(for source: VideoSource) {
        KeychainStore.set(nil, forKey: Self.tokenKey(kind: source.kind))
        objectWillChange.send()
    }
    nonisolated static func isConfigured(_ source: VideoSource) -> Bool {
        if isTokenKind(source.kind) {
            return !source.apiBase.isEmpty
                && manualToken(kind: source.kind) != nil
        }
        return !source.apiBase.isEmpty
    }

    func add(name: String, apiBase: String) {
        let trimmed = apiBase.trimmingCharacters(
            in: .whitespacesAndNewlines)
        // Script URLs added by address become spider
        // sources (.md5 -> sibling index.js, .js -> JS
        // spider, .py -> server-executed spider).
        if let spider = SpiderSources.normalize(trimmed) {
            let added = VideoSource(
                name: name.isEmpty
                    ? (spider.kind == "py"
                        ? "py 源" : "JS 源") : name,
                apiBase: spider.apiBase, enabled: true,
                kind: spider.kind,
                note: spider.kind == "py"
                    ? "py 源在服务器后台执行"
                    : "JS 源本地运行，首次加载下载脚本")
            Self.clearTombstones(for: [added])
            sources.append(added)
            return
        }
        let added = VideoSource(
            name: name.isEmpty ? "自定义源" : name,
            apiBase: trimmed,
            enabled: true)
        Self.clearTombstones(for: [added])
        sources.append(added)
    }

    /// Config import is an explicit user re-add:
    /// it clears tombstones for what it brings in.
    func addImported(_ imported: [VideoSource]) {
        Self.clearTombstones(for: imported)
        sources.append(contentsOf: imported)
    }

    func move(from: IndexSet, to: Int) {
        sources.move(fromOffsets: from, toOffset: to)
    }

    func delete(at offsets: IndexSet) {
        // Tombstone first: seeds / admin merge must
        // not bring a deleted source back on the
        // next launch (2026-12-30 report).
        let removed = offsets.compactMap {
            sources.indices.contains($0)
                ? sources[$0] : nil
        }
        Self.recordDeleted(removed)
        sources.remove(atOffsets: offsets)
    }

    /// Aggregate search: every enabled source in parallel,
    /// failures reported per-source instead of failing all.
    func search(_ keyword: String) async
        -> (results: [SourceVideo], errors: [String]) {
        if Self.isMock {
            return ([Self.mockVideo], [])
        }
        // Expand CatPaw bundle parents first so their
        // child sites are searched (and detail lookup
        // by sourceID works for results).
        for source in activeSources
        where source.kind == "js" {
            _ = await expandBundleIfNeeded(source)
        }
        let active = activeSources
        guard !active.isEmpty else {
            return ([], ["没有已启用的视频源，点左上角选源添加采集接口"])
        }
        return await withTaskGroup(
            of: (Int, [SourceVideo], String?).self
        ) { group in
            for (index, source) in active.enumerated() {
                group.addTask {
                    do {
                        let videos = try await SourceClients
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

    /// Currently browsed source (left-top picker).
    @Published var selectedID: UUID? {
        didSet {
            UserDefaults.standard.set(
                selectedID?.uuidString,
                forKey: "pb-source-selected")
        }
    }
    var currentSource: VideoSource? {
        if let selectedID,
           let found = sources.first(where: {
               $0.id == selectedID && $0.enabled
                   && !$0.apiBase.isEmpty
           }) { return found }
        return activeSources.first
    }

    /// A bare CatPaw bundle source expands into one
    /// child source per site in its /config on first
    /// browse (like 猫爪 importing index.js.md5); the
    /// parent is disabled so aggregate search runs the
    /// children instead of duplicating them. Returns
    /// the first child to browse, or nil when the
    /// script is a single spider / expansion failed.
    private var nonBundleScripts = Set<String>()

    private func expandBundleIfNeeded(
        _ source: VideoSource) async -> VideoSource? {
        guard source.kind == "js",
              let ref = SpiderSources.ref(for: source),
              ref.site == nil,
              !nonBundleScripts.contains(
                  ref.scriptURL.absoluteString)
        else { return nil }
        // Children from an earlier expansion: reuse
        // without another /config dispatch.
        let childPrefix = ref.scriptURL.absoluteString
            + "#site="
        if let existing = sources.first(where: {
            $0.kind == "js"
                && $0.apiBase.hasPrefix(childPrefix)
        }) {
            if let index = sources.firstIndex(where: {
                $0.id == source.id
            }) {
                sources[index].enabled = false
            }
            if selectedID == nil || selectedID == source.id {
                selectedID = existing.id
            }
            return existing
        }
        guard let sites = try? await SpiderSources
                  .sites(source: source),
              !sites.isEmpty
        else {
            nonBundleScripts.insert(
                ref.scriptURL.absoluteString)
            return nil
        }
        var firstChild: VideoSource?
        for site in sites {
            let apiBase = SpiderSources.makeAPIBase(
                scriptURL: ref.scriptURL.absoluteString,
                site: site.api, ext: site.ext,
                md5URL: ref.md5URL?.absoluteString)
            if let existing = sources.first(where: {
                $0.apiBase == apiBase && $0.kind == "js"
            }) {
                if firstChild == nil { firstChild = existing }
                continue
            }
            let child = VideoSource(
                name: site.name, apiBase: apiBase,
                enabled: true, kind: "js",
                note: "CatPaw 站源（\(source.name)）")
            // A deleted bundle child stays deleted;
            // re-expanding the parent must not
            // resurrect it.
            if Self.isTombstoned(
                name: child.name,
                apiBase: child.apiBase,
                kind: child.kind,
                deletedKeys: Self.deletedSourceKeys()) {
                continue
            }
            sources.append(child)
            if firstChild == nil { firstChild = child }
        }
        if let index = sources.firstIndex(where: {
            $0.id == source.id
        }) {
            sources[index].enabled = false
            sources[index].note =
                "已展开 \(sites.count) 个站源，选子源浏览"
        }
        if let firstChild,
           selectedID == nil || selectedID == source.id {
            selectedID = firstChild.id
        }
        return firstChild
    }

    func categories(for source: VideoSource) async
        -> [SourceCategory] {
        if Self.isMock { return Self.mockCategories }
        if SpiderSources.isSpiderKind(source.kind) {
            let effective = await expandBundleIfNeeded(
                source) ?? source
            return await SpiderSources.categories(
                source: effective)
        }
        if Self.isTokenKind(source.kind) {
            return await TokenAPIClient.categories(source: source)
        }
        if source.kind == "publicarchive" {
            return PublicArchiveClient.categories
        }
        if source.kind == "nasalibrary" {
            return NASALibraryClient.categories
        }
        if source.kind == "peertube" {
            return PeerTubeClient.categories
        }
        if source.kind == "wikimedia" {
            return WikimediaClient.categories
        }
        if source.kind == "huangguo" {
            return HuangguoClient.categories
        }
        if source.kind == "jable" {
            return JableClient.categories
        }
        if source.kind == "japonx" {
            return await JaponXClient
                .categories(source: source)
        }
        if source.kind == "ltx" {
            return await LTXClient
                .categories(source: source)
        }
        if source.kind == "javdb" {
            return JavDBClient.categories
        }
        if source.kind == "html" {
            return await HTMLSourceClient
                .categories(source: source)
        }
        return (try? await MacCMSClient
            .categories(source: source)) ?? []
    }

    func list(source: VideoSource, categoryID: String,
              page: Int) async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        if Self.isMock {
            return (Self.mockVideos(categoryID: categoryID),
                    1)
        }
        if SpiderSources.isSpiderKind(source.kind) {
            let effective = await expandBundleIfNeeded(
                source) ?? source
            return try await SpiderSources.list(
                source: effective, categoryID: categoryID,
                page: page)
        }
        if Self.isTokenKind(source.kind) {
            return try await TokenAPIClient.list(
                source: source, categoryID: categoryID,
                page: page)
        }
        if source.kind == "publicarchive" {
            return try await PublicArchiveClient.list(
                source: source, categoryID: categoryID,
                page: page)
        }
        if source.kind == "nasalibrary" {
            return try await NASALibraryClient.list(
                source: source, categoryID: categoryID,
                page: page)
        }
        if source.kind == "peertube" {
            return try await PeerTubeClient.list(
                source: source, categoryID: categoryID,
                page: page)
        }
        if source.kind == "wikimedia" {
            return try await WikimediaClient.list(
                source: source, categoryID: categoryID,
                page: page)
        }
        if source.kind == "huangguo" {
            return try await HuangguoClient.list(
                source: source, categoryID: categoryID,
                page: page)
        }
        if source.kind == "jable" {
            return try await JableClient.list(
                source: source, categoryID: categoryID,
                page: page)
        }
        if source.kind == "japonx" {
            return try await JaponXClient.list(
                source: source, categoryID: categoryID,
                page: page)
        }
        if source.kind == "ltx" {
            return try await LTXClient.list(
                source: source, categoryID: categoryID,
                page: page)
        }
        if source.kind == "javdb" {
            return try await JavDBClient.list(
                source: source, categoryID: categoryID,
                page: page)
        }
        if source.kind == "html" {
            return try await HTMLSourceClient.list(
                source: source, categoryID: categoryID,
                page: page)
        }
        return try await MacCMSClient.list(
            source: source, categoryID: categoryID,
            page: page)
    }

    func detail(for video: SourceVideo) async throws -> SourceVideo {
        // Spider detail must also work when the source
        // row was deleted (favorites): the placeholder
        // episode payload carries the script apiBase.
        if SpiderSources.isSpiderKind(video.sourceKind),
           sources.first(where: {
               $0.id == video.sourceID
           }) == nil,
           let placeholder = video.lines
               .flatMap({ $0.episodes })
               .compactMap({
                   SpiderSources.decodePlaceholder(
                       String($0.url.dropFirst(
                           "htmlpage://".count)))
               }).first {
            let source = VideoSource(
                name: placeholder.sourceName,
                apiBase: placeholder.apiBase,
                kind: placeholder.kind)
            return try await SpiderSources.detail(
                source: source, video: video)
        }
        guard let source = sources.first(where: { $0.id == video.sourceID })
        else { return video }
        if SpiderSources.isSpiderKind(source.kind) {
            return try await SpiderSources.detail(
                source: source, video: video)
        }
        if Self.isTokenKind(source.kind) {
            return try await TokenAPIClient.detail(
                source: source, video: video)
        }
        if source.kind == "publicarchive" {
            return try await PublicArchiveClient
                .detail(source: source, video: video)
        }
        if source.kind == "nasalibrary" {
            return try await NASALibraryClient
                .detail(source: source, video: video)
        }
        if source.kind == "peertube" {
            return try await PeerTubeClient
                .detail(source: source, video: video)
        }
        if source.kind == "wikimedia" {
            return try await WikimediaClient
                .detail(source: source, video: video)
        }
        if source.kind == "huangguo" {
            return try await HuangguoClient.detail(
                source: source, video: video)
        }
        if source.kind == "japonx" {
            return try await JaponXClient.detail(
                source: source, video: video)
        }
        if source.kind == "ltx" {
            return try await LTXClient.detail(
                source: source, video: video)
        }
        if source.kind == "javdb" {
            return try await JavDBClient.detail(
                source: source, video: video)
        }
        return video
    }

    nonisolated static let mockCategories = [
        SourceCategory(id: "1", name: "电影"),
        SourceCategory(id: "2", name: "电视剧"),
        SourceCategory(id: "3", name: "动漫"),
    ]

    nonisolated static func mockVideos(categoryID: String)
        -> [SourceVideo] {
        (1...9).map { index in
            var video = mockVideo
            video.vodID = "\(index)"
            video.title = "演示影片\(index)"
            video.typeName = mockCategories.first {
                $0.id == categoryID
            }?.name ?? "电影"
            return video
        }
    }

    nonisolated static var mockVideo: SourceVideo {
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
                Episode(name: "第2集",
                        url: (sample?.absoluteString ?? "")
                            + "#ep2"),
                Episode(name: "第3集",
                        url: (sample?.absoluteString ?? "")
                            + "#ep3"),
            ])])
    }
}

enum MacCMSClient {
    struct Response: Decodable {
        var code: Int?
        var list: [Item]?
        // JSON key is the Swift keyword `class`; decode it
        // under a safe name (unescaped `decoded.categories`
        // member access does not compile).
        var categories: [CategoryItem]?
        var pagecount: Int?

        enum CodingKeys: String, CodingKey {
            case code, list, pagecount
            case categories = "class"
        }
    }
    struct CategoryItem: Decodable {
        var type_id: FlexibleID?
        var type_name: String?
        var type_pid: FlexibleID?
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

    private static func fetch(
        source: VideoSource, query: String) async throws
        -> Response {
        var base = source.apiBase
        if !base.hasSuffix("/") && !base.contains("?") {
            base += "/"
        }
        let separator = base.contains("?") ? "&" : "?"
        guard let url = URL(
            string: "\(base)\(separator)\(query)")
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
            throw NSError(domain: "MacCMS",
                          code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "HTTP \(http.statusCode)"])
        }
        return try JSONDecoder().decode(
            Response.self, from: data)
    }

    /// ?ac=list -> categories. Some stations (采集源2
    /// verified 2026-12-29) do not aggregate child
    /// content into the parent id, so top-level ids
    /// list empty; expand children as 父·子 and keep
    /// childless top-level categories as-is.
    static func categories(source: VideoSource) async throws
        -> [SourceCategory] {
        let decoded = try await fetch(source: source,
                                      query: "ac=list")
        return expandCategories(decoded.categories ?? [])
    }

    static func expandCategories(
        _ items: [CategoryItem]) -> [SourceCategory] {
        let valid = items.compactMap { item
            -> (id: String, name: String, pid: String)? in
            guard let id = item.type_id?.value,
                  !id.isEmpty,
                  let name = item.type_name,
                  !name.isEmpty
            else { return nil }
            return (id, name,
                    item.type_pid?.value ?? "0")
        }
        let tops = valid.filter { $0.pid == "0" }
        var out: [SourceCategory] = []
        for top in tops {
            let children = valid.filter {
                $0.pid == top.id
            }
            if children.isEmpty {
                out.append(SourceCategory(
                    id: top.id, name: top.name))
            } else {
                out.append(contentsOf: children.map {
                    SourceCategory(
                        id: $0.id,
                        name: "\(top.name)·\($0.name)")
                })
            }
        }
        return out.isEmpty
            ? valid.map {
                SourceCategory(id: $0.id, name: $0.name)
            } : out
    }

    /// ?ac=detail&t=<分类>&pg=<页> -> poster list page.
    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        var query = "ac=detail&pg=\(page)"
        if !categoryID.isEmpty {
            query += "&t=\(categoryID)"
        }
        let decoded = try await fetch(source: source,
                                      query: query)
        return ((decoded.list ?? []).map {
            MacCMSClient.video(from: $0, source: source)
        }, decoded.pagecount ?? page)
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        let encoded = keyword.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? keyword
        let decoded = try await fetch(
            source: source,
            query: "ac=detail&wd=\(encoded)")
        return (decoded.list ?? []).map {
            MacCMSClient.video(from: $0, source: source)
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
                    let pieces = part.split(
                        separator: "$", maxSplits: 1)
                        .map(String.init)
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


enum SourceClients {
    private static func fetch(
        source: VideoSource, query: String) async throws
        -> MacCMSClient.Response {
        var base = source.apiBase
        if !base.hasSuffix("/") && !base.contains("?") {
            base += "/"
        }
        let separator = base.contains("?") ? "&" : "?"
        guard let url = URL(
            string: "\(base)\(separator)\(query)")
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
            throw NSError(domain: "MacCMS",
                          code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "HTTP \(http.statusCode)"])
        }
        return try JSONDecoder().decode(
            MacCMSClient.Response.self, from: data)
    }

    /// ?ac=list -> categories. Some stations (采集源2
    /// verified 2026-12-29) do not aggregate child
    /// content into the parent id, so top-level ids
    /// list empty; expand children as 父·子 and keep
    /// childless top-level categories as-is.
    static func categories(source: VideoSource) async throws
        -> [SourceCategory] {
        let decoded = try await fetch(source: source,
                                      query: "ac=list")
        return expandCategories(decoded.categories ?? [])
    }

    static func expandCategories(
        _ items: [MacCMSClient.CategoryItem]) -> [SourceCategory] {
        let valid = items.compactMap { item
            -> (id: String, name: String, pid: String)? in
            guard let id = item.type_id?.value,
                  !id.isEmpty,
                  let name = item.type_name,
                  !name.isEmpty
            else { return nil }
            return (id, name,
                    item.type_pid?.value ?? "0")
        }
        let tops = valid.filter { $0.pid == "0" }
        var out: [SourceCategory] = []
        for top in tops {
            let children = valid.filter {
                $0.pid == top.id
            }
            if children.isEmpty {
                out.append(SourceCategory(
                    id: top.id, name: top.name))
            } else {
                out.append(contentsOf: children.map {
                    SourceCategory(
                        id: $0.id,
                        name: "\(top.name)·\($0.name)")
                })
            }
        }
        return out.isEmpty
            ? valid.map {
                SourceCategory(id: $0.id, name: $0.name)
            } : out
    }

    /// ?ac=detail&t=<分类>&pg=<页> -> poster list page.
    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        var query = "ac=detail&pg=\(page)"
        if !categoryID.isEmpty {
            query += "&t=\(categoryID)"
        }
        let decoded = try await fetch(source: source,
                                      query: query)
        return ((decoded.list ?? []).map {
            MacCMSClient.video(from: $0, source: source)
        }, decoded.pagecount ?? page)
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        switch source.kind {
        case "publicarchive":
            return try await PublicArchiveClient
                .search(source: source, keyword: keyword)
        case "nasalibrary":
            return try await NASALibraryClient
                .search(source: source, keyword: keyword)
        case "peertube":
            return try await PeerTubeClient
                .search(source: source, keyword: keyword)
        case "wikimedia":
            return try await WikimediaClient
                .search(source: source, keyword: keyword)
        case "js", "py":
            return try await SpiderSources.search(
                source: source, keyword: keyword)
        case "huangguo":
            return try await HuangguoClient
                .search(source: source, keyword: keyword)
        case "jable":
            return try await JableClient
                .search(source: source, keyword: keyword)
        case "japonx":
            return try await JaponXClient
                .search(source: source, keyword: keyword)
        case "ltx":
            return try await LTXClient
                .search(source: source, keyword: keyword)
        case "javdb":
            return try await JavDBClient
                .search(source: source, keyword: keyword)
        case "html":
            return try await HTMLSourceClient
                .search(source: source, keyword: keyword)
        case "one", "txapi":
            return try await TokenAPIClient.search(
                source: source, keyword: keyword)
        default:
            return try await MacCMSClient
                .search(source: source, keyword: keyword)
        }
    }

    /// Browser-like headers + bounded retry: Jable (and
    /// other html sources) intermittently answer 403 to
    /// bare requests; a same-origin Referer, Accept and
    /// Accept-Language plus two retries clears most of
    /// the flaky blocks (device report v1.8.54).
    /// `attempts` caps the retry storm: probe-style
    /// calls (WP REST checks, html search-path sweep)
    /// pass 1-2, because four retries per path drew
    /// 502s from SupJav in the 2026-12-28 audit while
    /// single requests answered 200.
    static func fetchText(_ url: URL,
                          referer: String? = nil,
                          attempts: Int = 4,
                          timeout: TimeInterval = 15)
        async throws -> String {
        let maxAttempts = max(1, attempts)
        var lastError: Error?
        for attempt in 0..<maxAttempts {
            if attempt > 0 {
                try? await Task.sleep(
                    nanoseconds: UInt64(attempt) * 800_000_000)
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = timeout
            req.setValue(
                "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1",
                forHTTPHeaderField: "User-Agent")
            req.setValue(
                "text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8",
                forHTTPHeaderField: "Accept")
            req.setValue("zh-CN,zh;q=0.9,en;q=0.8",
                         forHTTPHeaderField: "Accept-Language")
            req.setValue("document", forHTTPHeaderField:
                            "Sec-Fetch-Dest")
            req.setValue("navigate", forHTTPHeaderField:
                            "Sec-Fetch-Mode")
            req.setValue("same-origin",
                         forHTTPHeaderField: "Sec-Fetch-Site")
            req.setValue("?1", forHTTPHeaderField:
                            "Sec-Fetch-User")
            req.setValue("1", forHTTPHeaderField:
                            "Upgrade-Insecure-Requests")
            // Reuse verification cookies saved via
            // 源管理 → 过验证 (Jable 403s in bursts;
            // a cleared session rides through).
            if let host = url.host,
               let cookie = SiteCookieStore
                   .savedHeader(host: host) {
                req.httpShouldHandleCookies = false
                req.setValue(cookie,
                             forHTTPHeaderField: "Cookie")
            }
            let origin = referer
                ?? url.scheme.map { scheme in
                    "\(scheme)://\(url.host ?? "")/"
                }
            if let origin {
                req.setValue(origin,
                             forHTTPHeaderField: "Referer")
            }
            do {
                let (data, response) = try await URLSession
                    .shared.data(for: req)
                if let http = response as? HTTPURLResponse,
                   let host = url.host {
                    let fields = http.allHeaderFields
                        .reduce(into: [String: String]()) {
                            out, pair in
                            if let key = pair.key as? String,
                               let value = pair.value
                                   as? String {
                                out[key] = value
                            }
                        }
                    SiteCookieStore.absorbResponseCookies(
                        HTTPCookie.cookies(
                            withResponseHeaderFields: fields,
                            for: url),
                        host: host)
                }
                if let http = response as? HTTPURLResponse,
                   http.statusCode != 200 {
                    let error = NSError(
                        domain: "Source",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey:
                            "HTTP \(http.statusCode)"])
                    // Only transient blocks are retried.
                    if [403, 429, 500, 502, 503]
                        .contains(http.statusCode),
                       attempt < maxAttempts - 1 {
                        lastError = error
                        continue
                    }
                    throw error
                }
                return String(data: data, encoding: .utf8)
                    ?? String(decoding: data, as: UTF8.self)
            } catch {
                lastError = error
                if attempt == maxAttempts - 1 {
                    throw error
                }
            }
        }
        throw lastError ?? NSError(
            domain: "Source", code: -1,
            userInfo: [NSLocalizedDescriptionKey: "请求失败"])
    }

    static func baseURL(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !text.hasPrefix("http") { text = "https://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        return URL(string: text)
    }
}

/// ONE cloud-issued token client (v1.8.43).
/// Gate protocol confirmed from original strings and
/// live probes 2026-12-26: gate host pool, paths
/// /box/api/splash and /v1/one/token, required headers
/// time (epoch ms) + uuid; unsigned requests are
/// rejected with a signature-violation message, and
/// token payloads carry token_one/token_txvlog keys.
/// We fetch + cache the cloud token, then call the
/// ONE play API with it when a base is configured;
/// gate rejections surface verbatim, never fake data.
@MainActor
enum OneCloudClient {
    private static var cachedToken: String?
    private static var cachedAt: Date?

    // Full gate pool from the original IPA strings
    // (18 hosts, live-checked 2026-12-28: all answer
    // the signature-violation message unsigned).
    private static let gateHosts = [
        "122.10.20.249",
        "168.76.70.26", "168.76.70.27",
        "168.76.70.28", "168.76.70.29",
        "168.76.70.30",
        "198.44.248.101", "198.44.248.102",
        "202.95.22.200", "202.95.22.201",
        "202.95.22.202", "202.95.22.203",
        "202.95.22.204",
        "38.46.10.2", "38.46.10.3", "38.46.10.4",
        "38.46.10.5", "38.46.10.6",
    ]

    static func cloudToken(key: String = "token_one") async throws -> String {
        if let cachedToken, let cachedAt,
           Date().timeIntervalSince(cachedAt) < 600 {
            return cachedToken
        }
        var lastMessage = "云下发 token 无响应"
        for host in gateHosts {
            for path in ["/v1/one/token",
                         "/box/api/splash"] {
                guard let url = URL(
                    string: "http://\(host):6868\(path)")
                else { continue }
                var req = URLRequest(url: url)
                req.timeoutInterval = 8
                let ms = Int(Date()
                    .timeIntervalSince1970 * 1000)
                req.setValue("\(ms)",
                             forHTTPHeaderField: "time")
                req.setValue(UUID().uuidString,
                             forHTTPHeaderField: "uuid")
                req.setValue("PlayBox/1.5.2",
                             forHTTPHeaderField: "User-Agent")
                guard let (data, _) = try? await URLSession
                    .shared.data(for: req),
                      let obj = try? JSONSerialization
                        .jsonObject(with: data)
                        as? [String: Any]
                else { continue }
                if let msg = obj["msg"] as? String,
                   !msg.isEmpty {
                    lastMessage = msg
                }
                if let token = extractToken(obj, key: key) {
                    cachedToken = token
                    cachedAt = Date()
                    return token
                }
            }
        }
        throw NSError(domain: "ONE", code: -3,
            userInfo: [NSLocalizedDescriptionKey:
                "云下发 token 失败：\(lastMessage)（签名算法未还原）"])
    }

    private static func extractToken(
        _ obj: [String: Any], key: String) -> String? {
        for key in [key, "token"] {
            if let value = obj[key] as? String,
               !value.isEmpty { return value }
        }
        if let data = obj["data"] as? [String: Any] {
            return extractToken(data, key: key)
        }
        if let tokens = obj["tokens"] as? [String: Any] {
            return extractToken(tokens, key: key)
        }
        return nil
    }

    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        _ = try await cloudToken()
        throw NSError(domain: "ONE", code: -4,
            userInfo: [NSLocalizedDescriptionKey:
                "ONE token 已下发，列表接口待域名配置"])
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        _ = try await cloudToken()
        throw NSError(domain: "ONE", code: -4,
            userInfo: [NSLocalizedDescriptionKey:
                "ONE token 已下发，搜索接口待域名配置"])
    }
}


/// Huangguo official-site JSON client (v1.8.51).
/// Verified live 2026-12-26 against huangguoai.io:
///   GET /api/videos/category/{slug}?page&size
///   GET /api/search?q=&page=
///   GET /api/videos/{id}        (episodes[])
///   GET /api/videos/{id}/play?ep=N (video_url may
///   be empty since playback moved to an encrypted
///   channel; empty surfaces as an honest error).
enum HuangguoClient {
    static let categories = [
        SourceCategory(id: "ai-duanju", name: "AI短剧"),
        SourceCategory(id: "ai-manju", name: "AI漫剧"),
    ]

    private static func fetchJSON(
        source: VideoSource, path: String) async throws
        -> [String: Any] {
        guard let base = SourceClients.baseURL(
            source.apiBase),
              let url = URL(string: path,
                            relativeTo: base)
        else {
            throw NSError(domain: "Huangguo", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                            "黄果接口地址无效"])
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("application/json",
                     forHTTPHeaderField: "Accept")
        req.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared
            .data(for: req)
        if let http = response as? HTTPURLResponse,
           http.statusCode != 200 {
            throw NSError(domain: "Huangguo",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey:
                            "黄果接口 HTTP \(http.statusCode)"])
        }
        guard let obj = try JSONSerialization
            .jsonObject(with: data) as? [String: Any]
        else {
            throw NSError(domain: "Huangguo", code: -2,
                userInfo: [NSLocalizedDescriptionKey:
                            "黄果接口返回无法解析"])
        }
        return obj
    }

    static func parseItems(json: [String: Any],
                           source: VideoSource)
        -> [SourceVideo] {
        let data = json["data"] as? [String: Any] ?? [:]
        let items = data["items"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            let id = (item["id"] as? NSNumber)?.stringValue
                ?? (item["video_id"] as? NSNumber)?
                    .stringValue
                ?? item["id"] as? String ?? ""
            let title = item["title"] as? String ?? ""
            guard !id.isEmpty, !title.isEmpty
            else { return nil }
            let count = (item["episode_count"]
                as? NSNumber)?.intValue
                ?? (item["total_episodes"]
                    as? NSNumber)?.intValue ?? 0
            let score = (item["score"] as? NSNumber)?
                .doubleValue ?? 0
            return SourceVideo(
                sourceID: source.id,
                sourceName: source.name, vodID: id,
                title: title,
                poster: item["cover"] as? String ?? "",
                remarks: count > 0 ? "全\(count)集" : "",
                year: score > 0
                    ? String(format: "%.1f分", score) : "",
                area: "", typeName: "黄果",
                intro: item["description"] as? String
                    ?? "",
                lines: [], sourceKind: "huangguo")
        }
    }

    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        let slug = categoryID.isEmpty
            ? "ai-duanju" : categoryID
        let json = try await fetchJSON(
            source: source,
            path: "/api/videos/category/\(slug)?page=\(page)&size=30")
        let videos = parseItems(json: json, source: source)
        let pagination = (json["data"] as? [String: Any])?[
            "pagination"] as? [String: Any]
        let pages = (pagination?["page_count"]
            as? NSNumber)?.intValue
            ?? (pagination?["pages"] as? NSNumber)?
                .intValue
            ?? (videos.count >= 30 ? page + 1 : page)
        return (videos, max(pages, page))
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        let q = keyword.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed)
            ?? keyword
        let json = try await fetchJSON(
            source: source,
            path: "/api/search?q=\(q)&page=1")
        return parseItems(json: json, source: source)
    }

    static func detail(source: VideoSource,
                       video: SourceVideo) async throws
        -> SourceVideo {
        let json = try await fetchJSON(
            source: source,
            path: "/api/videos/\(video.vodID)")
        return applyDetail(json: json, to: video)
    }

    static func applyDetail(json: [String: Any],
                            to video: SourceVideo)
        -> SourceVideo {
        var result = video
        let data = json["data"] as? [String: Any] ?? [:]
        if let intro = data["description"] as? String,
           !intro.isEmpty { result.intro = intro }
        let episodes = (data["episodes"]
            as? [[String: Any]] ?? []).compactMap {
            item -> Episode? in
            guard let ep = (item["ep_num"] as? NSNumber)?
                .intValue else { return nil }
            return Episode(
                name: "第\(ep)集",
                url: "huangguo://\(video.vodID)/\(ep)")
        }
        if !episodes.isEmpty {
            result.lines = [PlayLine(
                name: "黄果", episodes: episodes)]
        }
        return result
    }

    /// huangguo://<vodID>/<ep> -> stream URL.
    /// Plaintext /play returns empty video_url since
    /// 2026-11-09; playback moved to the dx150-edge-v1
    /// encrypted channel (protocol documented by the
    /// open-source huangguo-web project, verified live
    /// 2026-12-26: full-length m3u8 returned).
    /// Handshake: ECDH P-256 -> HKDF-SHA256 dual
    /// AES-GCM keys -> encrypted inner HTTP packet
    /// POST /api/videos/{id}/episodes/{ep}/playback,
    /// stream at data.streams.main.
    static func resolve(source: VideoSource,
                        placeholder: String) async throws
        -> URL {
        let parts = placeholder
            .dropFirst("huangguo://".count)
            .split(separator: "/")
        guard parts.count == 2 else {
            throw NSError(domain: "Huangguo", code: -3,
                userInfo: [NSLocalizedDescriptionKey:
                            "黄果选集地址无效"])
        }
        if let url = try? await resolveViaDx(
            source: source, id: String(parts[0]),
            ep: String(parts[1])) {
            return url
        }
        // Plaintext fallback (older mirrors).
        let json = try await fetchJSON(
            source: source,
            path: "/api/videos/\(parts[0])/play?ep=\(parts[1])")
        let data = json["data"] as? [String: Any] ?? [:]
        for key in ["video_url", "video_url_hevc"] {
            if let raw = data[key] as? String,
               raw.hasPrefix("http"),
               let url = URL(string: raw) {
                return url
            }
        }
        throw NSError(domain: "Huangguo", code: -4,
            userInfo: [NSLocalizedDescriptionKey:
                "黄果播放地址解析失败，请稍后重试"])
    }

    private static func b64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func unb64url(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }

    private static func postJSON(
        source: VideoSource, path: String,
        object: [String: Any]) async throws
        -> [String: Any] {
        guard let base = SourceClients.baseURL(
            source.apiBase),
              let url = URL(string: path, relativeTo: base)
        else {
            throw NSError(domain: "Huangguo", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                            "黄果接口地址无效"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json",
                     forHTTPHeaderField: "Content-Type")
        req.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONSerialization.data(
            withJSONObject: object)
        let (data, response) = try await URLSession.shared
            .data(for: req)
        if let http = response as? HTTPURLResponse,
           http.statusCode != 200 {
            throw NSError(domain: "Huangguo",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey:
                    "黄果加密通道 HTTP \(http.statusCode)"])
        }
        guard let obj = try JSONSerialization
            .jsonObject(with: data) as? [String: Any]
        else {
            throw NSError(domain: "Huangguo", code: -2,
                userInfo: [NSLocalizedDescriptionKey:
                            "黄果加密通道返回无法解析"])
        }
        return obj
    }

    private static func resolveViaDx(
        source: VideoSource, id: String, ep: String)
        async throws -> URL {
        let priv = P256.KeyAgreement.PrivateKey()
        let hello = try await postJSON(
            source: source, path: "/api/playback/request",
            object: ["v": 1, "type": "hello",
                     "client_pub": b64url(
                        priv.publicKey
                            .x963Representation)])
        guard let serverPubRaw = hello["server_pub"]
                as? String,
              let serverPubData = unb64url(serverPubRaw),
              let saltRaw = hello["salt"] as? String,
              let salt = unb64url(saltRaw),
              let site = hello["site"] as? String,
              let kid = hello["kid"] as? String,
              let sid = hello["sid"] as? String,
              let serverTime = (hello["server_time"]
                as? NSNumber)?.intValue
        else {
            throw NSError(domain: "Huangguo", code: -5,
                userInfo: [NSLocalizedDescriptionKey:
                            "黄果加密通道握手失败"])
        }
        let serverPub = try P256.KeyAgreement.PublicKey(
            x963Representation: serverPubData)
        let shared = try priv.sharedSecretFromKeyAgreement(
            with: serverPub)
        let info = ["dx150-edge-v1", "playback", site,
                    kid, sid].joined(separator: "\n")
        let reqKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: salt,
            sharedInfo: Data((info + "\nreq").utf8),
            outputByteCount: 32)
        let resKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: salt,
            sharedInfo: Data((info + "\nres").utf8),
            outputByteCount: 32)
        let seq = 1
        var nonceData = Data(count: 12)
        nonceData[11] = UInt8(seq)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let packet: [String: Any] = ["request": [
            "method": "POST",
            "path": "/api/videos/\(id)/episodes/\(ep)/playback",
            "body": Data("{}".utf8)
                .base64EncodedString(),
            "content_type": "application/json",
            "visitor_id": "",
        ]]
        let plainReq = try JSONSerialization.data(
            withJSONObject: packet)
        let sealed = try AES.GCM.seal(
            plainReq, using: reqKey, nonce: nonce,
            authenticating: Data(
                (info + "\nreq\n\(seq)\n\(serverTime)")
                    .utf8))
        let call = try await postJSON(
            source: source, path: "/api/playback/request",
            object: ["v": 1, "type": "call", "kid": kid,
                     "sid": sid, "seq": seq,
                     "ts": serverTime,
                     "ciphertext": b64url(
                        sealed.ciphertext + sealed.tag)])
        guard let ctRaw = call["ciphertext"] as? String,
              let ct = unb64url(ctRaw), ct.count > 16
        else {
            throw NSError(domain: "Huangguo", code: -6,
                userInfo: [NSLocalizedDescriptionKey:
                            "黄果加密通道无响应"])
        }
        let box = try AES.GCM.SealedBox(
            nonce: nonce,
            ciphertext: ct.dropLast(16),
            tag: ct.suffix(16))
        let plainRes = try AES.GCM.open(
            box, using: resKey,
            authenticating: Data(
                (info + "\nres\n\(seq)\n\(serverTime)")
                    .utf8))
        guard let inner = try JSONSerialization
                .jsonObject(with: plainRes)
                as? [String: Any],
              let bodyRaw = inner["body"] as? String,
              let bodyData = Data(
                base64Encoded: bodyRaw),
              let body = try JSONSerialization
                .jsonObject(with: bodyData)
                as? [String: Any],
              let data = body["data"] as? [String: Any],
              let streams = data["streams"]
                as? [String: Any]
        else {
            throw NSError(domain: "Huangguo", code: -7,
                userInfo: [NSLocalizedDescriptionKey:
                            "黄果播放响应无法解析"])
        }
        for key in ["main", "hevc", "preview"] {
            if let raw = streams[key] as? String,
               raw.hasPrefix("http"),
               let url = URL(string: raw) {
                return url
            }
        }
        throw NSError(domain: "Huangguo", code: -8,
            userInfo: [NSLocalizedDescriptionKey:
                        "黄果未返回播放地址"])
    }
}

/// Jable client (v1.8.52): the user-supplied XPath
/// config embedded locally — categories, list/search
/// URL templates, card fields and the play regex are
/// compiled in, so nothing is fetched from the remote
/// config repo at runtime and deleting that repo does
/// not break the source.
/// Config semantics: categories 最近更新/全新上市 with
/// {pg} pagination; search via the async block URL;
/// cards are .video-img-box (h6/a title+link,
/// img data-src poster, span.label remarks); detail
/// pages carry hlsUrl = '<m3u8>' (play_regex), which
/// HTMLSourceClient.resolveStream already extracts.
/// Live check 2026-12-26 from the build network: the
/// site answers 403 / drops connections (bot wall),
/// so on-device verification is still pending.
enum JableClient {
    static let categories = [
        SourceCategory(id: "latest-updates",
                       name: "最近更新"),
        SourceCategory(id: "new-release",
                       name: "全新上市"),
    ]

    /// Hosts raced in parallel: last working host
    /// first, then the configured address (user may
    /// fill a working mirror in 源管理）, then
    /// www/apex variants. Playback-speed work
    /// 2026-12-30: the old path tried hosts
    /// sequentially, each with fetchText's 4
    /// attempts + backoff, so one blocked host cost
    /// ~30s before the working one was even tried.
    /// Now both hosts race single-attempt with an
    /// 8s timeout, first valid page wins and the
    /// loser is cancelled; one short second wave
    /// covers 403 bursts.
    private static let workingHostKey =
        "pb-jable-working-host"
    static var workingHost: String? {
        get {
            UserDefaults.standard.string(
                forKey: workingHostKey)
        }
        set {
            if let newValue, !newValue.isEmpty {
                UserDefaults.standard.set(
                    newValue, forKey: workingHostKey)
            } else {
                UserDefaults.standard.removeObject(
                    forKey: workingHostKey)
            }
        }
    }

    static func candidateBases(
        source: VideoSource,
        workingHost: String? = nil) -> [URL] {
        var hosts: [String] = []
        if let workingHost, !workingHost.isEmpty {
            hosts.append(workingHost)
        }
        if let host = SourceClients
            .baseURL(source.apiBase)?.host {
            hosts.append(host)
            hosts.append(host.hasPrefix("www.")
                ? String(host.dropFirst(4))
                : "www." + host)
        }
        hosts += ["jable.tv", "www.jable.tv"]
        var seen = Set<String>()
        return hosts.compactMap { host in
            guard seen.insert(host).inserted else {
                return nil
            }
            return URL(string: "https://\(host)")
        }
    }

    /// One parallel wave over `bases`; first page
    /// passing `accept` wins, losers cancelled.
    private static func raceFetch(
        bases: [URL], path: String,
        accept: @escaping @Sendable (String) -> Bool)
        async -> (html: String, base: URL)? {
        await withTaskGroup(
            of: (String, URL)?.self
        ) { group in
            for base in bases {
                group.addTask {
                    guard let url = URL(
                        string: base.absoluteString
                            + path),
                          let html = try? await
                              SourceClients.fetchText(
                                  url,
                                  referer: base
                                      .absoluteString
                                      + "/",
                                  attempts: 1,
                                  timeout: 8),
                          accept(html)
                    else { return nil }
                    return (html, base)
                }
            }
            while let result = await group.next() {
                if let result {
                    group.cancelAll()
                    return (result.0, result.1)
                }
            }
            return nil
        }
    }

    static func fetchPage(
        source: VideoSource, path: String)
        async throws -> (html: String, base: URL) {
        let bases = candidateBases(
            source: source, workingHost: workingHost)
        // A lander/challenge shell is not a listing.
        let accept: @Sendable (String) -> Bool = {
            $0.contains("video-img-box")
                || $0.contains("/videos/")
        }
        if let hit = await raceFetch(
            bases: bases, path: path, accept: accept) {
            workingHost = hit.base.host
            return hit
        }
        // 403s come in bursts: one short second wave
        // after a breath, still parallel.
        try? await Task.sleep(
            nanoseconds: 600_000_000)
        if let hit = await raceFetch(
            bases: bases, path: path, accept: accept) {
            workingHost = hit.base.host
            return hit
        }
        throw NSError(
            domain: "Jable", code: 403,
            userInfo: [NSLocalizedDescriptionKey:
                "Jable 被拦截（403，双域名并行重试"
                + "仍失败）：请到源管理对 Jable 点"
                + "「过验证」保存 cookie 后重试，"
                + "或换一个节点再试。"])
    }

    // MARK: Playback resolve (cached + raced)

    /// Resolved-stream cache: detail-page prefetch
    /// warms it, so tapping 播放 starts the player
    /// immediately instead of re-fetching the
    /// detail page. Signed CDN URLs expire, hence
    /// the short TTL.
    private static let streamCacheLock = NSLock()
    private static var streamCache:
        [String: (url: URL, at: Date)] = [:]
    static let streamCacheTTL: TimeInterval = 600

    static func cachedStream(
        page: String, now: Date = Date()) -> URL? {
        streamCacheLock.lock()
        defer { streamCacheLock.unlock() }
        guard let hit = streamCache[page],
              now.timeIntervalSince(hit.at)
                  < streamCacheTTL
        else { return nil }
        return hit.url
    }

    static func storeStream(
        _ url: URL, page: String,
        now: Date = Date()) {
        streamCacheLock.lock()
        defer { streamCacheLock.unlock() }
        if streamCache.count > 64 {
            streamCache.removeAll()
        }
        streamCache[page] = (url, now)
    }

    /// Drop any cached stream for a page. Called
    /// when a resolve fails so a stale/expired
    /// entry can never be served again — the
    /// next tap re-resolves from the network.
    static func invalidateStream(page: String) {
        streamCacheLock.lock()
        defer { streamCacheLock.unlock() }
        streamCache.removeValue(forKey: page)
    }

    /// In-flight resolves by page, so the detail
    /// prefetch and a play tap (or double taps)
    /// share ONE race instead of firing parallel
    /// duplicate fetches at a bot-walled host —
    /// duplicates both slowed the winner and
    /// raised the 403 rate. Guarded by
    /// streamCacheLock; the creator removes its
    /// entry (token-matched), joiners only await.
    private static var inFlightStreams:
        [String: (id: UUID, task: Task<URL, Error>)] = [:]

    /// Detail page -> HLS stream, racing apex/www
    /// variants of the page host in parallel
    /// (single attempt, 8s) and caching the winner.
    /// Concurrent callers for the same page join
    /// the one in-flight resolve (prefetch + play
    /// tap); a failure invalidates any cached
    /// entry so the next tap re-resolves fresh.
    static func resolveStream(
        page: String) async throws -> URL {
        if let cached = cachedStream(page: page) {
            return cached
        }
        streamCacheLock.lock()
        if let inFlight = inFlightStreams[page] {
            streamCacheLock.unlock()
            return try await inFlight.task.value
        }
        let id = UUID()
        let task = Task<URL, Error> {
            try await resolveStreamUncached(page: page)
        }
        inFlightStreams[page] = (id, task)
        streamCacheLock.unlock()
        defer {
            streamCacheLock.lock()
            if inFlightStreams[page]?.id == id {
                inFlightStreams.removeValue(forKey: page)
            }
            streamCacheLock.unlock()
        }
        do {
            return try await task.value
        } catch {
            invalidateStream(page: page)
            throw error
        }
    }

    private static func resolveStreamUncached(
        page: String) async throws -> URL {
        guard let pageURL = URL(string: page),
              let host = pageURL.host
        else {
            throw NSError(
                domain: "Jable", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                               "Jable 详情地址无效"])
        }
        var hosts = [host,
                     host.hasPrefix("www.")
                         ? String(host.dropFirst(4))
                         : "www." + host]
        if let workingHost,
           !hosts.contains(workingHost) {
            hosts.insert(workingHost, at: 0)
        }
        let path = pageURL.path.isEmpty
            ? "/" : pageURL.path
        let bases = hosts.compactMap {
            URL(string: "https://\($0)")
        }
        // Race result also carries the first page
        // HTML that arrived without a stream, so
        // the iframe fallback below reuses it
        // instead of refetching.
        typealias RaceHit = (stream: URL?,
                             html: String?,
                             base: URL)
        let raced: RaceHit? = await withTaskGroup(
            of: RaceHit?.self
        ) { group in
            for base in bases {
                group.addTask {
                    guard let url = URL(
                        string: base.absoluteString
                            + path),
                          let html = try? await
                              SourceClients.fetchText(
                                  url,
                                  referer: base
                                      .absoluteString
                                      + "/",
                                  attempts: 1,
                                  timeout: 8)
                    else { return nil }
                    return (HTMLSourceClient
                                .extractStream(
                                    html: html,
                                    base: url),
                            html, base)
                }
            }
            var pageOnly: RaceHit?
            while let result = await group.next() {
                guard let result else { continue }
                if result.stream != nil {
                    group.cancelAll()
                    return result
                }
                if pageOnly == nil { pageOnly = result }
            }
            return pageOnly
        }
        if let stream = raced?.stream {
            workingHost = raced?.base.host ?? host
            storeStream(stream, page: page)
            return stream
        }
        // Race found no hlsUrl. Bounded iframe
        // fallback on the HTML already fetched
        // (single attempt, 8s) — NOT the generic
        // HTMLSourceClient.resolveStream, whose
        // fetchText defaults (4 attempts x 15s,
        // twice with the iframe) turned a dead
        // race into a ~2min spinner. Worst case
        // here is now ~8s race + ~8s iframe.
        if let html = raced?.html,
           let base = raced?.base,
           let iframe = HTMLSourceClient.firstMatch(
               "<iframe[^>]*src=[\"']([^\"']+)[\"']",
               in: html) {
            let normalized = iframe.hasPrefix("//")
                ? "https:" + iframe : iframe
            if let iframeURL = URL(
                string: normalized, relativeTo: base)?
                .absoluteURL,
               let playerHTML = try? await
                   SourceClients.fetchText(
                       iframeURL,
                       referer: page,
                       attempts: 1, timeout: 8),
               let stream = HTMLSourceClient
                   .extractStream(html: playerHTML,
                                  base: iframeURL) {
                workingHost = base.host ?? host
                storeStream(stream, page: page)
                return stream
            }
        }
        if raced?.html != nil {
            throw NSError(
                domain: "Jable", code: -2,
                userInfo: [NSLocalizedDescriptionKey:
                    "Jable 详情页没找到播放地址"
                    + "（可能需登录/过验证）"])
        }
        throw NSError(
            domain: "Jable", code: 403,
            userInfo: [NSLocalizedDescriptionKey:
                "Jable 被拦截（双域名并行仍失败）："
                + "请到源管理对 Jable 点「过验证」"
                + "保存 cookie 后重试，或换一个节点"
                + "再试。"])
    }

    /// Warm the stream cache from the detail page
    /// (fire-and-forget; failure stays silent, the
    /// play tap resolves again and reports).
    static func prefetchStream(page: String) {
        guard cachedStream(page: page) == nil
        else { return }
        Task.detached(priority: .utility) {
            _ = try? await resolveStream(page: page)
        }
    }

    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        let slug = categories.contains {
            $0.id == categoryID
        } ? categoryID : "latest-updates"
        let (html, base) = try await fetchPage(
            source: source,
            path: "/\(slug)/\(max(page, 1))/")
        let videos = parseCards(html: html, base: base,
                                source: source)
        return (videos, videos.isEmpty ? page : page + 1)
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        let wd = keyword.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed)
            ?? keyword
        let path = "/search/\(wd)/?mode=async"
            + "&function=get_block"
            + "&block_id=list_videos_videos_list_search_result"
            + "&q=\(wd)&sort_by=&from_videos=01"
            + "&from_albums=01"
        let (html, base) = try await fetchPage(
            source: source, path: path)
        return parseCards(html: html, base: base,
                          source: source)
    }

    /// .video-img-box cards: h6/a title+link, the
    /// nearest preceding img data-src is the poster,
    /// span.label is the remarks badge.
    static func parseCards(html: String, base: URL,
                           source: VideoSource)
        -> [SourceVideo] {
        let pattern = "<h6[^>]*>\\s*<a[^>]+href=[\"']"
            + "([^\"']+)[\"'][^>]*>(.*?)</a>"
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive,
                      .dotMatchesLineSeparators])
        else { return [] }
        let ns = html as NSString
        var seen = Set<String>()
        var out: [SourceVideo] = []
        for match in regex.matches(
            in: html,
            range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges > 2 else { continue }
            let href = ns.substring(
                with: match.range(at: 1))
            let title = MacCMSClient.stripHTML(
                ns.substring(with: match.range(at: 2)))
                .trimmingCharacters(
                    in: .whitespacesAndNewlines)
            guard title.count >= 2,
                  let detail = URL(string: href,
                                     relativeTo: base)?
                      .absoluteURL,
                  !seen.contains(detail.absoluteString)
            else { continue }
            seen.insert(detail.absoluteString)
            // Poster/label live in the same card, just
            // before the h6 title.
            let start = max(0, match.range.location - 3000)
            let window = ns.substring(with: NSRange(
                location: start,
                length: match.range.location - start))
            let poster = lastMatch(
                "data-src=[\"']([^\"']+)[\"']",
                in: window) ?? ""
            let remarks = lastMatch(
                "<span[^>]*class=[\"'][^\"']*label[^\"']*"
                    + "[\"'][^>]*>([^<]+)</span>",
                in: window) ?? ""
            out.append(SourceVideo(
                sourceID: source.id,
                sourceName: source.name,
                vodID: detail.absoluteString,
                title: title, poster: poster,
                remarks: remarks.trimmingCharacters(
                    in: .whitespacesAndNewlines),
                year: "", area: "", typeName: "Jable",
                intro: "",
                lines: [PlayLine(name: "在线播放",
                                 episodes: [
                    Episode(name: "播放",
                            url: "htmlpage://"
                                + detail.absoluteString),
                ])],
                sourceKind: "jable"))
            if out.count >= 60 { break }
        }
        return out
    }
    static func lastMatch(_ pattern: String,
                          in text: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive])
        else { return nil }
        let ns = text as NSString
        guard let match = regex.matches(
            in: text,
            range: NSRange(location: 0, length: ns.length))
            .last, match.numberOfRanges > 1
        else { return nil }
        return ns.substring(with: match.range(at: 1))
    }
}

/// Generic HTML-site source: search-path patterns and
/// detail-page stream extraction confirmed from the
/// original app's strings. User supplies the site base.
enum HTMLSourceClient {
    static let searchPaths = [
        "/search?keyword=", "/zh/search?q=", "/?s=",
        "/index.php?search=", "/search/",
    ]

    /// WordPress REST categories; non-WP html sites
    /// get no categories. WP probes are single-attempt:
    /// retrying a 502-ing WP endpoint only deepens the
    /// rate limit (SupJav, 2026-12-28 audit).
    static func categories(source: VideoSource) async
        -> [SourceCategory] {
        guard let base = SourceClients.baseURL(source.apiBase),
              let url = URL(string: base.absoluteString
                + "/wp-json/wp/v2/categories?per_page=50&orderby=count&order=desc"),
              let text = try? await SourceClients
                  .fetchText(url, attempts: 1),
              let data = text.data(using: .utf8),
              let items = try? JSONSerialization
                .jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        return items.compactMap { item in
            guard let id = item["id"] as? Int,
                  let name = item["name"] as? String,
                  !name.isEmpty,
                  ((item["count"] as? Int) ?? 0) > 0
            else { return nil }
            return SourceCategory(
                id: String(id),
                name: MacCMSClient.stripHTML(name))
        }
    }

    /// WP REST post list -> poster grid page; falls back
    /// to homepage anchor parsing for non-WP sites.
    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        guard let base = SourceClients.baseURL(source.apiBase)
        else {
            throw NSError(domain: "Source", code: -1,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "站点地址无效"])
        }
        var path = "/wp-json/wp/v2/posts?per_page=24&page=\(page)&_fields=link,title"
        if !categoryID.isEmpty {
            path += "&categories=\(categoryID)"
        }
        if let url = URL(string: base.absoluteString + path),
           let text = try? await SourceClients
                  .fetchText(url, attempts: 1),
           let data = text.data(using: .utf8),
           let items = try? JSONSerialization
               .jsonObject(with: data) as? [[String: Any]],
           !items.isEmpty {
            return (items.compactMap {
                wpVideo(from: $0, source: source)
            }, page + 1)
        }
        let html = try await SourceClients.fetchText(base)
        return (parseSearch(html: html, base: base,
                            source: source), 1)
    }

    static func wpVideo(from item: [String: Any],
                        source: VideoSource) -> SourceVideo? {
        let link = (item["link"] as? String)
            ?? (item["url"] as? String) ?? ""
        let title = ((item["title"] as? [String: Any])?["rendered"]
            as? String) ?? (item["title"] as? String) ?? ""
        let clean = MacCMSClient.stripHTML(title)
        guard link.hasPrefix("http"), clean.count >= 2
        else { return nil }
        return SourceVideo(
            sourceID: source.id, sourceName: source.name,
            vodID: link, title: clean, poster: "",
            remarks: "", year: "", area: "",
            typeName: "", intro: "",
            lines: [PlayLine(name: "在线播放", episodes: [
                Episode(name: "播放",
                        url: "htmlpage://" + link),
            ])])
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        guard let base = SourceClients.baseURL(source.apiBase)
        else {
            throw NSError(domain: "Source", code: -1,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "站点地址无效"])
        }
        let encoded = keyword.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? keyword
        if let url = URL(string: base.absoluteString
            + "/wp-json/wp/v2/search?search=" + encoded
            + "&per_page=24"),
           let text = try? await SourceClients
                  .fetchText(url, attempts: 1),
           let data = text.data(using: .utf8),
           let items = try? JSONSerialization
               .jsonObject(with: data) as? [[String: Any]] {
            let videos = items.compactMap {
                wpVideo(from: $0, source: source)
            }
            if !videos.isEmpty { return videos }
        }
        var lastError: Error?
        for path in searchPaths {
            guard let url = URL(
                string: base.absoluteString + path + encoded)
            else { continue }
            do {
                let html = try await SourceClients
                    .fetchText(url, attempts: 2)
                let videos = parseSearch(html: html, base: base,
                                         source: source)
                if !videos.isEmpty { return videos }
            } catch { lastError = error }
        }
        if let lastError { throw lastError }
        return []
    }

    /// Anchors wrapping a poster/title -> result rows.
    static func parseSearch(html: String, base: URL,
                            source: VideoSource)
        -> [SourceVideo] {
        var seen = Set<String>()
        var out: [SourceVideo] = []
        let pattern =
            "<a[^>]+href=[\"']([^\"']+)[\"'][^>]*>(.*?)</a>"
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive, .dotMatchesLineSeparators])
        else { return [] }
        let ns = html as NSString
        for match in regex.matches(
            in: html, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges > 2 else { continue }
            let href = ns.substring(with: match.range(at: 1))
            let inner = ns.substring(with: match.range(at: 2))
            guard href.contains("/video") || href.contains("/videos")
                    || href.contains("/detail")
                    || href.contains("/archives")
                    || href.contains("/play")
                    || inner.contains("<img")
            else { continue }
            guard let detail = URL(string: href, relativeTo: base)?
                .absoluteURL, !seen.contains(detail.absoluteString)
            else { continue }
            let title = firstMatch(
                "title=[\"']([^\"']+)[\"']", in: inner)
                ?? firstMatch("alt=[\"']([^\"']+)[\"']",
                              in: inner)
                ?? MacCMSClient.stripHTML(inner)
            let clean = title.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard clean.count >= 2 else { continue }
            seen.insert(detail.absoluteString)
            let poster = firstMatch(
                "(?:data-src|src)=[\"']([^\"']+\\.(?:jpg|jpeg|png|webp)[^\"']*)[\"']",
                in: inner) ?? ""
            out.append(SourceVideo(
                sourceID: source.id, sourceName: source.name,
                vodID: detail.absoluteString, title: clean,
                poster: poster, remarks: "", year: "",
                area: "", typeName: "", intro: "",
                lines: [PlayLine(name: "在线播放", episodes: [
                    Episode(name: "播放",
                            url: "htmlpage://" + detail.absoluteString),
                ])]))
            if out.count >= 40 { break }
        }
        return out
    }

    /// Detail page -> direct stream (m3u8 preferred).
    /// Spider episode placeholders ride this same
    /// htmlpage:// path (Views unchanged) and dispatch
    /// to spider play() resolution.
    static func resolveStream(page: String) async throws -> URL {
        if page.hasPrefix(SpiderSources.placeholderPrefix) {
            return try await SpiderSources
                .resolvePlaceholder(page)
        }
        guard let url = URL(string: page) else {
            throw NSError(domain: "Source", code: -1,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "详情地址无效"])
        }
        let html = try await SourceClients.fetchText(url)
        // Player-iframe sites (pattern verified on
        // Perverzija until its 2026-12-28 player change
        // removed it; kept for other html sources): the
        // detail page embeds a player whose script holds
        // video_id + m3u8_loader_url; stream is their
        // concatenation. Preview mp4s in the page are
        // ignored on purpose.
        if let iframe = firstMatch(
            "<iframe[^>]*src=\"([^\"]+player[^\"]+)\"",
            in: html),
           let iframeURL = URL(string: iframe),
           let playerHTML = try? await SourceClients
               .fetchText(iframeURL),
           let videoID = firstMatch(
               "var video_id = `([^`]+)`", in: playerHTML),
           let loader = firstMatch(
               "var m3u8_loader_url = `([^`]+)`",
               in: playerHTML),
           let stream = URL(string: loader + videoID) {
            return stream
        }
        if let found = extractStream(html: html, base: url) {
            return found
        }
        // Generic player iframe (SupJav detail pages):
        // follow it with the detail page as referer and
        // extract the stream from the player document.
        if let iframe = firstMatch(
            "<iframe[^>]*src=[\"']([^\"']+)[\"']",
            in: html) {
            let normalized = iframe.hasPrefix("//")
                ? "https:" + iframe : iframe
            if let iframeURL = URL(
                string: normalized, relativeTo: url)?
                .absoluteURL,
               let playerHTML = try? await SourceClients
                   .fetchText(iframeURL,
                              referer: url.absoluteString),
               let found = extractStream(
                   html: playerHTML, base: iframeURL) {
                return found
            }
        }
        throw NSError(domain: "Source", code: -2,
                      userInfo: [NSLocalizedDescriptionKey:
                                    "详情页没找到播放地址（可能需登录/加密）"])
    }

    static func extractStream(html: String, base: URL) -> URL? {
        let unescaped = html
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "&amp;", with: "&")
        // Named player variables first (Jable hlsUrl and
        // friends): generic first-m3u8/mp4 matching can
        // grab preview clips instead of the real stream.
        for name in ["hlsUrl", "hls_url", "videoUrl",
                     "video_url", "streamUrl", "playUrl",
                     "source"] {
            if let raw = firstMatch(
                "\\b\(name)\\s*[:=]\\s*[\"'`](https?://[^\"'`]+)[\"'`]",
                in: unescaped),
               raw.contains(".m3u8") || raw.contains(".mp4"),
               let url = URL(string: raw) {
                return url
            }
        }
        for ext in ["m3u8", "mp4"] {
            if let raw = firstMatch(
                "(https?://[^\"' <>]+\\.\(ext)(?:\\?[^\"' <>]*)?)",
                in: unescaped),
               let url = URL(string: raw) {
                return url
            }
            if let raw = firstMatch(
                "(/[^\"]+\\.\(ext)(?:\\?[^\"' <>]*)?)",
                in: unescaped),
               let url = URL(string: raw, relativeTo: base) {
                return url.absoluteURL
            }
        }
        return nil
    }

    static func firstMatch(_ pattern: String,
                           in text: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive])
        else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(
            in: text, range: NSRange(location: 0, length: ns.length)),
            match.numberOfRanges > 1 else { return nil }
        return ns.substring(with: match.range(at: 1))
    }
}

/// TX-style JSON API: paths confirmed from strings
/// (/txapi/search/movie, /txapi/movie/detail …).
/// Responses may be AES-encrypted on some hosts; that
/// surfaces as an explicit error, never fake results.
enum TXSourceClient {
    private static func fetch(
        source: VideoSource, query: String) async throws
        -> MacCMSClient.Response {
        var base = source.apiBase
        if !base.hasSuffix("/") && !base.contains("?") {
            base += "/"
        }
        let separator = base.contains("?") ? "&" : "?"
        guard let url = URL(
            string: "\(base)\(separator)\(query)")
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
            throw NSError(domain: "MacCMS",
                          code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "HTTP \(http.statusCode)"])
        }
        return try JSONDecoder().decode(
            MacCMSClient.Response.self, from: data)
    }

    /// ?ac=list -> categories. Some stations (采集源2
    /// verified 2026-12-29) do not aggregate child
    /// content into the parent id, so top-level ids
    /// list empty; expand children as 父·子 and keep
    /// childless top-level categories as-is.
    static func categories(source: VideoSource) async throws
        -> [SourceCategory] {
        let decoded = try await fetch(source: source,
                                      query: "ac=list")
        return expandCategories(decoded.categories ?? [])
    }

    static func expandCategories(
        _ items: [MacCMSClient.CategoryItem]) -> [SourceCategory] {
        let valid = items.compactMap { item
            -> (id: String, name: String, pid: String)? in
            guard let id = item.type_id?.value,
                  !id.isEmpty,
                  let name = item.type_name,
                  !name.isEmpty
            else { return nil }
            return (id, name,
                    item.type_pid?.value ?? "0")
        }
        let tops = valid.filter { $0.pid == "0" }
        var out: [SourceCategory] = []
        for top in tops {
            let children = valid.filter {
                $0.pid == top.id
            }
            if children.isEmpty {
                out.append(SourceCategory(
                    id: top.id, name: top.name))
            } else {
                out.append(contentsOf: children.map {
                    SourceCategory(
                        id: $0.id,
                        name: "\(top.name)·\($0.name)")
                })
            }
        }
        return out.isEmpty
            ? valid.map {
                SourceCategory(id: $0.id, name: $0.name)
            } : out
    }

    /// ?ac=detail&t=<分类>&pg=<页> -> poster list page.
    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        var query = "ac=detail&pg=\(page)"
        if !categoryID.isEmpty {
            query += "&t=\(categoryID)"
        }
        let decoded = try await fetch(source: source,
                                      query: query)
        return ((decoded.list ?? []).map {
            MacCMSClient.video(from: $0, source: source)
        }, decoded.pagecount ?? page)
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        // No base configured: TXVlog token is cloud-issued
        // by the same gate pool as ONE (token_txvlog key,
        // txvlog_token.dart in the original). Fetch it so
        // the gate message surfaces honestly.
        if source.apiBase.isEmpty {
            _ = try await OneCloudClient
                .cloudToken(key: "token_txvlog")
            throw NSError(domain: "Source", code: -5,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "TXVlog token 已下发，接口域名待配置"])
        }
        guard let base = SourceClients.baseURL(source.apiBase)
        else {
            throw NSError(domain: "Source", code: -1,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "接口地址无效"])
        }
        let encoded = keyword.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? keyword
        let url = URL(string: base.absoluteString
            + "/txapi/search/movie?keyword=" + encoded)!
        let text = try await SourceClients.fetchText(url)
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization
                .jsonObject(with: data) else {
            throw NSError(domain: "Source", code: -3,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "接口返回非 JSON（可能加密/需令牌）"])
        }
        let videos = parse(json: json, source: source)
        if videos.isEmpty {
            throw NSError(domain: "Source", code: -4,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "接口无可解析结果（可能加密/需令牌）"])
        }
        return videos
    }

    static func parse(json: Any, source: VideoSource)
        -> [SourceVideo] {
        var dicts: [[String: Any]] = []
        func walk(_ value: Any) {
            if let dict = value as? [String: Any] {
                dicts.append(dict)
                dict.values.forEach(walk)
            } else if let array = value as? [Any] {
                array.forEach(walk)
            }
        }
        walk(json)
        var out: [SourceVideo] = []
        for dict in dicts {
            let title = (dict["title"] as? String)
                ?? (dict["name"] as? String)
                ?? (dict["vod_name"] as? String) ?? ""
            let play = (dict["m3u8"] as? String)
                ?? (dict["play_url"] as? String)
                ?? (dict["url"] as? String) ?? ""
            guard title.count >= 2,
                  play.hasPrefix("http"),
                  play.contains(".m3u8") || play.contains(".mp4")
            else { continue }
            out.append(SourceVideo(
                sourceID: source.id, sourceName: source.name,
                vodID: "\(dict["id"] ?? title)", title: title,
                poster: (dict["pic"] as? String)
                    ?? (dict["video_cover"] as? String)
                    ?? (dict["cover"] as? String) ?? "",
                remarks: "", year: "", area: "",
                typeName: "", intro: "",
                lines: [PlayLine(name: "在线播放", episodes: [
                    Episode(name: "播放", url: play),
                ])]))
            if out.count >= 40 { break }
        }
        return out
    }
}


/// Manual-token client for ONE / TXVlog (v1.8.48).
/// The user obtains the token themselves and pastes it
/// (plus the interface domain) in source management;
/// the token is read from Keychain and sent only to
/// that user-configured domain. Unconfigured slots
/// fail with an explicit prompt, never fake results.
enum TokenAPIClient {
    /// ONE interface domain pool recovered from the
    /// original IPA (one_api.dart strings); all nine
    /// answered HTTPS 200 on 2026-12-28. The first is
    /// the preset; fetch rotates through the pool when
    /// the configured base is one of them. The token
    /// itself is user-filled (Keychain only) — the
    /// signed/encrypted request body of the original
    /// (oneSignedPost) is not forged here.
    static let oneAPIBases = [
        "https://api.61c76a0.com",
        "https://api.2b37894.com",
        "https://api.3459381.com",
        "https://api.35a46dd.com",
        "https://api.43b8477.com",
        "https://api.5ce3771.com",
        "https://api.632d809.com",
        "https://api.em1oifd0.com",
        "https://api.j7y675.com",
    ]

    /// Accept a bare token or a pasted JSON blob carrying
    /// token_one / token_txvlog / token.
    static func extractPastedToken(_ raw: String,
                                   kind: String) -> String {
        let text = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if text.hasPrefix("{"),
           let data = text.data(using: .utf8),
           let obj = try? JSONSerialization
               .jsonObject(with: data) as? [String: Any] {
            let key = kind == "one" ? "token_one" : "token_txvlog"
            for candidate in [key, "token"] {
                if let value = obj[candidate] as? String,
                   !value.isEmpty { return value }
            }
            if let nested = obj["data"] as? [String: Any] {
                for candidate in [key, "token"] {
                    if let value = nested[candidate] as? String,
                       !value.isEmpty { return value }
                }
            }
        }
        return text.trimmingCharacters(
            in: CharacterSet(charactersIn: "\"' "))
    }

    private static func config(source: VideoSource) throws
        -> (base: URL, token: String) {
        guard !source.apiBase.trimmingCharacters(
            in: .whitespaces).isEmpty,
              let base = SourceClients.baseURL(source.apiBase)
        else {
            throw NSError(domain: "Source", code: -10,
                userInfo: [NSLocalizedDescriptionKey:
                    "\(source.name) 未填接口域名：到源管理填域名并粘贴 token"])
        }
        guard let token = VideoSourceStore
            .manualToken(kind: source.kind) else {
            throw NSError(domain: "Source", code: -11,
                userInfo: [NSLocalizedDescriptionKey:
                    "\(source.name) 未填 token：到源管理粘贴 token（存钥匙串）"])
        }
        return (base, token)
    }

    private static func fetch(source: VideoSource,
                              paths: [String]) async throws -> Any {
        let (base, token) = try config(source: source)
        // ONE: rotate the recovered domain pool when the
        // configured base belongs to it (user-custom
        // domains are used alone, as configured).
        var bases = [base]
        if source.kind == "one",
           oneAPIBases.contains(base.absoluteString) {
            bases = oneAPIBases.compactMap {
                SourceClients.baseURL($0)
            }
            if let idx = bases.firstIndex(of: base) {
                bases = Array(bases[idx...])
                    + Array(bases[..<idx])
            }
        }
        var lastError: Error?
        for base in bases {
        for path in paths {
            guard let url = URL(
                string: base.absoluteString + path)
            else { continue }
            // Original ONE calls are signed POSTs
            // (oneSignedPost); send the same parameters
            // as a form body as well as in the query so
            // a user token works either way.
            let attempts: [Data?] = source.kind == "one"
                ? [formBody(from: path), nil] : [nil]
            for body in attempts {
            var req = URLRequest(url: url)
            req.timeoutInterval = source.kind == "one" ? 8 : 15
            if let body {
                req.httpMethod = "POST"
                req.httpBody = body
                req.setValue(
                    "application/x-www-form-urlencoded",
                    forHTTPHeaderField: "Content-Type")
            }
            req.setValue(token, forHTTPHeaderField: "token")
            req.setValue("Bearer \(token)",
                         forHTTPHeaderField: "Authorization")
            let ms = Int(Date().timeIntervalSince1970 * 1000)
            req.setValue("\(ms)", forHTTPHeaderField: "time")
            req.setValue(UUID().uuidString,
                         forHTTPHeaderField: "uuid")
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await URLSession
                    .shared.data(for: req)
                if let http = response as? HTTPURLResponse,
                   http.statusCode != 200 {
                    throw NSError(domain: "Source",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey:
                            "HTTP \(http.statusCode)（token 可能失效）"])
                }
                guard let json = try? JSONSerialization
                    .jsonObject(with: data) else {
                    throw NSError(domain: "Source", code: -12,
                        userInfo: [NSLocalizedDescriptionKey:
                            "接口返回非 JSON（域名或 token 不对）"])
                }
                if let dict = json as? [String: Any],
                   let msg = (dict["msg"] as? String)
                       ?? (dict["message"] as? String),
                   !msg.isEmpty,
                   parse(json: json, source: source).isEmpty,
                   (dict["code"] as? Int).map({ $0 != 0 && $0 != 200 }) == true {
                    throw NSError(domain: "Source", code: -13,
                        userInfo: [NSLocalizedDescriptionKey: msg])
                }
                return json
            } catch { lastError = error }
            }
        }
        }
        throw lastError ?? NSError(domain: "Source", code: -14,
            userInfo: [NSLocalizedDescriptionKey: "接口无响应"])
    }

    private static func formBody(from path: String) -> Data? {
        guard let query = path.split(separator: "?",
                                     maxSplits: 1)
            .dropFirst().first, !query.isEmpty
        else { return Data() }
        return Data(query.utf8)
    }

    private static func paths(source: VideoSource,
                              action: String,
                              query: String) -> [String] {
        if source.kind == "txapi" {
            switch action {
            case "search":
                return ["/txapi/search/movie?\(query)",
                        "/txapi/search?\(query)"]
            case "detail":
                return ["/txapi/movie/detail?\(query)",
                        "/txapi/detail?\(query)"]
            case "categories":
                return ["/txapi/category/list",
                        "/txapi/movie/category"]
            default:
                return ["/txapi/movie/list?\(query)",
                        "/txapi/list?\(query)"]
            }
        }
        // Real ONE endpoints from the original IPA
        // (one_api.dart): video/lists, video/info,
        // tag/lists, actor/detail, comment/list.
        switch action {
        case "search":
            return ["/api/video/lists?\(query)",
                    "/api/search?\(query)",
                    "/v1/one/search?\(query)"]
        case "detail":
            return ["/api/video/info?\(query)",
                    "/api/video/detail?\(query)",
                    "/v1/one/detail?\(query)"]
        case "categories":
            return ["/api/tag/lists",
                    "/api/movie/nav",
                    "/api/category/list"]
        default:
            return ["/api/video/lists?\(query)",
                    "/api/movie/list?\(query)",
                    "/v1/one/list?\(query)"]
        }
    }

    static func categories(source: VideoSource) async
        -> [SourceCategory] {
        guard let json = try? await fetch(
            source: source,
            paths: paths(source: source,
                         action: "categories", query: ""))
        else { return [] }
        var out: [SourceCategory] = []
        func walk(_ value: Any) {
            if let dict = value as? [String: Any] {
                let name = (dict["type_name"] as? String)
                    ?? (dict["category_name"] as? String)
                    ?? (dict["tag_name"] as? String)
                    ?? (dict["name"] as? String) ?? ""
                let id = "\(dict["type_id"] ?? dict["category_id"] ?? dict["id"] ?? "")"
                if !name.isEmpty, !id.isEmpty,
                   !out.contains(where: { $0.id == id }) {
                    out.append(SourceCategory(id: id, name: name))
                }
                dict.values.forEach(walk)
            } else if let array = value as? [Any] {
                array.forEach(walk)
            }
        }
        walk(json)
        return Array(out.prefix(30))
    }

    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        var query = "page=\(page)&pg=\(page)"
        if !categoryID.isEmpty {
            query += "&type=\(categoryID)&t=\(categoryID)&category_id=\(categoryID)"
        }
        let json = try await fetch(
            source: source,
            paths: paths(source: source, action: "list",
                         query: query))
        let videos = parse(json: json, source: source)
        if videos.isEmpty {
            throw NSError(domain: "Source", code: -15,
                userInfo: [NSLocalizedDescriptionKey:
                    "\(source.name) 列表无可解析结果（域名/token/接口路径不对）"])
        }
        return (videos, videos.count >= 20 ? page + 1 : page)
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        let encoded = keyword.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? keyword
        let json = try await fetch(
            source: source,
            paths: paths(source: source, action: "search",
                         query: "keyword=\(encoded)&wd=\(encoded)"))
        let videos = parse(json: json, source: source)
        if videos.isEmpty {
            throw NSError(domain: "Source", code: -16,
                userInfo: [NSLocalizedDescriptionKey:
                    "\(source.name) 搜索无可解析结果（域名/token/接口路径不对）"])
        }
        return videos
    }

    /// Detail: fetch episodes/play URL for a list item
    /// that carried no direct stream.
    static func detail(source: VideoSource,
                       video: SourceVideo) async throws
        -> SourceVideo {
        let hasStream = video.lines.contains {
            $0.episodes.contains { $0.url.hasPrefix("http") }
        }
        if hasStream { return video }
        let encoded = video.vodID.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? video.vodID
        let json = try await fetch(
            source: source,
            paths: paths(source: source, action: "detail",
                         query: "id=\(encoded)&ids=\(encoded)&movie_id=\(encoded)"))
        let parsed = parse(json: json, source: source)
        if let match = parsed.first(where: {
            $0.lines.contains {
                $0.episodes.contains { $0.url.hasPrefix("http") }
            }
        }) {
            var merged = video
            merged.lines = match.lines
            if merged.intro.isEmpty { merged.intro = match.intro }
            return merged
        }
        throw NSError(domain: "Source", code: -17,
            userInfo: [NSLocalizedDescriptionKey:
                "\(source.name) 详情没拿到播放地址（token 可能失效）"])
    }

    /// Flexible JSON -> videos: title/poster/id plus a
    /// direct stream or episode list when present;
    /// otherwise a tokendetail:// placeholder resolved
    /// through detail() on tap.
    static func parse(json: Any,
                      source: VideoSource) -> [SourceVideo] {
        var dicts: [[String: Any]] = []
        func walk(_ value: Any) {
            if let dict = value as? [String: Any] {
                dicts.append(dict)
                dict.values.forEach(walk)
            } else if let array = value as? [Any] {
                array.forEach(walk)
            }
        }
        walk(json)
        var out: [SourceVideo] = []
        var seen = Set<String>()
        for dict in dicts {
            let title = (dict["title"] as? String)
                ?? (dict["name"] as? String)
                ?? (dict["vod_name"] as? String)
                ?? (dict["video_name"] as? String)
                ?? (dict["movie_name"] as? String) ?? ""
            guard title.count >= 2 else { continue }
            let id = "\(dict["id"] ?? dict["vod_id"] ?? dict["video_id"] ?? dict["movie_id"] ?? title)"
            guard !seen.contains(id) else { continue }
            var episodes: [Episode] = []
            for key in ["episodes", "play_list", "urls", "sources"] {
                if let items = dict[key] as? [[String: Any]] {
                    for (index, item) in items.enumerated() {
                        let url = streamURL(in: item)
                        if !url.isEmpty {
                            episodes.append(Episode(
                                name: (item["name"] as? String)
                                    ?? (item["title"] as? String)
                                    ?? "第\(index + 1)集",
                                url: url))
                        }
                    }
                }
            }
            if episodes.isEmpty {
                let url = streamURL(in: dict)
                if !url.isEmpty {
                    episodes = [Episode(name: "播放", url: url)]
                } else {
                    episodes = [Episode(
                        name: "播放",
                        url: "tokendetail://\(source.kind)/\(id)")]
                }
            }
            seen.insert(id)
            out.append(SourceVideo(
                sourceID: source.id, sourceName: source.name,
                vodID: id, title: title,
                poster: (dict["pic"] as? String)
                    ?? (dict["video_cover"] as? String)
                    ?? (dict["cover"] as? String)
                    ?? (dict["poster"] as? String)
                    ?? (dict["vod_pic"] as? String)
                    ?? (dict["image"] as? String) ?? "",
                remarks: (dict["remarks"] as? String)
                    ?? (dict["vod_remarks"] as? String) ?? "",
                year: "\(dict["year"] ?? dict["vod_year"] ?? "")",
                area: (dict["area"] as? String) ?? "",
                typeName: (dict["type_name"] as? String) ?? "",
                intro: MacCMSClient.stripHTML(
                    (dict["intro"] as? String)
                    ?? (dict["content"] as? String)
                    ?? (dict["vod_content"] as? String) ?? ""),
                lines: [PlayLine(name: "在线播放",
                                 episodes: episodes)],
                sourceKind: source.kind))
            if out.count >= 60 { break }
        }
        return out
    }

    private static func streamURL(in dict: [String: Any]) -> String {
        for key in ["m3u8", "m3u8_url", "video_hls",
                    "video_hls_h265", "play_url",
                    "video_url", "video_file",
                    "video_download", "audio_download",
                    "url", "vod_play_url", "src"] {
            if let value = dict[key] as? String,
               value.hasPrefix("http"),
               value.contains(".m3u8") || value.contains(".mp4")
                || key.hasSuffix("_download")
                || key == "video_file" {
                return value
            }
        }
        return ""
    }
}

/// Source-config JSON import (original app supports
/// adding sources from a config URL, e.g. source.json):
/// accepts [{name, api|apiBase|url, kind}] or
/// {sources: [...]}.
enum SourceConfigImport {
    /// TVBox/影视仓 encrypted configs (users call these
    /// "MD5 配置"): FongMi Decoder chain — plain JSON,
    /// `**` base64 shell, `2423` AES-CBC self-keyed hex,
    /// `;pk;<key>` AES-ECB (key rides in the config URL),
    /// plus a pure-base64 fallback. Each step only
    /// accepts output that parses as JSON.
    static func decrypt(data: Data,
                        sourceURL: String = "") -> Data {
        if (try? JSONSerialization.jsonObject(with: data))
            != nil {
            return data
        }
        var current = data
        if let text = String(data: current, encoding: .utf8),
           text.contains("**"),
           let decoded = base64Shell(text),
           isJSON(decoded) {
            return decoded
        }
        if let text = String(data: current, encoding: .utf8) {
            let hex = text.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if hex.hasPrefix("2423"),
               let decoded = cbcShell(hex), isJSON(decoded) {
                return decoded
            }
            let parts = sourceURL.split(
                separator: ";", omittingEmptySubsequences: false)
            if parts.count >= 3 {
                let key = String(parts[2])
                if let cipher = hexDecode(hex),
                   let decoded = aesDecrypt(
                       cipher, key: padEnd16(key), iv: nil),
                   isJSON(decoded) {
                    return decoded
                }
            }
            if let decoded = Data(
                base64Encoded: hex.filter {
                    !$0.isWhitespace
                }), isJSON(decoded) {
                return decoded
            }
        }
        return current
    }

    private static func isJSON(_ data: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: data))
            != nil
    }

    private static func base64Shell(_ text: String) -> Data? {
        guard let regex = try? NSRegularExpression(
            pattern: "[A-Za-z0-9]{8}\\*\\*"),
              let match = regex.firstMatch(
                  in: text,
                  range: NSRange(text.startIndex...,
                                 in: text)),
              let range = Range(match.range, in: text)
        else { return nil }
        var payload = String(text[range.upperBound...])
        if payload.count > 10 {
            payload = String(payload.dropFirst(10))
        }
        payload = payload.filter { !$0.isWhitespace }
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: payload)
    }

    /// 2423 shell: hex("$#" + key + "#$" + cipher + iv13).
    /// Java original lowercases the whole decoded string,
    /// so the key is effectively lowercase — replicate.
    private static func cbcShell(_ hex: String) -> Data? {
        // Parse raw bytes, not a UTF-8 string: the cipher
        // between "#$" and the trailing iv is binary and
        // is not valid UTF-8, so decoding the whole shell
        // as text always fails.
        guard let raw = hexDecode(hex) else { return nil }
        let bytes = [UInt8](raw)
        let prefix: [UInt8] = [0x24, 0x23] // "$#"
        let separator: [UInt8] = [0x23, 0x24] // "#$"
        guard bytes.count > 16, bytes.starts(with: prefix),
              let sepIndex = (2..<(bytes.count - 1)).first(
                  where: {
                      Array(bytes[$0...($0 + 1)]) == separator
                  })
        else { return nil }
        // Java original lowercases the whole decoded
        // string, so the key/iv are effectively lowercase.
        let key = String(
            bytes: bytes[2..<sepIndex], encoding: .utf8)?
            .lowercased()
        guard let key, key.count <= 16 else { return nil }
        let bodyStart = sepIndex + 2
        // 13-char iv, plus the 16-byte iv variant some
        // tools emit.
        for ivLength in [13, 16] {
            guard bytes.count > bodyStart + ivLength
            else { continue }
            let iv = String(
                bytes: bytes.suffix(ivLength),
                encoding: .utf8)?.lowercased()
            guard let iv else { continue }
            let cipher = Data(
                bytes[bodyStart..<(bytes.count - ivLength)])
            if let plain = aesDecrypt(
                cipher, key: padEnd16(key),
                iv: padEnd16(iv)), isJSON(plain) {
                return plain
            }
        }
        return nil
    }

    private static func padEnd16(_ text: String) -> Data {
        Data(String((text + "0000000000000000")
            .prefix(16)).utf8)
    }

    private static func hexDecode(_ hex: String) -> Data? {
        let clean = hex.filter { !$0.isWhitespace }
        guard clean.count % 2 == 0,
              clean.allSatisfy({ $0.isHexDigit })
        else { return nil }
        var data = Data(capacity: clean.count / 2)
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            guard let byte = UInt8(
                clean[index..<next], radix: 16)
            else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    private static func aesDecrypt(_ cipher: Data,
                                   key: Data,
                                   iv: Data?) -> Data? {
        var out = Data(
            count: cipher.count + kCCBlockSizeAES128)
        var moved = 0
        let options = CCOptions(
            kCCOptionPKCS7Padding
                | (iv == nil ? kCCOptionECBMode : 0))
        let status = out.withUnsafeMutableBytes { outBuf in
            cipher.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        options,
                        keyBuf.baseAddress, key.count,
                        iv?.withUnsafeBytes {
                            $0.baseAddress
                        },
                        inBuf.baseAddress, cipher.count,
                        outBuf.baseAddress, outBuf.count,
                        &moved)
                }
            }
        }
        guard status == kCCSuccess, moved > 0 else {
            return nil
        }
        return out.prefix(moved)
    }

    /// Import a config (or a direct script URL).
    ///
    /// Recognised shapes:
    /// - sourceURL itself is .md5/.js/.py: one spider
    ///   source (.md5 -> sibling index.js). The fetched
    ///   data is md5 text / script code, not config.
    /// - TVBox/影视仓 {sites:[...], spider:"..."}:
    ///   type 0/1/4 collection sites (MacCMS); type 3
    ///   spider sites whose api or ext is a .js/.md5/.py
    ///   script (drpy engine+rule, hipy csp_+ext .py,
    ///   direct script api); csp_ jar spiders without a
    ///   script ext still cannot run and are skipped.
    /// - CatPaw {spider:".../index.js.md5",
    ///   video:{sites:[{api:"/spider/<key>/3"}]}}: one
    ///   child JS source per site route; a bare bundle
    ///   with no site routes imports as one JS source
    ///   that expands from its /config on first browse.
    /// - [{name,api|apiBase|url,kind,ext}] /
    ///   {sources:[...]}: kind inferred from script
    ///   extension when not given.
    static func parse(data: Data,
                      sourceURL: String = "") throws
        -> [VideoSource] {
        if let spider = SpiderSources.normalize(sourceURL) {
            return [VideoSource(
                name: spider.kind == "py"
                    ? "py 源" : "CatPaw JS源",
                apiBase: spider.apiBase, enabled: true,
                kind: spider.kind,
                note: spider.kind == "py"
                    ? "py 源在服务器后台执行"
                    : "JS 源本地运行，首次加载下载脚本")]
        }
        let plain = decrypt(data: data, sourceURL: sourceURL)
        let json = try JSONSerialization.jsonObject(with: plain)
        var result: [VideoSource] = []
        func appendUnique(_ source: VideoSource?) {
            guard let source,
                  !result.contains(where: {
                      $0.kind == source.kind
                          && $0.apiBase == source.apiBase
                  })
            else { return }
            result.append(source)
        }
        if let array = json as? [[String: Any]] {
            for item in array {
                appendUnique(genericSource(
                    item, sourceURL: sourceURL))
            }
            return result
        }
        guard let dict = json as? [String: Any] else {
            throw NSError(domain: "Source", code: -5,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "配置格式不对（需源数组）"])
        }
        if let template = dict["danmaku"] as? String,
           !template.isEmpty {
            Task { @MainActor in
                DanmakuStore.shared
                    .registerConfigTemplate(template)
            }
        }
        // CatPaw/TVBox bundle script, if present.
        var bundle: (kind: String, apiBase: String)?
        if let spiderRaw = dict["spider"] as? String {
            let resolved = SpiderSources.resolveRelative(
                spiderRaw, base: sourceURL)
            if let normalized = SpiderSources.normalize(
                resolved), normalized.kind == "js" {
                bundle = normalized
            }
        }
        let video = dict["video"] as? [String: Any]
        let sites = (dict["sites"] as? [[String: Any]])
            ?? (video?["sites"] as? [[String: Any]])
        var bundleChildren = 0
        if let sites {
            for site in sites {
                let converted = siteSource(
                    site, bundle: bundle,
                    sourceURL: sourceURL)
                if let converted,
                   converted.kind == "js",
                   SpiderSources.ref(for: converted)?
                       .site != nil {
                    bundleChildren += 1
                }
                appendUnique(converted)
            }
        }
        if let bundle, bundleChildren == 0 {
            appendUnique(VideoSource(
                name: (dict["name"] as? String)
                    ?? (dict["title"] as? String)
                    ?? "CatPaw JS源",
                apiBase: bundle.apiBase, enabled: true,
                kind: "js",
                note: "JS 源本地运行，首次加载下载脚本"))
        }
        if let sources = dict["sources"]
            as? [[String: Any]] {
            for item in sources {
                appendUnique(genericSource(
                    item, sourceURL: sourceURL))
            }
        }
        if result.isEmpty,
           dict["api"] != nil || dict["url"] != nil
            || dict["apiBase"] != nil {
            appendUnique(genericSource(
                dict, sourceURL: sourceURL))
        }
        if result.isEmpty, sites == nil,
           dict["sources"] == nil, bundle == nil {
            throw NSError(domain: "Source", code: -5,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "配置格式不对（需源数组）"])
        }
        return result
    }

    private static func extString(
        _ item: [String: Any]) -> String? {
        guard let value = item["ext"], !(value is NSNull)
        else { return nil }
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(
                in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let data = try? JSONSerialization.data(
            withJSONObject: value) {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }

    /// ext resolved against the config URL when it
    /// looks like a relative path; inline JSON/text
    /// ext values pass through untouched.
    private static func resolvedExt(
        _ item: [String: Any],
        sourceURL: String) -> String? {
        guard let ext = extString(item) else { return nil }
        if ext.hasPrefix("{") || ext.hasPrefix("[")
            || ext.hasPrefix("http://")
            || ext.hasPrefix("https://") {
            return ext
        }
        if ext.contains("/") || ext.hasSuffix(".js")
            || ext.hasSuffix(".py") || ext.hasSuffix(".json") {
            return SpiderSources.resolveRelative(
                ext, base: sourceURL)
        }
        return ext
    }

    private static func spiderSource(
        name: String, script: String, ext: String?,
        sourceURL: String) -> VideoSource? {
        let resolved = SpiderSources.resolveRelative(
            script, base: sourceURL)
        guard let spider = SpiderSources.normalize(
            resolved, ext: ext)
        else { return nil }
        return VideoSource(
            name: name, apiBase: spider.apiBase,
            enabled: true, kind: spider.kind,
            note: spider.kind == "py"
                ? "py 源在服务器后台执行"
                : "JS 源本地运行，首次加载下载脚本")
    }

    private static func siteSource(
        _ site: [String: Any],
        bundle: (kind: String, apiBase: String)?,
        sourceURL: String) -> VideoSource? {
        let name = (site["name"] as? String)
            ?? (site["key"] as? String) ?? "导入源"
        let type = (site["type"] as? NSNumber)?.intValue
            ?? Int(site["type"] as? String ?? "") ?? 1
        let api = (site["api"] as? String) ?? ""
        let ext = resolvedExt(site, sourceURL: sourceURL)
        // CatPaw in-bundle route: /spider/<key>/3
        if api.hasPrefix("/") {
            guard type != 4, let bundle,
                  let ref = SpiderSources.ref(
                      kind: "js", apiBase: bundle.apiBase)
            else { return nil }
            return VideoSource(
                name: name,
                apiBase: SpiderSources.makeAPIBase(
                    scriptURL: ref.scriptURL.absoluteString,
                    site: api, ext: ext,
                    md5URL: ref.md5URL?.absoluteString),
                enabled: true, kind: "js",
                note: "CatPaw 站源")
        }
        // Script api (drpy engine, direct .js/.py/.md5).
        if let source = spiderSource(
            name: name, script: api, ext: ext,
            sourceURL: sourceURL) {
            return source
        }
        // csp_ class + script ext (hipy .py, JS rule).
        if let ext,
           type == 3 || api.hasPrefix("csp_") || api.isEmpty,
           let source = spiderSource(
               name: name, script: ext, ext: nil,
               sourceURL: sourceURL) {
            return source
        }
        // Collection site (MacCMS).
        let cleaned = SpiderSources.stripSpiderSuffix(api)
        if [0, 1, 4].contains(type),
           cleaned.hasPrefix("http") {
            return VideoSource(
                name: name, apiBase: cleaned,
                enabled: true, kind: "maccms")
        }
        if let kind = site["kind"] as? String,
           !cleaned.isEmpty {
            return VideoSource(
                name: name, apiBase: cleaned,
                enabled: true, kind: kind)
        }
        return nil
    }

    private static func genericSource(
        _ item: [String: Any],
        sourceURL: String) -> VideoSource? {
        let rawAPI = (item["api"] as? String)
            ?? (item["apiBase"] as? String)
            ?? (item["url"] as? String) ?? ""
        guard !rawAPI.isEmpty else { return nil }
        let name = (item["name"] as? String)
            ?? (item["title"] as? String) ?? "导入源"
        let ext = resolvedExt(item, sourceURL: sourceURL)
        if let source = spiderSource(
            name: name, script: rawAPI, ext: ext,
            sourceURL: sourceURL) {
            return source
        }
        if let ext,
           let source = spiderSource(
               name: name, script: ext, ext: nil,
               sourceURL: sourceURL),
           SpiderSources.isSpiderKind(
               (item["kind"] as? String) ?? "")
               || rawAPI.hasPrefix("csp_") {
            return source
        }
        let api = SpiderSources.stripSpiderSuffix(rawAPI)
        return VideoSource(
            name: name, apiBase: api, enabled: true,
            kind: (item["kind"] as? String) ?? "maccms")
    }
}

