import AVFoundation
import SwiftUI
import UIKit

/// Simple trim for a video inside a mounted folder.
///
/// The source file is never modified: the selected range is
/// exported with AVAssetExportSession into the app's
/// 已下载文件 directory (Documents/Downloads, the same
/// directory TaskStore.downloadsDirectory exposes and
/// LocalFilesView lists), so the clip shows up there for
/// playback / deletion like any downloaded file.
///
/// Format strategy: mp4/mov/m4v sources only (the formats
/// AVFoundation can read and write natively). Export tries
/// passthrough (lossless, fast) into the source's container
/// family first — mov stays mov, mp4/m4v become mp4 — and
/// falls back to a HighestQuality re-encode (H.264/AAC),
/// then to the other container, before reporting failure
/// with every attempt's reason. Other containers (mkv/avi/
/// webm/…) have no trim entry at all: AVFoundation cannot
/// decode them, and pretending otherwise would only fail
/// at export time.
///
/// Security scope: the mount's root folder scope stays open
/// in MountedFolderStore for as long as it is mounted; this
/// view additionally opens a balanced scope on the file URL
/// itself for its whole lifetime (load, frame previews and
/// export), and re-checks the mount is still available
/// before exporting.

// MARK: - Pure logic (unit-tested)

enum VideoTrimLogic {
    /// Shortest selectable clip, seconds.
    static let minDuration: Double = 0.5

    /// Extensions AVFoundation can both read and export.
    static let trimmableExtensions: Set<String> = [
        "mp4", "mov", "m4v",
    ]

    static func isTrimmable(fileExtension ext: String) -> Bool {
        trimmableExtensions.contains(ext.lowercased())
    }

    static func isTrimmable(fileName: String) -> Bool {
        isTrimmable(
            fileExtension: (fileName as NSString).pathExtension)
    }

    /// Clamp a proposed range into [0, duration], keeping at
    /// least `minDuration` selected when the video is long
    /// enough. Non-finite inputs fall back to the full range.
    static func clampedRange(
        start: Double, end: Double, duration: Double,
        minDuration: Double = VideoTrimLogic.minDuration
    ) -> (start: Double, end: Double) {
        guard duration.isFinite, duration > 0 else {
            return (0, 0)
        }
        let wanted = minDuration.isFinite
            ? max(0, minDuration) : 0
        var lo = start.isFinite ? start : 0
        var hi = end.isFinite ? end : duration
        lo = min(max(lo, 0), duration)
        hi = min(max(hi, 0), duration)
        if hi < lo { swap(&lo, &hi) }
        if duration <= wanted { return (0, duration) }
        if hi - lo < wanted {
            hi = min(duration, lo + wanted)
            if hi - lo < wanted {
                lo = max(0, hi - wanted)
            }
        }
        return (lo, hi)
    }

    /// Start-slider value: never past `end - minDuration`.
    static func adjustedStart(
        _ proposed: Double, end: Double, duration: Double,
        minDuration: Double = VideoTrimLogic.minDuration
    ) -> Double {
        clampedRange(start: proposed, end: end,
                     duration: duration,
                     minDuration: minDuration).start
    }

    /// End-slider value: never before `start + minDuration`.
    static func adjustedEnd(
        _ proposed: Double, start: Double, duration: Double,
        minDuration: Double = VideoTrimLogic.minDuration
    ) -> Double {
        clampedRange(start: start, end: proposed,
                     duration: duration,
                     minDuration: minDuration).end
    }

    /// "0:05.3" / "1:02:03.5" — tenths, because trim points
    /// are picked at sub-second precision.
    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else {
            return "0:00.0"
        }
        let tenths = Int((seconds * 10).rounded())
        let tenth = tenths % 10
        let totalSeconds = tenths / 10
        let second = totalSeconds % 60
        let minute = (totalSeconds / 60) % 60
        let hour = totalSeconds / 3600
        if hour > 0 {
            return String(format: "%d:%02d:%02d.%d",
                          hour, minute, second, tenth)
        }
        return String(format: "%d:%02d.%d",
                      minute, second, tenth)
    }

    /// "name-trim-1.2s-5.8s" (no extension). Path-hostile
    /// characters in the source name become "_".
    static func outputBaseName(
        sourceFileName: String, start: Double, end: Double
    ) -> String {
        var base = (sourceFileName as NSString)
            .deletingPathExtension
        for hostile in ["/", ":", "\\"] {
            base = base.replacingOccurrences(
                of: hostile, with: "_")
        }
        // Also strip leading dots: a hidden source
        // (".clip.mp4") must not export to a hidden file,
        // which the 已下载 list skips (skipsHiddenFiles).
        base = base.trimmingCharacters(
            in: .whitespacesAndNewlines
                .union(CharacterSet(charactersIn: ".")))
        if base.isEmpty { base = "video" }
        return "\(base)-trim-\(tenthsText(start))s"
            + "-\(tenthsText(end))s"
    }

    private static func tenthsText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0.0" }
        return String(format: "%.1f", seconds)
    }

    /// First free "base.ext", "base-2.ext", … against the
    /// names already in the destination (case-insensitive,
    /// matching the filesystem). Never overwrites.
    static func uniqueFileName(
        base: String, fileExtension ext: String,
        existingNames: Set<String>
    ) -> String {
        let taken = Set(existingNames.map { $0.lowercased() })
        var candidate = "\(base).\(ext)"
        var suffix = 2
        while taken.contains(candidate.lowercased()) {
            candidate = "\(base)-\(suffix).\(ext)"
            suffix += 1
        }
        return candidate
    }

    enum ExportPresetKind: Equatable {
        /// Lossless container copy (AVAssetExportPresetPassthrough).
        case passthrough
        /// Re-encode (AVAssetExportPresetHighestQuality).
        case highestQuality
    }

    struct ExportPlan: Equatable {
        let preset: ExportPresetKind
        let fileExtension: String
    }

    /// Ordered export attempts for a source extension:
    /// passthrough in the source's container family, then a
    /// re-encode in the same container, then a re-encode in
    /// the other container. mov stays mov when possible;
    /// mp4/m4v (and anything else, defensively) become mp4.
    static func exportPlans(
        sourceExtension ext: String
    ) -> [ExportPlan] {
        let primary = ext.lowercased() == "mov" ? "mov" : "mp4"
        let secondary = primary == "mov" ? "mp4" : "mov"
        return [
            ExportPlan(preset: .passthrough,
                       fileExtension: primary),
            ExportPlan(preset: .highestQuality,
                       fileExtension: primary),
            ExportPlan(preset: .highestQuality,
                       fileExtension: secondary),
        ]
    }

    static func clampedProgress(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }

    struct Segment: Identifiable, Equatable {
        let id = UUID()
        var start: Double
        var end: Double
        var duration: Double { max(0, end - start) }
    }

    static func segmentsTotal(
        _ segments: [Segment]) -> Double {
        segments.reduce(0) { $0 + $1.duration }
    }

    static func outputBaseName(
        sourceFileName: String,
        segments: [Segment]) -> String {
        if segments.count == 1, let only = segments.first {
            return outputBaseName(
                sourceFileName: sourceFileName,
                start: only.start, end: only.end)
        }
        var base = (sourceFileName as NSString)
            .deletingPathExtension
        for hostile in ["/", ":", "\\"] {
            base = base.replacingOccurrences(
                of: hostile, with: "_")
        }
        base = base.trimmingCharacters(
            in: .whitespacesAndNewlines
                .union(CharacterSet(charactersIn: ".")))
        if base.isEmpty { base = "video" }
        return "\(base)-拼接\(segments.count)段"
    }
}

// MARK: - Trim sheet

struct VideoTrimView: View {
    let sourceURL: URL
    /// Mounted-folder source only: the mount authorization
    /// must still be alive. Downloaded files live in the
    /// app sandbox and pass nil — no scope check needed.
    let folder: MountedFolder?
    /// TaskStore.downloadsDirectory (Documents/Downloads).
    let downloadsDirectory: URL

    init(sourceURL: URL, folder: MountedFolder? = nil,
         downloadsDirectory: URL) {
        self.sourceURL = sourceURL
        self.folder = folder
        self.downloadsDirectory = downloadsDirectory
    }

    @ObservedObject private var mounts = MountedFolderStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var asset: AVURLAsset?
    @State private var duration: Double?
    @State private var start: Double = 0
    @State private var end: Double = 0
    @State private var loadError: String?

    @State private var previewImage: UIImage?
    @State private var previewTime: Double = 0
    @State private var previewIsStart = true
    @State private var previewTask: Task<Void, Never>?
    @State private var previewToken = UUID()
    @State private var imageGenerator: AVAssetImageGenerator?

    /// 拼接片段 (v1.8.119): empty = export the
    /// current range only; 添加片段 appends ranges
    /// that export concatenated in order.
    @State private var segments:
        [VideoTrimLogic.Segment] = []
    /// false = 新存到已下载文件, true = 覆盖原文件.
    @State private var overwriteOriginal = false
    @State private var confirmingOverwrite = false
    @State private var isExporting = false
    @State private var exportProgress: Double = 0
    @State private var exportStatus = ""
    @State private var exportSession: AVAssetExportSession?
    @State private var resultMessage: String?
    @State private var resultIsError = false

    /// Balanced security scope on the file URL itself, held
    /// for the sheet's lifetime on top of the mount root
    /// scope the store keeps open.
    @State private var scopedAccess = false

    private var selectedDuration: Double {
        max(0, end - start)
    }

    /// A video shorter than the minimum clip length can
    /// still be exported whole.
    private var effectiveMinDuration: Double {
        min(VideoTrimLogic.minDuration, duration ?? 0)
    }

    private var canExport: Bool {
        duration != nil && loadError == nil && !isExporting
            && selectedDuration >= effectiveMinDuration
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(sourceURL.lastPathComponent)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)

                    previewArea

                    if let loadError {
                        Label(loadError,
                              systemImage:
                                "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier(
                                "trim-load-error")
                    } else if duration == nil {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在读取视频…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        rangeControls
                        exportControls
                    }

                    Text("取段或多段拼接，优先无损导出（不转码），失败自动改用转码。可新存到「已下载文件」，也可覆盖原文件。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .pbContentWidth(PBLayout.column)
            }
            .navigationTitle("剪辑视频")
            .pbGlassBar(.navigationBar)
            .navigationBarTitleDisplayMode(.inline)
            .pbGlassBackground()
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") {
                        PBHaptics.tap()
                        dismiss()
                    }
                    .disabled(isExporting)
                    .accessibilityIdentifier("trim-close")
                }
            }
        }
        .interactiveDismissDisabled(isExporting)
        .confirmationDialog(
            "覆盖原文件？",
            isPresented: $confirmingOverwrite,
            titleVisibility: .visible) {
            Button("覆盖原文件", role: .destructive) {
                Task { await runExport() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("导出成功后用剪辑结果替换「\(sourceURL.lastPathComponent)」，原文件无法恢复。")
        }
        .task { await load() }
        .onDisappear {
            previewTask?.cancel()
            exportSession?.cancelExport()
            if scopedAccess {
                sourceURL.stopAccessingSecurityScopedResource()
                scopedAccess = false
            }
        }
    }

    // MARK: Preview

    private var previewArea: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18,
                             style: .continuous)
                .fill(Color.black.opacity(0.55))
            if let previewImage {
                Image(uiImage: previewImage)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "film")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 18,
                                    style: .continuous))
        .overlay(alignment: .bottomLeading) {
            if duration != nil {
                Text("预览 \(VideoTrimLogic.formatTime(previewTime))"
                     + (previewIsStart ? "（起点）" : "（终点）"))
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule()
                        .fill(Color.black.opacity(0.55)))
                    .padding(10)
            }
        }
        .accessibilityIdentifier("trim-preview")
    }

    // MARK: Range controls

    private var rangeControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            timeRow(label: "开始", value: start)
            Slider(value: startBinding,
                   in: 0...max(duration ?? 0, 0.1), step: 0.1)
                .tint(PBTheme.accent)
                .disabled(isExporting)
                .accessibilityIdentifier("trim-start-slider")
            timeRow(label: "结束", value: end)
            Slider(value: endBinding,
                   in: 0...max(duration ?? 0, 0.1), step: 0.1)
                .tint(PBTheme.accent)
                .disabled(isExporting)
                .accessibilityIdentifier("trim-end-slider")

            HStack {
                Text("已选 \(VideoTrimLogic.formatTime(selectedDuration))"
                     + " / 总时长 \(VideoTrimLogic.formatTime(duration ?? 0))")
                    .font(.subheadline.bold())
                    .accessibilityIdentifier("trim-range-summary")
                Spacer()
                Button("预览起点帧") {
                    PBHaptics.tap()
                    schedulePreview(at: start, isStart: true,
                                    immediate: true)
                }
                .font(.subheadline)
                .buttonStyle(.pbBordered())
                .disabled(isExporting)
                Button("预览终点帧") {
                    PBHaptics.tap()
                    schedulePreview(at: end, isStart: false,
                                    immediate: true)
                }
                .font(.subheadline)
                .buttonStyle(.pbBordered())
                .disabled(isExporting)
            }
            HStack {
                Button {
                    PBHaptics.tap()
                    segments.append(.init(
                        start: start, end: end))
                } label: {
                    Label("添加片段（拼接）",
                          systemImage: "plus.rectangle.on.rectangle")
                        .font(.subheadline)
                }
                .buttonStyle(.pbBordered())
                .disabled(isExporting)
                .accessibilityIdentifier("trim-add-segment")
                Spacer()
                if !segments.isEmpty {
                    Text("共 \(segments.count) 段 · "
                         + VideoTrimLogic.formatTime(
                            VideoTrimLogic
                                .segmentsTotal(segments)))
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(Array(segments.enumerated()),
                    id: \.element.id) { index, segment in
                HStack {
                    Text("片段 \(index + 1)："
                         + "\(VideoTrimLogic.formatTime(segment.start))"
                         + " – "
                         + "\(VideoTrimLogic.formatTime(segment.end))")
                        .font(.caption.monospacedDigit())
                    Spacer()
                    Button(role: .destructive) {
                        segments.removeAll {
                            $0.id == segment.id
                        }
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .disabled(isExporting)
                    .accessibilityLabel("删除片段 \(index + 1)")
                }
            }
            if !segments.isEmpty {
                Text("导出时按顺序拼接这些片段；当前滑杆范围不再单独导出。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .pbCard()
    }

    private func timeRow(label: String, value: Double) -> some View {
        HStack {
            Text(label).font(.subheadline)
            Spacer()
            Text(VideoTrimLogic.formatTime(value))
                .font(.subheadline.monospacedDigit().bold())
                .foregroundStyle(PBTheme.accent)
        }
    }

    private var startBinding: Binding<Double> {
        Binding(
            get: { start },
            set: { proposed in
                guard let duration else { return }
                start = VideoTrimLogic.adjustedStart(
                    proposed, end: end, duration: duration)
                schedulePreview(at: start, isStart: true)
            })
    }

    private var endBinding: Binding<Double> {
        Binding(
            get: { end },
            set: { proposed in
                guard let duration else { return }
                end = VideoTrimLogic.adjustedEnd(
                    proposed, start: start, duration: duration)
                schedulePreview(at: end, isStart: false)
            })
    }

    // MARK: Export controls

    private var exportControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("保存方式", selection: $overwriteOriginal) {
                Text("新存到已下载文件").tag(false)
                Text("覆盖原文件").tag(true)
            }
            .pickerStyle(.segmented)
            .disabled(isExporting)
            .accessibilityIdentifier("trim-save-mode")
            Button {
                PBHaptics.tap()
                if overwriteOriginal {
                    confirmingOverwrite = true
                } else {
                    Task { await runExport() }
                }
            } label: {
                PBActionLabel(
                    title: "导出片段",
                    systemImage: "scissors",
                    busyTitle: "导出中…",
                    isBusy: isExporting)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.pbProminent())
            .disabled(!canExport)
            .accessibilityIdentifier("trim-export")

            if isExporting {
                ProgressView(value: exportProgress) {
                    Text("\(exportStatus) "
                         + "\(Int(exportProgress * 100))%")
                        .font(.subheadline)
                }
                .tint(PBTheme.accent)
                .accessibilityIdentifier("trim-progress")
                Button("取消导出", role: .destructive) {
                    PBHaptics.tap()
                    exportStatus = "正在取消…"
                    exportSession?.cancelExport()
                }
                .font(.subheadline)
                .buttonStyle(.pbBordered(.red))
                .accessibilityIdentifier("trim-cancel-export")
            }

            if let resultMessage {
                Label(
                    resultMessage,
                    systemImage: resultIsError
                        ? "exclamationmark.triangle.fill"
                        : "checkmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(resultIsError
                                     ? Color.red : Color.green)
                    .accessibilityIdentifier(
                        resultIsError
                            ? "trim-result-error"
                            : "trim-result-ok")
                if !resultIsError {
                    Button("完成") {
                        PBHaptics.tap()
                        dismiss()
                    }
                    .buttonStyle(.pbBordered())
                    .accessibilityIdentifier("trim-done")
                }
            }
        }
    }

    // MARK: Loading / frame preview

    @MainActor
    private func load() async {
        guard asset == nil, loadError == nil else { return }
        let ext = sourceURL.pathExtension.lowercased()
        guard VideoTrimLogic.isTrimmable(fileExtension: ext)
        else {
            loadError = "简单剪辑仅支持 mp4 / mov / m4v，"
                + "「.\(ext)」暂不支持（仍可在播放器里播放）。"
            return
        }
        if let folder, !mounts.isAvailable(folder) {
            loadError = "挂载授权已失效，请移除后重新挂载该文件夹再剪辑。"
            return
        }
        scopedAccess =
            sourceURL.startAccessingSecurityScopedResource()
        let loaded = AVURLAsset(
            url: sourceURL,
            options: [
                AVURLAssetPreferPreciseDurationAndTimingKey: true,
            ])
        do {
            let seconds = try await loaded.load(.duration).seconds
            guard seconds.isFinite, seconds > 0 else {
                loadError = "无法读取视频时长，文件可能损坏或编码不受系统支持。"
                return
            }
            let tracks = try await loaded.load(.tracks)
            guard tracks.contains(where: {
                $0.mediaType == .video
            }) else {
                loadError = "这个文件没有视频轨道（可能是纯音频），无法剪辑。"
                return
            }
            guard try await loaded.load(.isExportable) else {
                loadError = "系统无法导出这个视频（编码或封装不受支持），"
                    + "请先转成 H.264 的 mp4 / mov 再剪辑。"
                return
            }
            asset = loaded
            duration = seconds
            start = 0
            end = seconds
            schedulePreview(at: 0, isStart: true, immediate: true)
        } catch {
            loadError = "读取视频失败：\(error.localizedDescription)"
        }
    }

    /// Debounced frame grab at a trim boundary; a token
    /// drops results from superseded requests.
    private func schedulePreview(
        at seconds: Double, isStart: Bool,
        immediate: Bool = false
    ) {
        previewTime = seconds
        previewIsStart = isStart
        previewTask?.cancel()
        let token = UUID()
        previewToken = token
        previewTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(
                    nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
            }
            generatePreview(at: seconds, token: token)
        }
    }

    @MainActor
    private func generatePreview(at seconds: Double, token: UUID) {
        guard let asset else { return }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        let tolerance = CMTime(seconds: 0.5,
                               preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        imageGenerator = generator
        let time = CMTime(seconds: seconds,
                          preferredTimescale: 600)
        generator.generateCGImagesAsynchronously(
            forTimes: [NSValue(time: time)]
        ) { _, image, _, result, _ in
            Task { @MainActor in
                guard previewToken == token,
                      result == .succeeded, let image
                else { return }
                previewImage = UIImage(cgImage: image)
            }
        }
    }

    // MARK: Export

    @MainActor
    private func runExport() async {
        guard !isExporting, let asset, let duration else { return }
        resultMessage = nil
        resultIsError = false
        if let folder, !mounts.isAvailable(folder) {
            fail("挂载授权已失效，请移除后重新挂载该文件夹再剪辑。")
            return
        }
        let range = VideoTrimLogic.clampedRange(
            start: start, end: end, duration: duration)
        start = range.start
        end = range.end
        // Effective segments: added 拼接片段 win over
        // the current slider range.
        let effective: [VideoTrimLogic.Segment] =
            segments.isEmpty
            ? [.init(start: range.start, end: range.end)]
            : segments.map {
                let clamped = VideoTrimLogic.clampedRange(
                    start: $0.start, end: $0.end,
                    duration: duration)
                return .init(start: clamped.start,
                             end: clamped.end)
            }
        guard VideoTrimLogic.segmentsTotal(effective)
                >= effectiveMinDuration else {
            fail("所选片段太短，至少选 "
                 + "\(VideoTrimLogic.formatTime(effectiveMinDuration))。")
            return
        }
        // Multi-segment: build a composition so export
        // concatenates in order (passthrough stays
        // lossless when codecs match).
        let exportAsset: AVAsset
        if effective.count > 1 {
            do {
                exportAsset = try await Self.composition(
                    asset: asset, segments: effective)
            } catch {
                fail("拼接片段失败：\(error.localizedDescription)")
                return
            }
        } else {
            exportAsset = asset
        }
        do {
            try FileManager.default.createDirectory(
                at: downloadsDirectory,
                withIntermediateDirectories: true)
        } catch {
            fail("无法创建已下载目录：\(error.localizedDescription)")
            return
        }

        isExporting = true
        exportProgress = 0
        defer {
            isExporting = false
            exportSession = nil
        }

        let base = VideoTrimLogic.outputBaseName(
            sourceFileName: sourceURL.lastPathComponent,
            segments: effective)
        let plans = VideoTrimLogic.exportPlans(
            sourceExtension: sourceURL.pathExtension)
        var failures: [String] = []

        for (index, plan) in plans.enumerated() {
            // Overwrite exports to a temp file beside
            // the original first; only a successful
            // export replaces it, so a failure never
            // destroys the source.
            let destinationDirectory = overwriteOriginal
                ? sourceURL.deletingLastPathComponent()
                : downloadsDirectory
            let existing = Set(
                (try? FileManager.default.contentsOfDirectory(
                    atPath: destinationDirectory.path)) ?? [])
            let fileName = VideoTrimLogic.uniqueFileName(
                base: overwriteOriginal
                    ? ".pb-trim-\(UUID().uuidString)"
                    : base,
                fileExtension: plan.fileExtension,
                existingNames: existing)
            let outputURL = destinationDirectory
                .appendingPathComponent(fileName)
            let presetName = plan.preset == .passthrough
                ? AVAssetExportPresetPassthrough
                : AVAssetExportPresetHighestQuality
            let planLabel = (plan.preset == .passthrough
                             ? "无损裁剪" : "转码导出")
                + "（.\(plan.fileExtension)）"
            guard let session = AVAssetExportSession(
                asset: exportAsset,
                presetName: presetName) else {
                failures.append(
                    "\(planLabel)：系统不支持该导出方式")
                continue
            }
            let fileType: AVFileType =
                plan.fileExtension == "mov" ? .mov : .mp4
            guard session.supportedFileTypes.contains(fileType)
            else {
                failures.append(
                    "\(planLabel)：系统不支持导出为该格式")
                continue
            }
            session.outputURL = outputURL
            session.outputFileType = fileType
            session.shouldOptimizeForNetworkUse = true
            if effective.count == 1, let only = effective.first {
                session.timeRange = CMTimeRange(
                    start: CMTime(seconds: only.start,
                                  preferredTimescale: 600),
                    duration: CMTime(
                        seconds: only.end - only.start,
                        preferredTimescale: 600))
            }
            exportSession = session
            exportProgress = 0
            exportStatus = index == 0
                ? "正在\(planLabel)…"
                : "上一种方式未成功，改用\(planLabel)…"

            let poller = Task { @MainActor in
                while !Task.isCancelled {
                    exportProgress = VideoTrimLogic
                        .clampedProgress(
                            Double(session.progress))
                    try? await Task.sleep(
                        nanoseconds: 200_000_000)
                }
            }
            await withCheckedContinuation { continuation in
                session.exportAsynchronously {
                    continuation.resume()
                }
            }
            poller.cancel()

            switch session.status {
            case .completed:
                let size = Int64((try? outputURL.resourceValues(
                    forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                guard size > 0 else {
                    try? FileManager.default.removeItem(
                        at: outputURL)
                    failures.append(
                        "\(planLabel)：导出文件为空")
                    continue
                }
                exportProgress = 1
                let lossless = plan.preset == .passthrough
                if overwriteOriginal {
                    do {
                        _ = try FileManager.default
                            .replaceItemAt(
                                sourceURL,
                                withItemAt: outputURL)
                    } catch {
                        try? FileManager.default
                            .removeItem(at: outputURL)
                        failures.append(
                            "\(planLabel)：覆盖原文件失败"
                            + "（\(error.localizedDescription)）")
                        continue
                    }
                    resultMessage = "已\(lossless ? "无损" : "转码")"
                        + "导出并覆盖原文件："
                        + sourceURL.lastPathComponent
                } else {
                    resultMessage = "已\(lossless ? "无损" : "转码")"
                        + "导出到「已下载文件」：\(fileName)"
                }
                resultIsError = false
                PBHaptics.success()
                return
            case .cancelled:
                try? FileManager.default.removeItem(at: outputURL)
                resultIsError = true
                resultMessage = "已取消导出，未生成文件，原文件未改动。"
                PBHaptics.warning()
                return
            default:
                try? FileManager.default.removeItem(at: outputURL)
                let reason = session.error?
                    .localizedDescription ?? "未知错误"
                failures.append("\(planLabel)：\(reason)")
            }
        }

        fail("导出失败，原文件未改动。\n"
             + failures.joined(separator: "\n")
             + "\n编码不受系统支持时，请先转成 H.264 的 mp4 / mov 再剪辑。")
    }

    /// Concatenate segments (video + audio) in order.
    private static func composition(
        asset: AVAsset,
        segments: [VideoTrimLogic.Segment]
    ) async throws -> AVMutableComposition {
        let composition = AVMutableComposition()
        let videoTracks = try await asset.loadTracks(
            withMediaType: .video)
        let audioTracks = try await asset.loadTracks(
            withMediaType: .audio)
        var cursor = CMTime.zero
        for segment in segments {
            let range = CMTimeRange(
                start: CMTime(seconds: segment.start,
                              preferredTimescale: 600),
                duration: CMTime(
                    seconds: segment.end - segment.start,
                    preferredTimescale: 600))
            for source in videoTracks {
                let track = composition.addMutableTrack(
                    withMediaType: .video,
                    preferredTrackID: kCMPersistentTrackID_Invalid)
                try track?.insertTimeRange(
                    range, of: source, at: cursor)
                track?.preferredTransform =
                    try await source.load(.preferredTransform)
            }
            for source in audioTracks {
                let track = composition.addMutableTrack(
                    withMediaType: .audio,
                    preferredTrackID: kCMPersistentTrackID_Invalid)
                try track?.insertTimeRange(
                    range, of: source, at: cursor)
            }
            cursor = CMTimeAdd(cursor, range.duration)
        }
        return composition
    }

    @MainActor
    private func fail(_ message: String) {
        resultIsError = true
        resultMessage = message
        PBHaptics.warning()
    }
}
