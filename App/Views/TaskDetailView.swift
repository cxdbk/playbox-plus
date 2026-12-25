import SwiftUI

struct TaskDetailView: View {
    @EnvironmentObject private var store: TaskStore
    let task: DownloadTask
    @State private var streamItem: StreamItem?
    @State private var streamError: String?
    @State private var preparingStream = false
    @ObservedObject private var networkMonitor = NetworkMonitor.shared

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
                LabeledContent("名称", value: current.title)
                LabeledContent("类型", value: current.kind.label)
                LabeledContent("来源", value: current.isCloudTask
                               ? "\(current.cloudProvider?.label ?? "")云下载" : "本地下载")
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
                                     ? "还没连上任何 peer。已自动切到 VPN 兼容档（HTTPS Tracker + TCP + 网页种子），但 UDP Tracker/DHT 仍被 VPN 挡住超时；连接中 peer 长期连不上说明隧道出口禁 P2P 或 peer 不可达。建议给本 App 分流直连、换 VPN 节点，或改用光鸭/115 云下载。"
                                     : "还没连上任何 peer，且检测到 VPN（\(env.interfaceNames.joined(separator: ", "))）。部分 VPN 会挡 UDP/P2P，UDP Tracker、DHT 和 uTP 都可能超时。先切到 VPN 兼容模式走 HTTPS Tracker + TCP + 网页种子；仍为 0 时，可能是 VPN 服务商直接禁 P2P，建议给本 App 分流直连、换节点，或改用光鸭/115 云下载。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if !env.vpnCompatActive {
                                    Button("切换 VPN 兼容模式并重新找源",
                                           systemImage: "shield.lefthalf.filled") {
                                        Task {
                                            await store.enableVPNCompatAndReannounce(current)
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                }
                            } else {
                                Text("还没连上任何 peer。看下面「连接诊断」：Tracker 都没回复多半是网络挡住了找源（5G/运营商 NAT、VPN/代理常见），Tracker 有回复但 peer 为 0 才是资源没人做种。保持 App 在前台，连 Wi-Fi 再试；也可以点「重新找源」，或改用光鸭/115 云下载。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Button("重新找源", systemImage: "antenna.radiowaves.left.and.right") {
                                Task { await store.reannounce(current) }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                if let error = current.lastError {
                    Text(error).foregroundStyle(.red).font(.caption)
                }
            }

            CloudTaskSection(task: current)

            if !current.isCloudTask {
            Section {
                if current.status == .downloading {
                    Button("暂停", systemImage: "pause.circle") {
                        Task { await store.pause(current) }
                    }
                } else {
                    Button("开始下载", systemImage: "play.circle") {
                        Task { await store.start(current) }
                    }
                }
                if current.kind == .magnet || current.kind == .torrentFile {
                    Button("重新找源", systemImage: "antenna.radiowaves.left.and.right") {
                        Task { await store.reannounce(current) }
                    }
                }
            }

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
                                    .buttonStyle(.plain)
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
                                        Label("在线播放", systemImage: "play.circle.fill")
                                    }
                                    .buttonStyle(.bordered)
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
                    if current.kind != .ed2k {
                        Text("取消勾选的文件不会下载（已下载部分保留）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("在线播放为边下边播：引擎优先下载文件头尾与播放位置附近的数据。MKV/AVI 等容器由 VLC/mpv 内核播放。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if !current.isCloudTask && current.kind == .magnet {
                Section("文件") {
                    Text("磁力链接的文件列表需要先开始下载、连接 peer 交换元数据后显示；元数据到达后视频文件可直接在线播放。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Button("删除任务（保留文件）", role: .destructive) {
                    Task { await store.remove(current, deleteFiles: false) }
                }
                Button("删除任务和已下载文件", role: .destructive) {
                    Task { await store.remove(current, deleteFiles: true) }
                }
            }

            if !current.trackers.isEmpty {
                Section("Tracker（\(current.trackers.count)）") {
                    ForEach(current.trackers, id: \.self) { tracker in
                        Text(tracker)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }

            Section("原始链接") {
                Text(current.source)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        }
        .scrollContentBackground(.hidden)
        .background(PBTheme.background)
        .navigationTitle(current.title)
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
    }

    /// Connection diagnostics for local magnet/torrent tasks: shows
    /// whether DHT/trackers answer at all, so 0 peers is explainable
    /// (network blocking peer discovery vs. a dead torrent).
    @ViewBuilder
    private var diagnosticsSection: some View {
        if current.kind == .magnet || current.kind == .torrentFile {
            Section("连接诊断") {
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
                        Text("尚未收到 tracker 回复。刚开始下载时先等十几秒；一直没有回复，检查无线数据/本地网络权限，确认 VPN 兼容模式已开启，或换 Wi-Fi 再点「重新找源」。")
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
                    Text("尚未收到 tracker 回复。开始下载后这里会显示 DHT 节点数、监听端口和每个 Tracker 的结果；一直空白说明引擎还没开始找源，点「重新找源」试试。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
            guard selected.count > 1 else { return }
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
        Task {
            defer { preparingStream = false }
            do {
                streamItem = StreamItem(url: try await store.streamURL(for: current, file: file))
            } catch {
                streamError = error.localizedDescription
            }
        }
    }
}

private struct StreamItem: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}
