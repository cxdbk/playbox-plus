import Foundation
import UIKit

/// Failure memory for cover loads: a cover that just
/// failed (403 CDN, dead host, undecodable bytes) is not
/// retried on every scroll pass / grid re-render. Entries
/// expire after `ttl` so a transient failure heals on its
/// own, and the table is capped so a long session cannot
/// grow it without bound.
struct CoverNegativeCache {
    var ttl: TimeInterval
    var limit: Int
    private var failures: [String: Date] = [:]

    // Explicit init: the private `failures` table
    // makes the memberwise initializer private, so
    // tests/callers could not pass ttl/limit.
    init(ttl: TimeInterval = 120, limit: Int = 512) {
        self.ttl = ttl
        self.limit = limit
    }

    var count: Int { failures.count }

    func isBlocked(_ key: String, now: Date) -> Bool {
        guard let failedAt = failures[key] else {
            return false
        }
        return now.timeIntervalSince(failedAt) < ttl
    }

    mutating func recordFailure(_ key: String, now: Date) {
        if failures.count >= limit, failures[key] == nil {
            // Drop expired first; if still full, drop the
            // oldest half rather than clearing everything
            // (a clear would re-arm every retry storm at
            // once).
            failures = failures.filter {
                now.timeIntervalSince($0.value) < ttl
            }
            if failures.count >= limit {
                let oldest = failures
                    .sorted { $0.value < $1.value }
                    .prefix(limit / 2)
                for (oldKey, _) in oldest {
                    failures[oldKey] = nil
                }
            }
        }
        failures[key] = now
    }

    mutating func recordSuccess(_ key: String) {
        failures[key] = nil
    }
}

/// Shared cover-load coordinator for the poster grids
/// （视频源 PosterImage, 光鸭 CoverImage), mirroring what
/// MountedVideoThumbnailer already does for local files:
///
/// - identical in-flight keys share one load (the same
///   cover in several cells / a re-render mid-load no
///   longer starts parallel downloads of the same URL);
/// - at most `maxConcurrent` loads run at once, the rest
///   queue FIFO, so a fast scroll cannot open dozens of
///   image requests that starve the visible cells;
/// - failures land in a negative cache (see above)
///   instead of retrying the full candidate chain —
///   direct attempts plus the 25s backend proxy — for
///   every cell appearance.
///
/// The operation returns the decoded image or nil; the
/// caller keeps owning its decoded-image NSCache.
final class CoverLoadGate: @unchecked Sendable {
    static let shared = CoverLoadGate(maxConcurrent: 6)

    private let lock = NSLock()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    private var negative = CoverNegativeCache()
    private let semaphore: CoverSemaphore

    init(maxConcurrent: Int,
         negativeTTL: TimeInterval = 120) {
        semaphore = CoverSemaphore(permits: maxConcurrent)
        negative.ttl = negativeTTL
    }

    func load(
        key: String,
        operation: @escaping @Sendable () async -> UIImage?
    ) async -> UIImage? {
        lock.lock()
        if negative.isBlocked(key, now: Date()) {
            lock.unlock()
            return nil
        }
        if let existing = inFlight[key] {
            lock.unlock()
            return await existing.value
        }
        let task = Task<UIImage?, Never> { [self] in
            await semaphore.acquire()
            let image = await operation()
            await semaphore.release()
            lock.lock()
            inFlight[key] = nil
            if image == nil {
                negative.recordFailure(key, now: Date())
            } else {
                negative.recordSuccess(key)
            }
            lock.unlock()
            return image
        }
        inFlight[key] = task
        lock.unlock()
        return await task.value
    }

    /// Decoded-memory cost for NSCache accounting
    /// (RGBA bytes at pixel size).
    static func cost(of image: UIImage) -> Int {
        let pixels = image.size.width * image.scale
            * image.size.height * image.scale
        return max(1, Int(pixels * 4))
    }
}

/// Counting semaphore for async callers: waiters suspend
/// instead of blocking a cooperative thread. A waiter
/// whose cell scrolled away still runs eventually and
/// warms the cache; the permit count bounds total work
/// regardless (same trade-off as the thumbnail gate).
actor CoverSemaphore {
    private var permits: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(permits: Int) { self.permits = max(1, permits) }

    func acquire() async {
        if permits > 0 {
            permits -= 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            permits += 1
        } else {
            waiters.removeFirst().resume()
        }
    }
}
