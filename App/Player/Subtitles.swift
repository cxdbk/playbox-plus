import Foundation
import SwiftUI
import UIKit

/// v1.8.31 external subtitles + online subtitle sources.
///
/// Rendering is an overlay for every kernel (system/VLC/mpv):
/// one code path, identical look, works even where the
/// kernel's native subtitle plumbing is unreliable on iOS.
/// Embedded tracks still selectable in the more-panel.
///
/// Online sources (from the original app's strings + public
/// APIs): 迅雷 oracle subtitle (no key, name search — the
/// endpoint the original PlayBox itself calls), SubtitleCat
/// (no key, HTML), OpenSubtitles (user's own API key in
/// Keychain). Failures surface as errors, never fake success.
struct SubtitleCue: Equatable {
    var start: Double
    var end: Double
    var text: String
}

enum SubtitleParser {
    static func parse(_ data: Data, filename: String)
        -> [SubtitleCue] {
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .init(
                rawValue: CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(
                        CFStringEncodings.GB_18030_2000.rawValue))))
            ?? ""
        let ext = (filename as NSString).pathExtension
            .lowercased()
        switch ext {
        case "ass", "ssa": return parseASS(text)
        default: return parseSRTVTT(text)
        }
    }

    static func parseSRTVTT(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        let blocks = text.replacingOccurrences(
            of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.components(separatedBy: "\n")
                .filter { !$0.isEmpty }
            guard let timingIndex = lines.firstIndex(
                where: { $0.contains("-->") }) else { continue }
            let parts = lines[timingIndex]
                .components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = timestamp(parts[0]),
                  let end = timestamp(parts[1]) else { continue }
            let body = lines[(timingIndex + 1)...]
                .joined(separator: "\n")
                .replacingOccurrences(
                    of: "<[^>]+>", with: "",
                    options: .regularExpression)
            if !body.isEmpty {
                cues.append(SubtitleCue(start: start, end: end,
                                        text: body))
            }
        }
        return cues.sorted { $0.start < $1.start }
    }

    static func parseASS(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        for line in text.components(separatedBy: .newlines) {
            guard line.hasPrefix("Dialogue:") else { continue }
            // Format: Layer,Start,End,Style,Name,MarginL,
            // MarginR,MarginV,Effect,Text (text may hold commas)
            let fields = line.dropFirst("Dialogue:".count)
                .split(separator: ",", maxSplits: 9,
                       omittingEmptySubsequences: false)
            guard fields.count == 10,
                  let start = timestamp(String(fields[1])),
                  let end = timestamp(String(fields[2]))
            else { continue }
            let body = String(fields[9])
                .replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(
                    of: "\\{[^}]*\\}", with: "",
                    options: .regularExpression)
            if !body.isEmpty {
                cues.append(SubtitleCue(start: start, end: end,
                                        text: body))
            }
        }
        return cues.sorted { $0.start < $1.start }
    }

    /// "00:01:23,456" / "00:01:23.456" / "0:01:23.45"
    static func timestamp(_ raw: String) -> Double? {
        let cleaned = raw.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
            .components(separatedBy: " ").first ?? ""
        let parts = cleaned.split(separator: ":")
            .compactMap { Double($0) }
        switch parts.count {
        case 3: return parts[0] * 3600 + parts[1] * 60 + parts[2]
        case 2: return parts[0] * 60 + parts[1]
        default: return nil
        }
    }
}

enum SubtitleFontStyle: String, CaseIterable, Identifiable {
    // Raw values are persisted (pb-subtitle-font); never
    // rename an existing case. `songti` appended so old
    // stored values keep decoding to the same style.
    case system, rounded, serif, monospaced, songti
    var id: String { rawValue }
    /// Songti SC (宋体) is a downloadable document font,
    /// NOT preinstalled on iOS (CI #127: UIFont(name:
    /// "STSongti-SC-Bold") == nil in the simulator), so
    /// resolve at runtime: any installed Songti/STSong
    /// face wins, otherwise fall back to the system
    /// serif design (PingFang-backed 宋体-like cut for
    /// CJK) instead of silently rendering default sans.
    static let songtiCandidates = [
        "STSongti-SC-Bold", "STSongti-SC-Regular",
        "Songti SC", "STSong",
    ]
    static func resolvedSongtiName() -> String? {
        for name in songtiCandidates
        where UIFont(name: name, size: 18) != nil {
            return name
        }
        for family in ["Songti SC", "STSong"] {
            if let name = UIFont
                .fontNames(forFamilyName: family).first {
                return name
            }
        }
        return nil
    }
    func uiFont(size: Double) -> UIFont {
        if self == .songti {
            if let name = Self.resolvedSongtiName(),
               let font = UIFont(name: name, size: size) {
                return font
            }
            let base = UIFont.systemFont(
                ofSize: size, weight: .semibold)
            if let descriptor = base.fontDescriptor
                .withDesign(.serif) {
                return UIFont(descriptor: descriptor,
                              size: size)
            }
            return base
        }
        return UIFont.systemFont(ofSize: size,
                                 weight: .semibold)
    }
    var label: String {
        switch self {
        case .system: return "系统"
        case .rounded: return "圆体"
        case .serif: return "衬线"
        case .monospaced: return "等宽"
        case .songti: return "宋体"
        }
    }
    func font(size: Double) -> Font {
        switch self {
        case .system:
            return .system(size: size, weight: .semibold)
        case .rounded:
            return .system(size: size, weight: .semibold,
                           design: .rounded)
        case .serif:
            return .system(size: size, weight: .semibold,
                           design: .serif)
        case .monospaced:
            return .system(size: size, weight: .semibold,
                           design: .monospaced)
        case .songti:
            return Font(uiFont(size: size))
        }
    }
}

enum SubtitleBackgroundStyle: String, CaseIterable, Identifiable {
    case none, dark, glass
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "无背景"
        case .dark: return "半透明黑"
        case .glass: return "玻璃"
        }
    }
}

/// User-adjustable subtitle position, as fractions of the
/// player size (not points) so the same setting lands in
/// the same relative spot on iPhone/iPad and after
/// rotation, on every kernel (one shared overlay).
/// Horizontal: 0 = centred, positive = right.
/// Vertical: 0 = default bottom spot, positive = up
/// (fraction of picture height), negative = down
/// towards the bottom edge. The vertical range is
/// asymmetric on purpose: down from the default bottom
/// spot runs out of screen almost immediately, while up
/// has most of the picture height to travel. Downward
/// travel is therefore normalised (see pixelOffset):
/// the slider's bottom end always lands the subtitle
/// `minBottomMargin` above the bottom edge — 贴底 —
/// whatever the picture height or whether the controls
/// (and their taller bottom inset) are showing, instead
/// of a fixed fraction of height that overshoots off
/// screen in portrait/iPad and cannot reach the bottom
/// in landscape with controls up (真机：默认在中间、
/// 调不到下面 — the middle part was the overlay's
/// missing bottom anchor, fixed in SubtitleOverlay).
enum SubtitlePosition {
    static let horizontalRange: ClosedRange<Double> =
        -0.35...0.35
    static let verticalRange: ClosedRange<Double> =
        -0.10...0.75
    /// Gap left under the subtitle at the slider's
    /// bottom end （贴底）, so it never clips off screen.
    static let minBottomMargin: Double = 4

    static func clampHorizontal(_ value: Double) -> Double {
        min(max(value, horizontalRange.lowerBound),
            horizontalRange.upperBound)
    }

    static func clampVertical(_ value: Double) -> Double {
        min(max(value, verticalRange.lowerBound),
            verticalRange.upperBound)
    }

    static func isDefault(horizontal: Double,
                          vertical: Double) -> Bool {
        horizontal == 0 && vertical == 0
    }

    /// Pixel offset for a container of `size`, ready for
    /// SwiftUI `.offset`: right is +x, up is -y. Inputs
    /// are clamped, so a stale/hand-edited persisted
    /// value can never push subtitles off-screen.
    /// `bottomInset` is how far above the container's
    /// bottom edge the default (vertical == 0) spot sits
    /// (the overlay's bottom padding): downward travel
    /// is scaled to exactly that distance, so the
    /// slider's bottom end is 贴底 in every size and
    /// controls state, with no dead travel past the edge
    /// and no unreachable gap above it. Upward travel
    /// stays a plain fraction of height.
    static func pixelOffset(horizontal: Double,
                            vertical: Double,
                            in size: CGSize,
                            bottomInset: Double) -> CGSize {
        let clampedVertical = clampVertical(vertical)
        let y: Double
        if clampedVertical >= 0 {
            y = -clampedVertical * size.height
        } else {
            let travel = max(0, bottomInset
                             - minBottomMargin)
            y = (-clampedVertical
                 / abs(verticalRange.lowerBound)) * travel
        }
        return CGSize(
            width: clampHorizontal(horizontal) * size.width,
            height: y)
    }

    /// Without a known bottom inset, downward travel
    /// defaults to the range's fraction of height (the
    /// pre-normalisation behaviour).
    static func pixelOffset(horizontal: Double,
                            vertical: Double,
                            in size: CGSize) -> CGSize {
        pixelOffset(
            horizontal: horizontal, vertical: vertical,
            in: size,
            bottomInset: abs(verticalRange.lowerBound)
                * size.height + minBottomMargin)
    }

    static func horizontalLabel(_ value: Double)
        -> String {
        if value == 0 { return "水平 居中" }
        return String(format: "水平 %@ %.0f%%",
                      value > 0 ? "右移" : "左移",
                      abs(value) * 100)
    }

    static func verticalLabel(_ value: Double) -> String {
        if value == 0 { return "垂直 默认底部" }
        if value <= verticalRange.lowerBound {
            return "垂直 贴底"
        }
        if value > 0 {
            return String(format: "垂直 上移 %.0f%%",
                          value * 100)
        }
        // Downward percent is the fraction of the way
        // from the default bottom spot to 贴底.
        return String(
            format: "垂直 下移 %.0f%%",
            -value / abs(verticalRange.lowerBound) * 100)
    }
}

@MainActor
final class SubtitleStore: ObservableObject {
    static let shared = SubtitleStore()

    @Published var cues: [SubtitleCue] = []
    @Published var loadedName: String?
    /// v1.8.59: the video this subtitle belongs to. When
    /// that video ends (finish / episode switch / exit) the
    /// subtitle auto-deletes instead of leaking onto the
    /// next video.
    @Published var ownerTitle: String?
    /// True when auto-mounted by title match (vs manual).
    @Published var autoMounted = false
    @Published var enabled: Bool {
        didSet { UserDefaults.standard.set(
            enabled, forKey: "pb-subtitle-enabled") }
    }
    @Published var fontSize: Double {
        didSet { UserDefaults.standard.set(
            fontSize, forKey: "pb-subtitle-size") }
    }
    /// Seconds; positive = subtitles later.
    @Published var delay: Double {
        didSet { UserDefaults.standard.set(
            delay, forKey: "pb-subtitle-delay") }
    }
    // Style (v1.8.72): font, background (incl. none),
    // outline and shadow, all persisted.
    @Published var fontStyle: SubtitleFontStyle {
        didSet { UserDefaults.standard.set(
            fontStyle.rawValue, forKey: "pb-subtitle-font") }
    }
    @Published var backgroundStyle: SubtitleBackgroundStyle {
        didSet { UserDefaults.standard.set(
            backgroundStyle.rawValue, forKey: "pb-subtitle-bg") }
    }
    @Published var backgroundOpacity: Double {
        didSet { UserDefaults.standard.set(
            backgroundOpacity, forKey: "pb-subtitle-bg-opacity") }
    }
    /// Outline width 0...4 (0 = off).
    @Published var outlineWidth: Double {
        didSet { UserDefaults.standard.set(
            outlineWidth, forKey: "pb-subtitle-outline") }
    }
    /// Shadow radius 0...8 (0 = off).
    @Published var shadowRadius: Double {
        didSet { UserDefaults.standard.set(
            shadowRadius, forKey: "pb-subtitle-shadow") }
    }
    /// Position offset, fractions of the player size
    /// (see SubtitlePosition): horizontal positive =
    /// right, vertical positive = up, 0/0 = default
    /// bottom-centre. Clamped on write and on load.
    @Published var offsetX: Double {
        didSet {
            let clamped =
                SubtitlePosition.clampHorizontal(offsetX)
            if clamped != offsetX { offsetX = clamped }
            UserDefaults.standard.set(
                clamped, forKey: "pb-subtitle-offset-x")
        }
    }
    @Published var offsetY: Double {
        didSet {
            let clamped =
                SubtitlePosition.clampVertical(offsetY)
            if clamped != offsetY { offsetY = clamped }
            UserDefaults.standard.set(
                clamped, forKey: "pb-subtitle-offset-y")
        }
    }
    var isPositionDefault: Bool {
        SubtitlePosition.isDefault(horizontal: offsetX,
                                   vertical: offsetY)
    }

    private init() {
        let defaults = UserDefaults.standard
        _enabled = Published(initialValue:
            defaults.object(forKey: "pb-subtitle-enabled")
                as? Bool ?? true)
        let size = defaults.double(forKey: "pb-subtitle-size")
        _fontSize = Published(initialValue: size > 0 ? size : 18)
        _delay = Published(initialValue:
            defaults.double(forKey: "pb-subtitle-delay"))
        _fontStyle = Published(initialValue:
            SubtitleFontStyle(rawValue: defaults.string(
                forKey: "pb-subtitle-font") ?? "") ?? .system)
        _backgroundStyle = Published(initialValue:
            SubtitleBackgroundStyle(rawValue: defaults.string(
                forKey: "pb-subtitle-bg") ?? "") ?? .dark)
        let bgOpacity = defaults.double(
            forKey: "pb-subtitle-bg-opacity")
        _backgroundOpacity = Published(
            initialValue: bgOpacity > 0 ? bgOpacity : 0.45)
        _outlineWidth = Published(initialValue:
            defaults.object(forKey: "pb-subtitle-outline")
                as? Double ?? 1)
        _shadowRadius = Published(initialValue:
            defaults.object(forKey: "pb-subtitle-shadow")
                as? Double ?? 2)
        _offsetX = Published(initialValue:
            SubtitlePosition.clampHorizontal(
                defaults.double(
                    forKey: "pb-subtitle-offset-x")))
        _offsetY = Published(initialValue:
            SubtitlePosition.clampVertical(
                defaults.double(
                    forKey: "pb-subtitle-offset-y")))
    }

    /// Back to default bottom-centre (persisted via the
    /// properties' didSet).
    func resetPosition() {
        offsetX = 0
        offsetY = 0
    }

    func load(data: Data, filename: String,
              owner: String? = nil,
              auto: Bool = false) -> Bool {
        let parsed = SubtitleParser.parse(data,
                                          filename: filename)
        guard !parsed.isEmpty else { return false }
        cues = parsed
        loadedName = filename
        ownerTitle = owner
        autoMounted = auto
        enabled = true
        return true
    }

    func clear() {
        cues = []
        loadedName = nil
        ownerTitle = nil
        autoMounted = false
    }

    /// Playback of `title` ended: drop its subtitle.
    func clearIfOwner(_ title: String) {
        if ownerTitle == nil || ownerTitle == title {
            clear()
        }
    }

    func cue(at time: Double) -> String? {
        guard enabled, !cues.isEmpty else { return nil }
        let t = time - delay
        // Binary search: last cue with start <= t.
        var low = 0, high = cues.count - 1, found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if cues[mid].start <= t {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        guard let index = found, t <= cues[index].end
        else { return nil }
        return cues[index].text
    }
}

struct OnlineSubtitle: Identifiable, Equatable {
    var id: String { url }
    var name: String
    var language: String
    var url: String
    var source: String
}

enum OnlineSubtitles {
    /// 迅雷 oracle subtitle — no key, name search. This is
    /// the endpoint found in the original PlayBox strings.
    static func searchXunlei(name: String) async throws
        -> [OnlineSubtitle] {
        let encoded = name.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? name
        guard let url = URL(string:
            "https://api-shoulei-ssl.xunlei.com/oracle/subtitle?name=\(encoded)")
        else { throw failure("地址无效") }
        let (data, _) = try await URLSession.shared.data(
            for: request(url))
        struct Item: Decodable {
            var name: String?
            var url: String?
            var language: String?
        }
        struct Resp: Decodable { var data: [Item]? }
        let decoded = try JSONDecoder().decode(Resp.self,
                                               from: data)
        return (decoded.data ?? []).compactMap { item in
            guard let url = item.url, !url.isEmpty else {
                return nil
            }
            return OnlineSubtitle(
                name: item.name ?? "字幕",
                language: item.language ?? "",
                url: url, source: "迅雷字幕")
        }
    }

    /// SubtitleCat — confirmed in original strings,
    /// no key, HTML search.
    static func searchSubtitleCat(name: String) async throws
        -> [OnlineSubtitle] {
        let encoded = name.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? name
        guard let url = URL(string:
            "https://www.subtitlecat.com/index.php?search=\(encoded)")
        else { throw failure("地址无效") }
        let (data, _) = try await URLSession.shared.data(
            for: request(url))
        let html = String(data: data, encoding: .utf8) ?? ""
        return parseSubtitleCat(html: html)
    }

    static func parseSubtitleCat(html: String)
        -> [OnlineSubtitle] {
        var out: [OnlineSubtitle] = []
        var seen = Set<String>()
        let pattern =
            #"href="(/subs/[^"]+\.html)"[^>]*>([^<]+)</a>"#
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive])
        else { return [] }
        let ns = html as NSString
        for match in regex.matches(
            in: html,
            range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges > 2 else { continue }
            let path = ns.substring(with: match.range(at: 1))
            let title = ns.substring(with: match.range(at: 2))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard title.count >= 2, !seen.contains(path)
            else { continue }
            seen.insert(path)
            out.append(OnlineSubtitle(
                name: title, language: "",
                url: "subtitlecat://\(path)",
                source: "SubtitleCat"))
            if out.count >= 20 { break }
        }
        return out
    }

    /// OpenSubtitles REST — needs the user's own API key
    /// (Keychain "opensubtitles-api-key").
    static func searchOpenSubtitles(name: String) async throws
        -> [OnlineSubtitle] {
        guard let key = KeychainStore.get(
            "opensubtitles-api-key"), !key.isEmpty else {
            throw failure("未配置 OpenSubtitles API Key（字幕面板里填）")
        }
        let encoded = name.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? name
        guard let url = URL(string:
            "https://api.opensubtitles.com/api/v1/subtitles?query=\(encoded)&languages=zh-cn,zh-tw,en")
        else { throw failure("地址无效") }
        var req = request(url)
        req.setValue(key, forHTTPHeaderField: "Api-Key")
        let (data, response) = try await URLSession.shared
            .data(for: req)
        if let http = response as? HTTPURLResponse,
           http.statusCode != 200 {
            throw failure("OpenSubtitles HTTP \(http.statusCode)")
        }
        struct File: Decodable { var file_id: Int? }
        struct Attrs: Decodable {
            var language: String?
            var release: String?
            var files: [File]?
        }
        struct Entry: Decodable { var attributes: Attrs? }
        struct Resp: Decodable { var data: [Entry]? }
        let decoded = try JSONDecoder().decode(Resp.self,
                                               from: data)
        // file_id needs a second download-link call; encode
        // it in the url field with a scheme the loader knows.
        return (decoded.data ?? []).compactMap { entry in
            guard let fileID = entry.attributes?.files?
                .first?.file_id else { return nil }
            return OnlineSubtitle(
                name: entry.attributes?.release ?? "字幕",
                language: entry.attributes?.language ?? "",
                url: "opensubtitles://\(fileID)",
                source: "OpenSubtitles")
        }
    }

    static func download(_ subtitle: OnlineSubtitle) async
        throws -> Data {
        if subtitle.url.hasPrefix("subtitlecat://") {
            let path = String(subtitle.url.dropFirst(14))
            guard let page = URL(
                string: "https://www.subtitlecat.com" + path)
            else { throw failure("字幕地址无效") }
            let (data, _) = try await URLSession.shared.data(
                for: request(page))
            let html = String(data: data, encoding: .utf8) ?? ""
            let pattern =
                #"href="([^"]+\.(?:srt|ass|vtt)(?:\?[^"]*)?)""#
            guard let regex = try? NSRegularExpression(
                pattern: pattern, options: [.caseInsensitive]),
                let match = regex.firstMatch(
                    in: html,
                    range: NSRange(location: 0,
                                   length: (html as NSString).length)),
                match.numberOfRanges > 1 else {
                throw failure("SubtitleCat 详情页没找到字幕文件")
            }
            let href = (html as NSString)
                .substring(with: match.range(at: 1))
            guard let fileURL = URL(
                string: href,
                relativeTo: URL(
                    string: "https://www.subtitlecat.com"))
            else { throw failure("字幕地址无效") }
            return try await URLSession.shared
                .data(for: request(fileURL.absoluteURL)).0
        }
        if subtitle.url.hasPrefix("opensubtitles://") {
            guard let key = KeychainStore.get(
                "opensubtitles-api-key") else {
                throw failure("未配置 OpenSubtitles API Key")
            }
            let fileID = subtitle.url
                .replacingOccurrences(
                    of: "opensubtitles://", with: "")
            var req = request(URL(string:
                "https://api.opensubtitles.com/api/v1/download")!)
            req.httpMethod = "POST"
            req.setValue(key, forHTTPHeaderField: "Api-Key")
            req.setValue("application/json",
                         forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(
                withJSONObject: ["file_id": Int(fileID) ?? 0])
            let (data, _) = try await URLSession.shared
                .data(for: req)
            struct Resp: Decodable { var link: String? }
            guard let link = try JSONDecoder()
                .decode(Resp.self, from: data).link,
                  let linkURL = URL(string: link) else {
                throw failure("OpenSubtitles 未返回下载链接（可能超限）")
            }
            return try await URLSession.shared
                .data(for: request(linkURL)).0
        }
        guard let url = URL(string: subtitle.url) else {
            throw failure("字幕地址无效")
        }
        return try await URLSession.shared
            .data(for: request(url)).0
    }

    private static func request(_ url: URL) -> URLRequest {
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("PlayBoxPlus/1.8.31",
                     forHTTPHeaderField: "User-Agent")
        return req
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "Subtitles", code: -1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}


/// v1.8.59 auto-mount: on playback start, match the video
/// title/filename against local subtitle files first, then
/// online sources (迅雷/SubtitleCat/OpenSubtitles when a
/// key exists), and load the best-scoring hit. No match =
/// no subtitle, never a random one.
enum AutoSubtitle {
    /// Normalised match score 0...1 between a video title
    /// and a subtitle candidate name. Episode markers
    /// (第3集 / E03 / EP3) must agree when both sides have
    /// one, so episode 3 never mounts episode 4's subtitle.
    static func score(video: String, candidate: String)
        -> Double {
        if let v = episodeNumber(video),
           let c = episodeNumber(candidate), v != c {
            return 0
        }
        let a = normalize(video), b = normalize(candidate)
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        if a == b { return 1 }
        if b.contains(a) || a.contains(b) { return 0.9 }
        let ta = Set(a.split(separator: " ").map(String.init))
        let tb = Set(b.split(separator: " ").map(String.init))
        guard !ta.isEmpty, !tb.isEmpty else { return 0 }
        let hit = ta.intersection(tb).count
        return Double(hit) / Double(max(ta.count, tb.count))
    }

    static func normalize(_ raw: String) -> String {
        var text = (raw as NSString).deletingPathExtension
            .lowercased()
        // Episode markers are checked separately in score();
        // strip them here so 第3集 vs E03 does not count as a
        // mismatched title token and halve the score.
        for pattern in [#"第\s*\d+\s*[集话]"#,
                        #"(?<![a-z0-9])s\d{1,2}e\d{1,3}(?![0-9])"#,
                        #"(?<![a-z0-9])(?:ep|e)\s*\d{1,3}(?![0-9])"#] {
            text = text.replacingOccurrences(
                of: pattern, with: " ",
                options: .regularExpression)
        }
        for junk in ["1080p", "720p", "2160p", "4k", "bluray",
                     "web-dl", "webrip", "hdtv", "x264", "x265",
                     "hevc", "aac", "chs", "cht", "简体", "繁体",
                     "中字", "双语", "字幕", "srt", "ass", "vtt"] {
            text = text.replacingOccurrences(of: junk,
                                             with: " ")
        }
        let scalars = text.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0)
                ? Character($0) : " "
        }
        return String(scalars)
            .split(separator: " ").joined(separator: " ")
    }

    static func episodeNumber(_ raw: String) -> Int? {
        // (?<![a-z0-9]) instead of \b so a marker glued to a
        // Chinese title (庆余年E04) is still recognised and
        // rejected as the wrong episode.
        let patterns = [#"第\s*(\d+)\s*[集话]"#,
                        #"(?i)(?<![a-z0-9])s\d{1,2}e(\d{1,3})(?![0-9])"#,
                        #"(?i)(?<![a-z0-9])(?:ep|e)\s*(\d{1,3})(?![0-9])"#]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(
                pattern: pattern),
               let match = regex.firstMatch(
                in: raw,
                range: NSRange(raw.startIndex..., in: raw)),
               match.numberOfRanges > 1,
               let range = Range(match.range(at: 1),
                                 in: raw) {
                return Int(raw[range])
            }
        }
        return nil
    }

    /// Sidecar extensions auto-matched beside a
    /// local/mounted video (1.8.222, SenPlayer
    /// audit): same directory, same stem —
    /// movie.mkv + movie.srt. The old
    /// auto-mount only searched the sandbox
    /// Documents tree, so a subtitle sitting
    /// right next to a mounted video was
    /// never found.
    static let sidecarExtensions = [
        "srt", "ass", "vtt", "ssa",
    ]

    /// Rank of a same-directory candidate for
    /// a video stem, nil = not a sidecar for
    /// this video. Exact stem wins; a
    /// language-tagged stem (movie.zh.srt,
    /// movie.chs.ass, movie.简体.srt) is next,
    /// Chinese tags before other languages.
    /// A merely prefix-sharing name
    /// (movie2.srt, movie.2024.srt) is NOT a
    /// match — wrong subtitle is worse than
    /// none. Pure, unit-testable.
    static func sidecarRank(
        videoStem: String,
        candidateName: String) -> Int? {
        let ext = (candidateName as NSString)
            .pathExtension.lowercased()
        guard sidecarExtensions.contains(ext)
        else { return nil }
        let stem = (candidateName as NSString)
            .deletingPathExtension.lowercased()
        let video = videoStem.lowercased()
        guard !video.isEmpty else { return nil }
        if stem == video { return 0 }
        guard stem.hasPrefix(video) else { return nil }
        let suffix = String(stem.dropFirst(video.count))
        guard let first = suffix.first,
              "._- []()".contains(first)
        else { return nil }
        let chinese = ["zh", "chs", "cht", "cn",
                       "简", "繁", "中文", "中字",
                       "双语"]
        if chinese.contains(where: {
            suffix.contains($0) }) {
            return 1
        }
        let other = ["en", "eng", "ja", "jp",
                     "ko", "kr", "english",
                     "japanese", "korean"]
        // Token match, so movie.extended.srt
        // does not count as English ("en").
        let tokens = suffix.split(
            whereSeparator: {
                !$0.isLetter && !$0.isNumber
            }).map(String.init)
        if tokens.contains(where: {
            other.contains($0) }) {
            return 2
        }
        return nil
    }

    /// Best sidecar among same-directory
    /// candidates: rank, then srt > ass >
    /// vtt > ssa, then name. Pure.
    static func pickSidecar(
        videoURL: URL, candidates: [URL]) -> URL? {
        let stem = videoURL
            .deletingPathExtension().lastPathComponent
        func extOrder(_ url: URL) -> Int {
            sidecarExtensions.firstIndex(
                of: url.pathExtension.lowercased())
                ?? sidecarExtensions.count
        }
        return candidates
            .compactMap { url -> (URL, Int)? in
                guard let rank = sidecarRank(
                    videoStem: stem,
                    candidateName: url.lastPathComponent)
                else { return nil }
                return (url, rank)
            }
            .sorted {
                if $0.1 != $1.1 { return $0.1 < $1.1 }
                let a = extOrder($0.0), b = extOrder($1.0)
                if a != b { return a < b }
                return $0.0.lastPathComponent
                    .lowercased()
                    < $1.0.lastPathComponent.lowercased()
            }
            .first?.0
    }

    /// Sidecar subtitle file beside a local /
    /// mounted video, if one exists. Same
    /// directory only, never recursive, and
    /// any failure (no grant, unreadable
    /// folder, none present) is just nil —
    /// auto-mount falls through to the
    /// existing local/online search.
    static func sidecarSubtitle(
        for videoURL: URL) -> URL? {
        guard videoURL.isFileURL else { return nil }
        let directory = videoURL
            .deletingLastPathComponent()
        guard let entries = try? FileManager.default
            .contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [
                    .isDirectoryKey],
                options: [.skipsHiddenFiles])
        else { return nil }
        let files = entries.filter {
            (try? $0.resourceValues(
                forKeys: [.isDirectoryKey]))?
                .isDirectory != true
        }
        return pickSidecar(
            videoURL: videoURL, candidates: files)
    }

    /// Local subtitle files beside downloads / in Documents.
    static func localCandidates() -> [URL] {
        let fm = FileManager.default
        var roots: [URL] = []
        if let docs = fm.urls(for: .documentDirectory,
                              in: .userDomainMask).first {
            roots.append(docs)
        }
        var out: [URL] = []
        for root in roots {
            guard let walker = fm.enumerator(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]) else { continue }
            for case let file as URL in walker {
                if ["srt", "ass", "ssa", "vtt"].contains(
                    file.pathExtension.lowercased()) {
                    out.append(file)
                }
                if out.count >= 500 { return out }
            }
        }
        return out
    }

    /// Best local file for a title, if it clears the bar.
    static func bestLocal(video: String,
                          files: [URL]) -> URL? {
        files.map { ($0, score(video: video,
                               candidate: $0.lastPathComponent)) }
            .filter { $0.1 >= 0.5 }
            .max { $0.1 < $1.1 }?.0
    }

    static func bestOnline(video: String,
                           items: [OnlineSubtitle])
        -> OnlineSubtitle? {
        items.map { ($0, score(video: video,
                               candidate: $0.name)) }
            .filter { $0.1 >= 0.5 }
            .max { $0.1 < $1.1 }?.0
    }

    /// Search keyword: strip episode/quality noise so the
    /// online sources get the show/movie name.
    static func keyword(for title: String) -> String {
        var text = (title as NSString).deletingPathExtension
        for pattern in [#"第\s*\d+\s*[集话]"#,
                        #"(?i)(?<![a-z0-9])s\d{1,2}e\d{1,3}(?![0-9])"#,
                        #"(?i)(?<![a-z0-9])(?:ep|e)\s*\d{1,3}(?![0-9])"#] {
            text = text.replacingOccurrences(
                of: pattern, with: " ",
                options: .regularExpression)
        }
        return text.split(separator: " ")
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Auto-mount for a starting video. Returns the loaded
    /// subtitle name, nil when nothing matched. Skips when
    /// the user already mounted one for this same video.
    /// A local/mounted file URL first tries its
    /// same-directory sidecar (same stem
    /// .srt/.ass/.vtt), then the sandbox local
    /// search, then online — a sidecar miss is
    /// silent, never an error.
    @MainActor
    static func mount(
        videoTitle: String,
        videoURL: URL? = nil) async -> String? {
        let store = SubtitleStore.shared
        let trimmed = videoTitle.trimmingCharacters(
            in: .whitespaces)
        let title = trimmed.isEmpty
            ? (videoURL?.lastPathComponent ?? "")
            : trimmed
        guard title.count >= 2
                || videoURL?.isFileURL == true
        else { return nil }
        if store.ownerTitle == title,
           store.loadedName != nil { return store.loadedName }
        // 0) same-directory sidecar beside a
        // mounted/local file. Scope first
        // (history playback may not have opened
        // the mount yet), listing+read detached
        // so a slow Files/SMB folder cannot
        // stall the player.
        if let videoURL, videoURL.isFileURL {
            _ = MountedFolderStore.shared
                .ensureAccess(for: videoURL)
            let sidecar = await Task.detached(
                priority: .userInitiated) {
                () -> (name: String, data: Data)? in
                guard let file = AutoSubtitle
                        .sidecarSubtitle(
                        for: videoURL),
                      let data = try? Data(
                          contentsOf: file)
                else { return nil }
                return (file.lastPathComponent, data)
            }.value
            // Episode switched / player left
            // while reading: do not mount the
            // previous video's subtitle.
            if Task.isCancelled { return nil }
            if let sidecar,
               store.load(data: sidecar.data,
                          filename: sidecar.name,
                          owner: title, auto: true) {
                return sidecar.name
            }
        }
        // 1) local files beside the video/downloads
        if let file = bestLocal(video: title,
                                files: localCandidates()),
           let data = try? Data(contentsOf: file),
           store.load(data: data,
                      filename: file.lastPathComponent,
                      owner: title, auto: true) {
            return file.lastPathComponent
        }
        // 2) online sources by title
        let keyword = keyword(for: title)
        guard keyword.count >= 2 else { return nil }
        var found: [OnlineSubtitle] = []
        if let items = try? await OnlineSubtitles
            .searchXunlei(name: keyword) { found += items }
        if found.isEmpty,
           let items = try? await OnlineSubtitles
            .searchSubtitleCat(name: keyword) {
            found += items
        }
        if found.isEmpty,
           let items = try? await OnlineSubtitles
            .searchOpenSubtitles(name: keyword) {
            found += items
        }
        guard let best = bestOnline(video: title, items: found)
            ?? found.first(where: {
                score(video: keyword, candidate: $0.name) >= 0.5
            }),
            let data = try? await OnlineSubtitles
                .download(best) else { return nil }
        let ext = (best.url as NSString).pathExtension
            .lowercased()
        let filename = best.name.contains(".")
            ? best.name
            : "\(best.name).\(ext.isEmpty ? "srt" : ext)"
        // The video may have changed while downloading.
        guard store.ownerTitle == nil
                || store.ownerTitle == title else { return nil }
        return store.load(data: data, filename: filename,
                          owner: title, auto: true)
            ? best.name : nil
    }
}

/// Subtitle overlay, all kernels (system/VLC/mpv share
/// this one view, so position/style apply uniformly).
/// Default spot is bottom-centre, `bottomPadding` above
/// the bottom edge (PlayerView raises it while the
/// controls show); the user's offsetX/offsetY shift it
/// left/right/up/down from there as fractions of the
/// player size. Style from SubtitleStore: font,
/// background （无背景 / 半透明黑 / 玻璃 + opacity),
/// outline width, shadow.
struct SubtitleOverlay: View {
    @ObservedObject private var store = SubtitleStore.shared
    var currentTime: Double
    var bottomPadding: Double = 36
    /// While the subtitle settings / position panel is
    /// open, PlayerView passes a sample line here: it is
    /// shown at the live position (even with no cue at
    /// the current time, or subtitles toggled off) so
    /// dragging the position sliders moves the sample on
    /// the picture in real time.
    var previewText: String?

    var body: some View {
        GeometryReader { geo in
            let offset = SubtitlePosition.pixelOffset(
                horizontal: store.offsetX,
                vertical: store.offsetY, in: geo.size,
                bottomInset: bottomPadding)
            ZStack(alignment: .bottom) {
                if let text = previewText
                    ?? store.cue(at: currentTime) {
                    styledText(text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(background)
                        .frame(maxWidth: max(
                            0, geo.size.width - 48))
                        .padding(.bottom, bottomPadding)
                        .offset(x: offset.width,
                                y: offset.height)
                        .accessibilityIdentifier(
                            previewText == nil
                                ? "player-subtitle-text"
                                : "player-subtitle-preview")
                }
            }
            // alignment: .bottom is load-bearing. The
            // ZStack's only child is the subtitle text, so
            // it sizes to the text; a plain .frame centred
            // that text-height stack in the picture —
            // subtitles sat in the middle by default and
            // the small downward range could never reach
            // the bottom (真机报告）. Anchoring the frame
            // to .bottom puts the default spot at
            // bottomPadding above the bottom edge.
            .frame(width: geo.size.width,
                   height: geo.size.height,
                   alignment: .bottom)
        }
        // Full-size geometry probe must never swallow
        // taps meant for the gesture layer / bars below.
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var background: some View {
        switch store.backgroundStyle {
        case .none:
            Color.clear
        case .dark:
            RoundedRectangle(cornerRadius: 8)
                .fill(.black.opacity(store.backgroundOpacity))
        case .glass:
            RoundedRectangle(cornerRadius: 8)
                .fill(.ultraThinMaterial)
                .opacity(store.backgroundOpacity + 0.35)
        }
    }

    private func styledText(_ text: String) -> some View {
        let outline = store.outlineWidth
        return Text(text)
            .font(store.fontStyle.font(size: store.fontSize))
            .multilineTextAlignment(.center)
            .foregroundStyle(.white)
            // Outline: dark copies offset in 4 directions
            // (SwiftUI Text has no stroke); width 0 = off.
            .shadow(color: outline > 0 ? .black : .clear,
                    radius: 0, x: outline, y: 0)
            .shadow(color: outline > 0 ? .black : .clear,
                    radius: 0, x: -outline, y: 0)
            .shadow(color: outline > 0 ? .black : .clear,
                    radius: 0, x: 0, y: outline)
            .shadow(color: outline > 0 ? .black : .clear,
                    radius: 0, x: 0, y: -outline)
            .shadow(color: store.shadowRadius > 0
                        ? .black.opacity(0.8) : .clear,
                    radius: store.shadowRadius, y: 1)
    }
}

/// On-picture subtitle position panel: a compact card
/// pinned to the top of the player (opened from the
/// subtitle sheet's 「在画面上调节位置」), so the sample
/// subtitle PlayerView overlays on the picture stays
/// visible and follows the sliders live — the sheet
/// itself covers the bottom of the picture on iPhone,
/// which is exactly where the subtitle sits. Sliders
/// bind straight to SubtitleStore (persisted on write,
/// same values the sheet edits).
struct SubtitlePositionPanel: View {
    @ObservedObject private var store = SubtitleStore.shared
    var onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("字幕位置")
                    .font(.subheadline.bold())
                Text("示例字幕在画面上实时跟随")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.65))
                Spacer()
                Button("完成") { onDone() }
                    .font(.subheadline.bold())
                    .accessibilityIdentifier(
                        "subtitle-panel-done")
            }
            HStack(spacing: 10) {
                Text(SubtitlePosition
                    .horizontalLabel(store.offsetX))
                    .font(.caption)
                    .frame(width: 92, alignment: .leading)
                Slider(value: $store.offsetX,
                       in: SubtitlePosition
                           .horizontalRange,
                       step: 0.01)
                    .accessibilityIdentifier(
                        "subtitle-panel-offset-x")
            }
            HStack(spacing: 10) {
                Text(SubtitlePosition
                    .verticalLabel(store.offsetY))
                    .font(.caption)
                    .frame(width: 92, alignment: .leading)
                Slider(value: $store.offsetY,
                       in: SubtitlePosition.verticalRange,
                       step: 0.01)
                    .accessibilityIdentifier(
                        "subtitle-panel-offset-y")
            }
            Button {
                store.resetPosition()
            } label: {
                Label("重置到默认底部",
                      systemImage:
                        "arrow.counterclockwise")
                    .font(.caption)
            }
            .disabled(store.isPositionDefault)
            .accessibilityIdentifier(
                "subtitle-panel-position-reset")
        }
        .foregroundStyle(.white)
        .padding(14)
        .frame(maxWidth: 560)
        .background(.ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(.white.opacity(0.18)))
        .shadow(color: .black.opacity(0.35),
                radius: 16, y: 6)
        .padding(.horizontal, 16)
        .accessibilityIdentifier("subtitle-position-panel")
    }
}
