import SwiftUI

struct TaskDetailView: View {
    @EnvironmentObject private var store: TaskStore
    @Environment(\.horizontalSizeClass) private var sizeClass
    let task: DownloadTask
    @State private var streamItem: StreamItem?
    @State private var streamError: String?
    @State private var preparingStream = false
    @State private var diagnosticsExpanded = false
    @State private var moreInfoExpanded = false
    @State private var confirmingDelete = false
    /// Which async action is running ("pause"/"start"/"reannounce"/
    /// "vpn"/"delete"): drives spinner labels + disabled state so a
    /// tap is acknowledged instantly (v1.5.1 feedback audit).
    @State private var busyAction: String?
    @State private var preparingFileIndex: Int?
    @State private var toast: PBToast?
    /// Cloud-section presentation (v1.7.1): owned here and
    /// attached to the List below — modifiers on the Section
    /// itself never presented (login sheet / cloud player /
    /// toast all silently dropped, CI run #25).
    @State private var cloudLoginProvider: CloudProvider?
    @SceneStorage("pb-sheet-cloud-login-v1")
    private var storedLoginProvider = ""
    @State private var cloudPlayItem: CloudPlayItem?
    @State private var cloudToast: PBToast?
    @State private var cloudLoginDone: CloudProvider?
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var networkMonitor = NetworkMonitor.shared
    // Theme-dependent row fill: observe the store so a
    // switch restyles in place (see Theme.swift).
    @ObservedObject private var themeStore = PBThemeStore.shared

    /// Always read the freshest copy from the store so status updates show.
    private var current: DownloadTask {
        store.tasks.first(where: { $0.id == task.id }) ?? task
    }

    private var engine: DownloadEngine {
        EngineRegistry.shared.engine(for: current.kind)
    }

    var body: some View {
        List {
            if !current.isCloudTask && !engine.isAvailable {
                Section {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(engine.displayName) 引擎尚未链接")
                                .font(.headline)
                            Text(engine.unavailableReason ?? "")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("链接已解析并保存；链接引擎后即可开始下载。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }

            Section("任务") {
                LabeledContent("类型", value: "\(current.kind.label) · "
                               + (current.isCloudTask
                                  ? "\(current.cloudProvider?.label ?? "")云下载"
                                  : "本地下载"))
                LabeledContent("大小", value: current.formattedSize)
                LabeledContent("状态", value: current.isCloudTask
                               ? (current.cloudStatusText ?? current.status.label)
                               : current.status.label)
                if let hash = current.infoHash {
                    LabeledContent("哈希") {
                        Text(hash)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                if current.status == .downloading {
                    ProgressView(value: current.progress) {
                        Text("进度 \(Int(current.progress * 100))%")
                    }
                    if let stats = store.liveStats[current.id] {
                        LabeledContent(
                            "速度",
                            value: "下载 \(Self.rateText(stats.downloadRate)) · 上传 \(Self.rateText(stats.uploadRate))")
                        LabeledContent(
                            "连接",
                            value: "\(stats.peers) 个 peer · \(stats.seeds) 个种子"
                                + (stats.connectingPeers > 0
                                   ? " · 连接中 \(stats.connectingPeers)" : ""))
                        if let eta = Self.etaText(task: current, stats: stats) {
                            LabeledContent("预计剩余", value: eta)
                        }
                        if stats.peers == 0 {
                            let env = NetworkEnvironment.current()
                            if !env.vpnInterfaces.isEmpty {
                                Text(env.vpnCompatActive
                                     ? "还没连上 peer，已切 VPN 兼容档（HTTPS Tracker + TCP + 网页种子）。仍为 0 多半是隧道出口禁 P2P，建议分流直连、换节点或改用云下载。"
                                     : "检测到 VPN，UDP 找源可能被挡。先切 VPN 兼容模式；仍为 0 建议分流直连、换节点或改用云下载。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if !env.vpnCompatActive {
                                    Button {
                                        runAction("vpn", busyToast: nil) {
                                            await store.enableVPNCompatAndReannounce(current)
                                            return .ok("已切 VPN 兼容模式，正在重新找源")
                                        }
                                    } label: {
                                        PBActionLabel(
                                            title: "切换 VPN 兼容模式并重新找源",
                                            systemImage: "shield.lefthalf.filled",
                                            busyTitle: "正在切换并重新找源…",
                                            isBusy: busyAction == "vpn")
                                    }
                                    .buttonStyle(.pbProminent())
                                    .disabled(busyAction != nil)
                                    .accessibilityIdentifier("task-vpn-compat")
                                }
                            } else {
                                Text("还没连上 peer，看下方「连接诊断」判断是网络挡找源还是资源没人做种。保持前台、连 Wi-Fi 点「重新找源」，或改用云下载。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if let error = current.lastError {
                    Text(error).foregroundStyle(.red).font(.caption)
                }
            }

            if !current.isCloudTask {
            Section {
                if current.status == .downloading {
                    Button {
                        runAction("pause") {
                            await store.pause(current)
                            return store.task(id: current.id)?.status == .paused
                                ? .ok("已暂停")
                                : .warn(store.task(id: current.id)?.lastError
                                        ?? "暂停失败，请重试")
                        }
                    } label: {
                        PBActionLabel(title: "暂停",
                                      systemImage: "pause.circle",
                                      busyTitle: "正在暂停…",
                                      isBusy: busyAction == "pause")
                    }
                    .disabled(busyAction != nil)
                    .accessibilityIdentifier("task-pause")
                } else {
                    Button {
                        runAction("start") {
                            await store.start(current)
                            let after = store.task(id: current.id)
                            return after?.status == .downloading
                                ? .ok("已开始下载")
                                : .warn(after?.lastError ?? "启动失败，请重试")
                        }
                    } label: {
                        PBActionLabel(title: "开始下载",
                                      systemImage: "play.circle",
                                      busyTitle: "正在启动…",
                                      isBusy: busyAction == "start")
                    }
                    .disabled(busyAction != nil)
                    .accessibilityIdentifier("task-start")
                }
                if current.kind == .magnet || current.kind == .torrentFile {
                    Button {
                        runAction("reannounce", holdSeconds: 3) {
                            await store.reannounce(current)
                            return .ok("已重新向 Tracker 和 DHT 询问，等 peer 回复")
                        }
                    } label: {
                        PBActionLabel(
                            title: "重新找源",
                            systemImage: "antenna.radiowaves.left.and.right",
                            busyTitle: "正在重新找源…",
                            isBusy: busyAction == "reannounce")
                    }
                    .disabled(busyAction != nil)
                    .accessibilityIdentifier("task-reannounce")
                }
            }
            }

            CloudTaskSection(task: current,
                             loginProvider: $cloudLoginProvider,
                             playItem: $cloudPlayItem,
                             toast: $cloudToast,
                             loginDone: $cloudLoginDone)

            if !current.isCloudTask {
            diagnosticsSection
            }

            if !current.isCloudTask && !current.files.isEmpty {
                Section("文件（\(current.files.count)）") {
                    ForEach(current.files) { file in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                if current.kind != .ed2k {
                                    Button {
                                        toggleSelection(file)
                                    } label: {
                                        Image(systemName: isSelected(file)
                                              ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(isSelected(file)
                                                             ? PBTheme.accent : .secondary)
                                    }
                                    .buttonStyle(.pbPlain)
                                }
                                Image(systemName: file.isMedia ? "film" : "doc")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading) {
                                    Text(file.path).lineLimit(2)
                                    Text(fileProgressText(file))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if file.isMedia {
                                    Button {
                                        playOnline(file)
                                    } label: {
                                        PBActionLabel(
                                            title: "在线播放",
                                            systemImage: "play.circle.fill",
                                            busyTitle: "准备中…",
                                            isBusy: preparingStream
                                                && preparingFileIndex == file.index)
                                    }
                                    .buttonStyle(.pbBordered())
                                    .disabled(preparingStream)
                                }
                            }
                            if file.length > 0 && file.downloadedBytes > 0
                                && file.downloadedBytes < file.length {
                                ProgressView(
                                    value: Double(file.downloadedBytes),
                                    total: Double(file.length))
                            }
                        }
                    }
                }
            } else if !current.isCloudTask && current.kind == .magnet {
                Section("文件") {
                    Text("连接 peer 交换元数据后显示文件列表，可直接在线播放。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Button("删除任务", role: .destructive) {
                    confirmingDelete = true
                }
                .accessibilityIdentifier("task-delete")
            }

            Section {
                DisclosureGroup(isExpanded: $moreInfoExpanded) {
                    if !current.trackers.isEmpty {
                        Text("Tracker（\(current.trackers.count)）")
                            .font(.subheadline.bold())
                        ForEach(current.trackers, id: \.self) { tracker in
                            Text(tracker)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    Text("原始链接")
                        .font(.subheadline.bold())
                    Text(current.source)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                } label: {
                    Text("更多信息")
                        .accessibilityIdentifier("more-info-toggle")
                }
            }
        }
        .confirmationDialog("删除任务？",
                            isPresented: $confirmingDelete,
                            titleVisibility: .visible) {
            Button("删除任务（保留文件）", role: .destructive) {
                deleteTask(deleteFiles: false)
            }
            Button("删除任务和已下载文件", role: .destructive) {
                deleteTask(deleteFiles: true)
            }
            Button("取消", role: .cancel) {}
        }
        .pbToast($toast)
        .onChange(of: diagnosticsExpanded) { _ in PBHaptics.tap() }
        .onChange(of: moreInfoExpanded) { _ in PBHaptics.tap() }
        .scrollContentBackground(.hidden)
            .listRowBackground(themeStore.rowFill)
            .listRowSeparatorTint(themeStore.isLight
                ? Color.black.opacity(0.12)
                : Color.white.opacity(0.12))
        .pbContentWidth(sizeClass == .regular ? PBLayout.column : .infinity)
        .pbGlassBackground()
        .navigationTitle(current.title)
        .pbGlassBar(.navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $streamItem) { item in
            NavigationStack {
                PlayerView(url: item.url)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { streamItem = nil }
                        }
                    }
            }
        }
        .alert("在线播放失败", isPresented: .constant(streamError != nil)) {
            Button("好") { streamError = nil }
        } message: {
            Text(streamError ?? "")
        }
        // Cloud-section presentation, attached at List level
        // (v1.7.1, see cloudLoginProvider note). fullScreenCover,
        // not sheet, for the player: it requests landscape on
        // appear, which fights sheet presentation geometry.
        .pbRestorePresentedItem(
            $cloudLoginProvider, stored: $storedLoginProvider,
            storageKey: PBNavRestore.cloudLoginKey)
        .sheet(item: $cloudLoginProvider) { provider in
            CloudLoginSheet(provider: provider) {
                cloudLoginDone = provider
            }
        }
        .fullScreenCover(item: $cloudPlayItem) { item in
            PlayerView(cloudItem: item)
        }
        .pbToast($cloudToast)
    }

    /// Connection diagnostics for local magnet/torrent tasks: shows
    /// whether DHT/trackers answer at all, so 0 peers is explainable
    /// (network blocking peer discovery vs. a dead torrent).
    /// Collapsed diagnostics title carries the Tracker summary so
    /// 0-peer state is visible without expanding.
    private var diagnosticsTitle: String {
        if let diag = store.diagnostics[current.id] {
            return "连接诊断 · Tracker 成功 \(diag.trackersOK) · 失败 \(diag.trackersFailed)"
        }
        return "连接诊断 · 等待回复"
    }

    @ViewBuilder
    private var diagnosticsSection: some View {
        if current.kind == .magnet || current.kind == .torrentFile {
            Section {
                DisclosureGroup(isExpanded: $diagnosticsExpanded) {
                if let diag = store.diagnostics[current.id] {
                    LabeledContent(
                        "当前网络",
                        value: "\(diag.networkType ?? networkMonitor.pathLabel)"
                            + (diag.vpnInterfaces.isEmpty ? " · 未检测到 VPN" : " · VPN"))
                    LabeledContent(
                        "引擎模式",
                        value: diag.vpnCompat ? "VPN 兼容档" : "直连档")
                    if let profile = diag.engineProfile {
                        Text(profile).font(.caption).foregroundStyle(.secondary)
                    }
                    if !diag.vpnInterfaces.isEmpty {
                        LabeledContent(
                            "VPN 接口",
                            value: diag.vpnInterfaces.joined(separator: ", "))
                    }
                    if let path = diag.networkPath {
                        Text("找源路径：\(path)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("DHT 节点", value: diag.dhtNodes.map {
                        "\($0) 个" + (diag.dhtBootstrapped ? "" : "（连接中）")
                    } ?? "尚未报告")
                    LabeledContent("监听端口", value: diag.listenPorts.isEmpty
                        ? "尚未监听成功"
                        : diag.listenPorts.map(String.init).joined(separator: ", "))
                    if let ip = diag.externalIP {
                        LabeledContent("外网 IP", value: ip)
                    }
                    if let mapping = diag.portMapping {
                        Text(mapping).font(.caption).foregroundStyle(.secondary)
                    }
                    LabeledContent(
                        "Tracker",
                        value: "成功 \(diag.trackersOK) · 失败 \(diag.trackersFailed) · 等待回复 \(diag.trackersWaiting)")
                    LabeledContent(
                        "HTTPS Tracker",
                        value: Self.trackerSummary(diag.trackerResults, schemes: ["https", "http"]))
                    LabeledContent(
                        "UDP Tracker",
                        value: Self.trackerSummary(diag.trackerResults, schemes: ["udp"]))
                    if diag.trackerResults.isEmpty {
                        Text("尚未收到 Tracker 回复，先等十几秒。一直没有就检查网络权限、开 VPN 兼容模式，或换 Wi-Fi 重新找源。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(diag.trackerResults.sorted { Self.trackerRank($0.url) < Self.trackerRank($1.url) }) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Image(systemName: row.ok == true
                                      ? "checkmark.circle.fill"
                                      : (row.ok == false
                                         ? "xmark.circle.fill" : "clock"))
                                    .foregroundStyle(row.ok == true ? .green
                                                     : (row.ok == false ? .red : .secondary))
                                    .font(.caption)
                                Text(row.url)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Text(row.ok == true
                                 ? "拿到 \(row.peers ?? 0) 个 peer"
                                 : row.message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let peerError = diag.lastPeerError {
                        LabeledContent("最近 peer 错误") {
                            Text(peerError).font(.caption)
                        }
                    }
                    if let event = diag.lastEvent {
                        Text(event).font(.caption).foregroundStyle(.secondary)
                    }
                    Text("诊断更新于 \(diag.updatedAt.formatted(date: .omitted, time: .standard))。截图反馈时请带上这一区。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("开始下载后这里显示 DHT、端口与 Tracker 结果。一直空白点「重新找源」试试。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("截图反馈时请带上这一区。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                } label: {
                    Text(diagnosticsTitle)
                        .accessibilityIdentifier("diagnostics-toggle")
                }
            }
        }
    }

    private static func trackerRank(_ url: String) -> Int {
        url.hasPrefix("https") || url.hasPrefix("http") ? 0 : 1
    }
    private static func trackerSummary(
        _ rows: [TrackerDiagnostic], schemes: [String]) -> String {
        let subset = rows.filter { row in
            schemes.contains { row.url.hasPrefix($0 + "://") }
        }
        if subset.isEmpty { return "尚未报告" }
        let ok = subset.filter { $0.ok == true }.count
        let failed = subset.filter { $0.ok == false }.count
        return "成功 \(ok) · 失败 \(failed) · 共 \(subset.count)"
    }

    private func isSelected(_ file: TaskFile) -> Bool {
        guard let selected = current.selectedFileIndexes else { return true }
        return selected.contains(file.index ?? -1)
    }

    private func toggleSelection(_ file: TaskFile) {
        let all = current.files.compactMap(\.index)
        var selected = Set(current.selectedFileIndexes ?? all)
        let index = file.index ?? -1
        if selected.contains(index) {
            // Keep at least one file selected; selecting none would
            // stall the task at 0% forever.
            guard selected.count > 1 else {
                PBHaptics.warning()
                toast = .warn("至少保留一个文件")
                return
            }
            selected.remove(index)
        } else { selected.insert(index) }
        store.setSelectedFiles(
            taskID: current.id,
            indexes: selected.count == all.count ? nil : Array(selected).sorted())
    }

    private static func etaText(task: DownloadTask,
                                stats: EngineProgress) -> String? {
        guard let total = task.totalSize, total > 0,
              stats.downloadRate > 0 else { return nil }
        let remaining = total - stats.downloadedBytes
        guard remaining > 0 else { return nil }
        let seconds = Int(remaining / stats.downloadRate)
        if seconds < 60 { return "约 \(seconds) 秒" }
        if seconds < 3600 { return "约 \(seconds / 60) 分钟" }
        return "约 \(seconds / 3600) 小时 \(seconds % 3600 / 60) 分钟"
    }

    private static func rateText(_ bytesPerSecond: Int64) -> String {
        if bytesPerSecond <= 0 { return "0 KB/s" }
        let value = ByteCountFormatter.string(fromByteCount: bytesPerSecond, countStyle: .file)
        return "\(value)/s"
    }

    private func fileProgressText(_ file: TaskFile) -> String {
        let total = ByteCountFormatter.string(fromByteCount: file.length, countStyle: .file)
        guard file.downloadedBytes > 0, file.length > 0 else { return total }
        let done = ByteCountFormatter.string(
            fromByteCount: file.downloadedBytes, countStyle: .file)
        let percent = Int(Double(file.downloadedBytes) / Double(file.length) * 100)
        return "\(done) / \(total)（\(percent)%）"
    }

    private func playOnline(_ file: TaskFile) {
        preparingStream = true
        preparingFileIndex = file.index
        Task {
            defer {
                preparingStream = false
                preparingFileIndex = nil
            }
            do {
                streamItem = StreamItem(url: try await store.streamURL(for: current, file: file))
            } catch {
                streamError = error.localizedDescription
            }
        }
    }
}

extension TaskDetailView {
    /// Runs an async action with immediate busy feedback, optional
    /// minimum busy hold (reannounce: keep the button disabled a few
    /// seconds so repeat taps don't spam trackers), then a toast.
    fileprivate func runAction(_ name: String,
                               busyToast: PBToast? = nil,
                               holdSeconds: Double = 0,
                               _ action: @escaping () async -> PBToast) {
        guard busyAction == nil else { return }
        busyAction = name
        if let busyToast { toast = busyToast }
        Task {
            let started = Date()
            let result = await action()
            let elapsed = Date().timeIntervalSince(started)
            if elapsed < holdSeconds {
                try? await Task.sleep(
                    nanoseconds: UInt64((holdSeconds - elapsed) * 1e9))
            }
            busyAction = nil
            toast = result
            if result.systemImage.hasPrefix("checkmark") {
                PBHaptics.success()
            } else {
                PBHaptics.warning()
            }
        }
    }

    fileprivate func deleteTask(deleteFiles: Bool) {
        guard busyAction == nil else { return }
        busyAction = "delete"
        Task {
            await store.remove(current, deleteFiles: deleteFiles)
            busyAction = nil
            PBHaptics.success()
            dismiss()
        }
    }
}

private struct StreamItem: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}
