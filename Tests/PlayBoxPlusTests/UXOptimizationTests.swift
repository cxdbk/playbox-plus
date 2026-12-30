import XCTest
import UIKit
@testable import PlayBoxPlus

/// User-experience round: progress publish throttling,
/// shared byte formatting, cover-load gate (dedup /
/// concurrency / negative cache), playback-rate memory,
/// and continue-watching history entries.
final class UXOptimizationTests: XCTestCase {

    // MARK: - ProgressPublishThrottle

    func testThrottlePublishesFirstThenCoalesces() {
        var throttle = ProgressPublishThrottle(interval: 0.25)
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(throttle.shouldPublish(now: t0))
        XCTAssertFalse(throttle.shouldPublish(
            now: t0.addingTimeInterval(0.1)))
        XCTAssertFalse(throttle.shouldPublish(
            now: t0.addingTimeInterval(0.24)))
        XCTAssertTrue(throttle.shouldPublish(
            now: t0.addingTimeInterval(0.25)))
    }

    func testThrottleAlwaysPublishesFinalAndImportant() {
        var throttle = ProgressPublishThrottle(interval: 10)
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(throttle.shouldPublish(now: t0))
        XCTAssertTrue(throttle.shouldPublish(
            now: t0.addingTimeInterval(0.01), isFinal: true))
        XCTAssertTrue(throttle.shouldPublish(
            now: t0.addingTimeInterval(0.02),
            isImportant: true))
        XCTAssertFalse(throttle.shouldPublish(
            now: t0.addingTimeInterval(0.03)))
    }

    func testThrottleFlushDelay() {
        var throttle = ProgressPublishThrottle(interval: 0.4)
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(throttle.flushDelay(now: t0), 0)
        _ = throttle.shouldPublish(now: t0)
        XCTAssertEqual(
            throttle.flushDelay(
                now: t0.addingTimeInterval(0.1)),
            0.3, accuracy: 0.001)
        XCTAssertEqual(
            throttle.flushDelay(
                now: t0.addingTimeInterval(1)), 0)
    }

    // MARK: - PBFormat

    func testPBFormatMatchesByteCountFormatter() {
        for bytes: Int64 in [0, 512, 1_500, 5_000_000,
                             200_000_000, 3_221_225_472] {
            XCTAssertEqual(
                PBFormat.bytes(bytes),
                ByteCountFormatter.string(
                    fromByteCount: bytes, countStyle: .file))
        }
        XCTAssertTrue(PBFormat.bytesPerSecond(5_000_000)
            .hasSuffix("/s"))
    }

    // MARK: - CoverNegativeCache

    func testNegativeCacheBlocksUntilTTL() {
        var cache = CoverNegativeCache(ttl: 120)
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertFalse(cache.isBlocked("a", now: t0))
        cache.recordFailure("a", now: t0)
        XCTAssertTrue(cache.isBlocked(
            "a", now: t0.addingTimeInterval(119)))
        XCTAssertFalse(cache.isBlocked(
            "a", now: t0.addingTimeInterval(121)))
        cache.recordSuccess("a")
        XCTAssertFalse(cache.isBlocked("a", now: t0))
    }

    func testNegativeCacheIsCapped() {
        var cache = CoverNegativeCache(ttl: 10_000, limit: 8)
        let t0 = Date(timeIntervalSince1970: 1_000)
        for index in 0..<40 {
            cache.recordFailure(
                "k\(index)",
                now: t0.addingTimeInterval(Double(index)))
        }
        XCTAssertLessThanOrEqual(cache.count, 8)
        // Newest failure is still remembered.
        XCTAssertTrue(cache.isBlocked(
            "k39", now: t0.addingTimeInterval(40)))
    }

    // MARK: - CoverLoadGate

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        private var peak = 0
        private var running = 0
        func begin() {
            lock.lock()
            value += 1
            running += 1
            peak = max(peak, running)
            lock.unlock()
        }
        func end() {
            lock.lock(); running -= 1; lock.unlock()
        }
        var count: Int { lock.lock(); defer { lock.unlock() }
            return value }
        var peakRunning: Int { lock.lock()
            defer { lock.unlock() }; return peak }
    }

    func testCoverGateDeduplicatesInFlight() async {
        let gate = CoverLoadGate(maxConcurrent: 4)
        let counter = Counter()
        let image = UIImage()
        let operation: @Sendable () async -> UIImage? = {
            counter.begin()
            try? await Task.sleep(nanoseconds: 50_000_000)
            counter.end()
            return image
        }
        async let first = gate.load(key: "same",
                                    operation: operation)
        async let second = gate.load(key: "same",
                                     operation: operation)
        let results = await (first, second)
        XCTAssertNotNil(results.0)
        XCTAssertNotNil(results.1)
        XCTAssertEqual(counter.count, 1)
    }

    func testCoverGateCapsConcurrency() async {
        let gate = CoverLoadGate(maxConcurrent: 2)
        let counter = Counter()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<6 {
                group.addTask {
                    _ = await gate.load(key: "k\(index)") {
                        counter.begin()
                        try? await Task.sleep(
                            nanoseconds: 30_000_000)
                        counter.end()
                        return UIImage()
                    }
                }
            }
        }
        XCTAssertEqual(counter.count, 6)
        XCTAssertLessThanOrEqual(counter.peakRunning, 2)
    }

    func testCoverGateNegativeCachesFailures() async {
        let gate = CoverLoadGate(maxConcurrent: 2,
                                 negativeTTL: 120)
        let counter = Counter()
        for _ in 0..<3 {
            let result = await gate.load(key: "dead") {
                counter.begin()
                counter.end()
                return nil
            }
            XCTAssertNil(result)
        }
        XCTAssertEqual(counter.count, 1)
    }

    func testCoverCostIsPixelBytes() {
        let image = UIGraphicsImageRenderer(
            size: CGSize(width: 10, height: 20)).image { _ in }
        XCTAssertGreaterThan(CoverLoadGate.cost(of: image), 0)
    }

    // MARK: - PlayerRateMemory

    func testRateSanitizedSnapsToOffered() {
        XCTAssertEqual(PlayerRateMemory.sanitized(1.5), 1.5)
        XCTAssertEqual(PlayerRateMemory.sanitized(1.4), 1.5)
        XCTAssertEqual(PlayerRateMemory.sanitized(0.9), 1)
        XCTAssertEqual(PlayerRateMemory.sanitized(99), 3)
        XCTAssertEqual(PlayerRateMemory.sanitized(0), 1)
        XCTAssertEqual(PlayerRateMemory.sanitized(-2), 1)
        XCTAssertEqual(PlayerRateMemory.sanitized(.nan), 1)
        XCTAssertEqual(PlayerRateMemory.sanitized(.infinity), 1)
    }

    func testRateStoredRoundTrip() {
        let suite = "pb-rate-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
        }
        XCTAssertEqual(
            PlayerRateMemory.stored(defaults: defaults), 1)
        PlayerRateMemory.store(1.25, defaults: defaults)
        XCTAssertEqual(
            PlayerRateMemory.stored(defaults: defaults), 1.25)
        // A corrupt/foreign value snaps instead of
        // playing at a surprise speed.
        defaults.set(Float(7), forKey: "playbox.playerRate")
        XCTAssertEqual(
            PlayerRateMemory.stored(defaults: defaults), 3)
    }

    // MARK: - Continue watching

    private func entry(position: Double,
                       duration: Double?) -> PlayHistoryEntry {
        PlayHistoryEntry(
            urlString: "file:///tmp/a.mp4", title: "a",
            isLocal: true, lastPlayed: Date(),
            position: position, duration: duration)
    }

    func testContinueWatchingRules() {
        XCTAssertFalse(entry(position: 3, duration: 600)
            .isContinueWatching)
        XCTAssertTrue(entry(position: 300, duration: 600)
            .isContinueWatching)
        // Finished (within the last 10s) drops out.
        XCTAssertFalse(entry(position: 595, duration: 600)
            .isContinueWatching)
        // Legacy entry without duration still qualifies.
        XCTAssertTrue(entry(position: 300, duration: nil)
            .isContinueWatching)
        XCTAssertEqual(
            entry(position: 300, duration: 600)
                .progressFraction, 0.5)
        XCTAssertNil(entry(position: 300, duration: nil)
            .progressFraction)
        XCTAssertEqual(
            entry(position: 300, duration: 600)
                .remainingSeconds, 300)
    }

    func testHistoryDecodesLegacyJSONWithoutDuration() throws {
        let legacy = """
        [{"urlString":"file:///tmp/a.mp4","title":"a",
          "isLocal":true,"lastPlayed":0,"position":42}]
        """
        // Date encodes as seconds since 2001 by default.
        let entries = try JSONDecoder().decode(
            [PlayHistoryEntry].self,
            from: Data(legacy.utf8))
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].position, 42)
        XCTAssertNil(entries[0].duration)
        XCTAssertTrue(entries[0].isContinueWatching)
    }
}
