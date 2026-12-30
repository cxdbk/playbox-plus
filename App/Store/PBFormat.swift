import Foundation

/// Shared byte-count formatting. The class method
/// `ByteCountFormatter.string(fromByteCount:countStyle:)`
/// allocates a fresh formatter per call, and the task /
/// queue rows call it several times per render while
/// progress ticks re-render the list — one reused
/// instance behind a lock (formatters are not documented
/// thread-safe) removes that churn.
enum PBFormat {
    private static let lock = NSLock()
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static func bytes(_ count: Int64) -> String {
        lock.lock()
        defer { lock.unlock() }
        return byteFormatter.string(fromByteCount: count)
    }

    /// "12.3 MB/s" for download rows.
    static func bytesPerSecond(_ count: Int64) -> String {
        bytes(count) + "/s"
    }
}

/// Coalesces high-frequency progress reports before they
/// mutate @Published state. URLSession chunk callbacks and
/// engine ticks can fire many times a second; every
/// mutation re-renders the whole task list. Publish at
/// most every `interval`, but always publish the first
/// report, completion, and any report the caller marks
/// important (status / file-list change). Skipped reports
/// are the caller's to keep as "pending" and flush when
/// the interval lapses, so the UI never ends stale.
struct ProgressPublishThrottle {
    var interval: TimeInterval = 0.25
    private(set) var lastPublishedAt: Date?

    mutating func shouldPublish(
        now: Date,
        isFinal: Bool = false,
        isImportant: Bool = false
    ) -> Bool {
        if isFinal || isImportant || lastPublishedAt == nil {
            lastPublishedAt = now
            return true
        }
        guard let last = lastPublishedAt,
              now.timeIntervalSince(last) >= interval
        else { return false }
        lastPublishedAt = now
        return true
    }

    /// Seconds until a skipped report may be flushed;
    /// 0 when publishing is allowed right now.
    func flushDelay(now: Date) -> TimeInterval {
        guard let last = lastPublishedAt else { return 0 }
        return max(0, interval - now.timeIntervalSince(last))
    }

    mutating func reset() {
        lastPublishedAt = nil
    }
}
