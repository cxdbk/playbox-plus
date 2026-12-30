import Foundation

/// Global queue for direct file downloads （云盘下载到本地 /
/// 选集下载）: one at a time, the rest wait in line instead of
/// all hammering the network at once with only a local %
/// spinner in whichever view started them (v1.8.66 user
/// request: 添加下载队列，显示实时速度、大小、预估剩余时间）.
/// Shown at the top of the 任务 tab; P2P/cloud tasks keep
/// their own sections below with the same speed/size/ETA line.
@MainActor
final class DownloadQueue: ObservableObject {
    static let shared = DownloadQueue()

    enum Status: String {
        case waiting, downloading, paused, completed, failed
        var label: String {
            switch self {
            case .waiting: return "排队中"
            case .downloading: return "下载中"
            case .paused: return "已暂停"
            case .completed: return "已完成"
            case .failed: return "失败"
            }
        }
    }

    struct Item: Identifiable {
        let id = UUID()
        var title: String
        var totalBytes: Int64
        var downloadedBytes: Int64 = 0
        var speedBytesPerSecond: Double = 0
        var status: Status = .waiting
        var errorText: String?
        var lastReportAt = Date()
        var lastReportBytes: Int64 = 0

        var fraction: Double {
            guard totalBytes > 0 else { return 0 }
            return min(Double(downloadedBytes)
                       / Double(totalBytes), 1)
        }
        var etaSeconds: Double? {
            guard status == .downloading,
                  speedBytesPerSecond > 0,
                  totalBytes > downloadedBytes else { return nil }
            return Double(totalBytes - downloadedBytes)
                / speedBytesPerSecond
        }
        var sizeText: String {
            let done = PBFormat.bytes(downloadedBytes)
            guard totalBytes > 0 else { return "已下载 \(done)" }
            let total = PBFormat.bytes(totalBytes)
            return "\(done) / \(total)"
        }
        var speedText: String {
            guard status == .downloading else { return status.label }
            guard speedBytesPerSecond > 0 else { return "0 KB/s" }
            return PBFormat.bytes(Int64(speedBytesPerSecond)) + "/s"
        }
        var etaText: String {
            guard let eta = etaSeconds else {
                return status == .downloading ? "剩余 --" : ""
            }
            return "剩余 " + Self.durationText(eta)
        }
        static func durationText(_ seconds: Double) -> String {
            let s = Int(seconds.rounded())
            if s < 60 { return "约 \(max(s, 1)) 秒" }
            if s < 3600 { return "约 \(s / 60) 分 \(s % 60) 秒" }
            return "约 \(s / 3600) 小时 \(s % 3600 / 60) 分"
        }
    }

    @Published private(set) var items: [Item] = []
    /// Progress publish coalescing: URLSession chunk
    /// callbacks fire far faster than the eye (or the
    /// list) needs; each report mutating @Published
    /// items re-renders the whole 任务 tab. Reports
    /// inside the throttle window are kept as pending
    /// and flushed trailing-edge, so the row never
    /// ends stale (pause/complete flush immediately
    /// through their own status updates).
    private var publishThrottles: [UUID: ProgressPublishThrottle] = [:]
    private var pendingReports: [UUID: DownloadProgressInfo] = [:]
    private var flushScheduled: Set<UUID> = []
    private var runningID: UUID?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var controls: [UUID: DownloadControl] = [:]
    private var deletedIDs: Set<UUID> = []

    private init() {
        // UI-test seed: one live queue row so speed/size/ETA
        // rendering is asserted without a real download.
        if ProcessInfo.processInfo.arguments
            .contains("--uitest-download-queue") {
            var item = Item(title: "uitest-queue.mp4",
                            totalBytes: 200_000_000)
            item.downloadedBytes = 50_000_000
            item.speedBytesPerSecond = 5_000_000
            item.status = .downloading
            items = [item]
        }
    }

    var hasActive: Bool {
        items.contains {
            $0.status == .waiting || $0.status == .downloading
                || $0.status == .paused
        }
    }

    /// Pause a waiting or downloading item (v1.8.72 user
    /// request). Downloading pauses through the control,
    /// which cancels the URLSession task keeping resume
    /// data; the queue slot is held so resume continues
    /// in place instead of re-queueing behind others.
    func pause(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }),
              item.status == .waiting
                || item.status == .downloading else { return }
        if let pending = pendingReports[id] {
            pendingReports[id] = nil
            applyReport(id, info: pending)
        }
        update(id) {
            $0.status = .paused
            $0.speedBytesPerSecond = 0
        }
        controls[id]?.pause()
        wakeWaiters()
    }

    func resume(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }),
              item.status == .paused else { return }
        let isRunning = runningID == id
        update(id) {
            $0.status = isRunning ? .downloading : .waiting
            $0.lastReportAt = Date()
            $0.lastReportBytes = $0.downloadedBytes
        }
        if isRunning { controls[id]?.resume() }
        wakeWaiters()
    }

    /// Delete: waiting items never start, downloading /
    /// paused items cancel their transfer; the row is
    /// removed (not marked failed) and the caller sees
    /// CancellationError.
    func delete(_ id: UUID) {
        guard items.contains(where: { $0.id == id }) else { return }
        deletedIDs.insert(id)
        pendingReports[id] = nil
        publishThrottles[id] = nil
        items.removeAll { $0.id == id }
        controls[id]?.cancel()
        wakeWaiters()
    }

    /// Enqueue and run `operation` when its turn comes. The
    /// operation reports byte progress through the first
    /// closure and hands the control to the downloader so
    /// pause/resume/delete reach the live transfer.
    func perform<T>(
        title: String, totalBytes: Int64,
        operation: @escaping (
            @escaping @Sendable (DownloadProgressInfo) -> Void,
            DownloadControl
        ) async throws -> T
    ) async throws -> T {
        let item = Item(title: title, totalBytes: totalBytes)
        let control = DownloadControl()
        items.append(item)
        controls[item.id] = control
        defer { controls[item.id] = nil }
        try await acquire(item.id)
        update(item.id) {
            if $0.status != .paused { $0.status = .downloading }
            $0.lastReportAt = Date()
        }
        defer { release(item.id) }
        do {
            let result = try await operation({ [weak self] info in
                Task { @MainActor in
                    self?.report(item.id, info: info)
                }
            }, control)
            if deletedIDs.contains(item.id) {
                deletedIDs.remove(item.id)
                throw CancellationError()
            }
            update(item.id) {
                $0.status = .completed
                if $0.totalBytes > 0 {
                    $0.downloadedBytes = $0.totalBytes
                }
                $0.speedBytesPerSecond = 0
            }
            return result
        } catch {
            if deletedIDs.contains(item.id)
                || error is CancellationError {
                deletedIDs.remove(item.id)
                items.removeAll { $0.id == item.id }
                throw CancellationError()
            }
            update(item.id) {
                $0.status = .failed
                $0.errorText = error.localizedDescription
                $0.speedBytesPerSecond = 0
            }
            throw error
        }
    }

    func clearFinished() {
        for item in items where item.status == .completed
            || item.status == .failed {
            pendingReports[item.id] = nil
            publishThrottles[item.id] = nil
        }
        items.removeAll {
            $0.status == .completed || $0.status == .failed
        }
    }

    private func report(_ id: UUID, info: DownloadProgressInfo) {
        guard items.first(where: { $0.id == id })?.status
            == .downloading else { return }
        var throttle = publishThrottles[id]
            ?? ProgressPublishThrottle()
        let isFinal = info.totalBytes > 0
            && info.downloadedBytes >= info.totalBytes
        guard throttle.shouldPublish(
            now: Date(), isFinal: isFinal) else {
            publishThrottles[id] = throttle
            pendingReports[id] = info
            scheduleFlush(id, delay: throttle.flushDelay(now: Date()))
            return
        }
        publishThrottles[id] = throttle
        pendingReports[id] = nil
        applyReport(id, info: info)
    }

    private func scheduleFlush(_ id: UUID, delay: TimeInterval) {
        guard !flushScheduled.contains(id) else { return }
        flushScheduled.insert(id)
        Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(max(delay, 0.01) * 1_000_000_000))
            guard let self else { return }
            self.flushScheduled.remove(id)
            guard let pending = self.pendingReports[id]
            else { return }
            self.pendingReports[id] = nil
            // Re-enter report(): the throttle window has
            // lapsed, so this publishes (or re-queues if
            // a fresher report just published).
            self.report(id, info: pending)
        }
    }

    private func applyReport(_ id: UUID,
                             info: DownloadProgressInfo) {
        update(id) { item in
            if info.totalBytes > 0 {
                item.totalBytes = info.totalBytes
            }
            let now = Date()
            let elapsed = now.timeIntervalSince(item.lastReportAt)
            if elapsed >= 0.4,
               info.downloadedBytes >= item.lastReportBytes {
                let instant = Double(info.downloadedBytes
                                     - item.lastReportBytes)
                    / elapsed
                item.speedBytesPerSecond =
                    item.speedBytesPerSecond == 0
                    ? instant
                    : item.speedBytesPerSecond * 0.5
                        + instant * 0.5
                item.lastReportAt = now
                item.lastReportBytes = info.downloadedBytes
            }
            item.downloadedBytes = info.downloadedBytes
        }
    }

    private func update(_ id: UUID, _ mutate: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id })
        else { return }
        mutate(&items[index])
    }

    /// Wait for the single slot, honouring pause (a paused
    /// waiting item does not take the slot) and delete.
    private func acquire(_ id: UUID) async throws {
        while true {
            if deletedIDs.contains(id) {
                deletedIDs.remove(id)
                throw CancellationError()
            }
            let status = items.first(where: { $0.id == id })?
                .status
            if runningID == nil, status == .waiting {
                runningID = id
                return
            }
            await withCheckedContinuation {
                waiters.append($0)
            }
        }
    }

    private func release(_ id: UUID) {
        if runningID == id { runningID = nil }
        wakeWaiters()
    }

    private func wakeWaiters() {
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}
