import Foundation
import UIKit

/// 回前台剪贴板磁链检测 (v1.8.110): when the app
/// returns to the foreground and the clipboard gained
/// a magnet/ed2k link while we were away, fill 首页's
/// parse box with it — never overwriting input the
/// user is in the middle of.
///
/// iOS paste-banner hygiene: reading
/// UIPasteboard.string programmatically shows the
/// system "pasted from …" banner, so we only read
/// when it can possibly pay off:
/// - changeCount gate: the count is snapshotted when
///   the app backgrounds (and persisted, so a kill
///   while away still works) and consumed on check.
///   Unchanged clipboard — including links this app
///   itself copied while active — is never read.
/// - hasStrings gate: no text, no read. (There is no
///   pattern API that can test for a magnet URI
///   without reading; detectPatterns covers web
///   URLs/numbers only, and a magnet copied as plain
///   text matches neither reliably.)
/// - occupied gate: if the parse box has input, the
///   check defers without reading at all; it runs
///   when the box is cleared.
/// So at most one read (one banner) per clipboard
/// change made outside the app, and none at all on
/// plain foreground returns.
enum ClipboardMagnet {
    static let lastSeenKey = "pb-clipboard-change-count"

    /// First valid magnet/ed2k link in clipboard text
    /// (links often arrive wrapped in share text).
    /// Trailing sentence punctuation is trimmed, and
    /// the candidate must actually parse — a bare
    /// "magnet:" mention is not a link.
    static func extractLink(from text: String)
        -> String? {
        if let magnet = firstMatch(
            pattern: "magnet:\\?[^\\s\"'<>]+",
            in: text),
           (try? MagnetLinkParser.parse(magnet)) != nil {
            return magnet
        }
        if let ed2k = firstMatch(
            pattern: "ed2k://\\|file\\|[^\\s\"'<>]+",
            in: text),
           let parsed = try? Ed2kLinkParser.parse(ed2k),
           parsed.kind == .file {
            return ed2k
        }
        return nil
    }

    private static func firstMatch(pattern: String,
                                   in text: String)
        -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive]),
              let match = regex.firstMatch(
                  in: text,
                  range: NSRange(
                      location: 0,
                      length: (text as NSString).length))
        else { return nil }
        var candidate = (text as NSString)
            .substring(with: match.range)
        while let last = candidate.last,
              ".,;:!?。，；：！？)）]】」』".contains(last) {
            candidate.removeLast()
        }
        return candidate.isEmpty ? nil : candidate
    }

    /// Whether a foreground return may read the
    /// clipboard at all. nil lastSeen (first run)
    /// baselines instead of reading.
    static func shouldRead(changeCount: Int,
                           lastSeen: Int?,
                           hasStrings: Bool) -> Bool {
        guard let lastSeen else { return false }
        return changeCount != lastSeen && hasStrings
    }

    private static var lastSeen: Int? {
        get {
            UserDefaults.standard
                .object(forKey: lastSeenKey) as? Int
        }
        set {
            if let newValue {
                UserDefaults.standard.set(
                    newValue, forKey: lastSeenKey)
            } else {
                UserDefaults.standard.removeObject(
                    forKey: lastSeenKey)
            }
        }
    }

    /// Snapshot on backgrounding: copies this app made
    /// while active (复制磁链 / 复制番号 / 日志…) must
    /// not retrigger a read — or a banner — on return.
    @MainActor
    static func noteBackgrounded() {
        guard !TaskStore.isUITest else { return }
        lastSeen = UIPasteboard.general.changeCount
    }

    /// Foreground check. Sets
    /// store.pendingClipboardLink for 首页's parse
    /// section to consume (it re-checks occupancy at
    /// consume time and toasts either way).
    @MainActor
    static func checkOnForeground(store: TaskStore) {
        guard !TaskStore.isUITest else { return }
        let pasteboard = UIPasteboard.general
        let count = pasteboard.changeCount
        guard shouldRead(changeCount: count,
                         lastSeen: lastSeen,
                         hasStrings: pasteboard.hasStrings)
        else {
            // First run baselines; an unchanged count
            // is already the baseline. A changed count
            // with no strings is consumed so the next
            // return does not re-check it.
            if lastSeen == nil || count != lastSeen {
                lastSeen = count
            }
            return
        }
        guard !store.parseBoxOccupied else {
            // Don't read (no banner) and don't consume:
            // the parse section re-runs this check when
            // the user clears the box.
            store.clipboardCheckDeferred = true
            return
        }
        lastSeen = count
        guard let text = pasteboard.string,
              let link = extractLink(from: text)
        else { return }
        store.pendingClipboardLink = link
    }
}
