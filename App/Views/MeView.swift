import SwiftUI

/// 我的 tab: cloud accounts （光鸭/115), storage, engine status,
/// cleanup, about (v1.1 cloud-first scope).
struct MeView: View {
    @EnvironmentObject private var store: TaskStore
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ObservedObject private var guangya = GuangYaClient.shared
    @ObservedObject private var pan115 = Pan115Client.shared
    @State private var downloadsBytes: Int64 = 0
    @State private var confirmingClearFiles = false
    @State private var confirmingClearCompleted = false
    @State private var vpnMode: VPNCompatMode = VPNCompatMode.stored
    @State private var networkEnv: NetworkEnvironment = NetworkEnvironment.current()
    @State private var uploadLimit: UploadLimitMode = UploadLimitMode.stored
    @ObservedObject private var networkMonitor = NetworkMonitor.shared

    var body: some View {
        NavigationStack {
            List {
                Section("云下载账号") {
                    NavigationLink {
                        GuangYaLoginView()
                    } label: {
                        HStack {
                            Label("光鸭云盘", systemImage: CloudProvider.guangya.systemImage)
                            Spacer()
                            Text(guangya.isLoggedIn
                                 ? (guangya.accountLabel ?? "已登录") : "未登录")
                                .foregroundStyle(guangya.isLoggedIn ? .green : .secondary)
                        }
                    }
                    NavigationLink {
                        Pan115LoginView()
                    } label: {
                        HStack {
                            Label("115 网盘", systemImage: CloudProvider.pan115.systemImage)
                            Spacer()
                            Text(pan115.isLoggedIn
                                 ? (pan115.accountLabel ?? "已登录") : "未登录")
                                .foregroundStyle(pan115.isLoggedIn ? .green : .secondary)
                        }
                    }
                    Text("凭据只存在本机钥匙串；云下载消耗离线配额。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("本地下载") {
                    Picker("网络模式", selection: $vpnMode) {
                        ForEach(VPNCompatMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: vpnMode) { newValue in
                        VPNCompatMode.stored = newValue
                        if let adapter = EngineRegistry.shared.bitTorrent
                            as? LibtorrentEngineAdapter {
                            networkEnv = adapter.refreshNetworkProfile()
                        } else {
                            networkEnv = NetworkEnvironment.current()
                        }
                    }
                    LabeledContent(
                        "当前网络",
                        value: "\(networkMonitor.pathLabel)"
                            + (networkEnv.vpnInterfaces.isEmpty
                               ? " · 未检测到 VPN" : " · 有 VPN"))
                    LabeledContent(
                        "引擎模式",
                        value: networkEnv.vpnCompatActive ? "VPN 兼容档" : "直连档")
                    Picker("上传限速", selection: $uploadLimit) {
                        ForEach(UploadLimitMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .onChange(of: uploadLimit) { newValue in
                        UploadLimitMode.stored = newValue
                        if let adapter = EngineRegistry.shared.bitTorrent
                            as? LibtorrentEngineAdapter {
                            networkEnv = adapter.refreshNetworkProfile()
                        }
                    }
                    Button("立即重新找源", systemImage: "antenna.radiowaves.left.and.right") {
                        store.reannounceAllLocal()
                        networkEnv = NetworkEnvironment.current()
                    }
                    Text("上传限速默认自动，避免上行占满拖慢下载。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("开 VPN 卡 0 peer 时用兼容模式走 HTTPS Tracker + TCP，不用关 VPN。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    engineRow(EngineRegistry.shared.bitTorrent)
                    engineRow(EngineRegistry.shared.ed2k)
                }

                Section("存储与清理") {
                    LabeledContent("下载占用", value: ByteCountFormatter.string(
                        fromByteCount: downloadsBytes, countStyle: .file))
                    LabeledContent("任务数", value: "\(store.tasks.count)")
                    NavigationLink("本地文件") { LocalFilesView() }
                    Button("清除已完成任务记录") {
                        confirmingClearCompleted = true
                    }
                    Button("清空已下载文件", role: .destructive) {
                        confirmingClearFiles = true
                    }
                    Text("清空文件保留任务记录，可重新下载。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("关于") {
                    LabeledContent("应用", value: "PlayBox+ 解析版")
                    LabeledContent("版本", value: "1.5.0 (7)")
                    LabeledContent("最低系统", value: "iOS 16.0")
                    Text("只处理你自己提供的链接和文件，不内置资源站。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .pbContentWidth(sizeClass == .regular
                            ? PBLayout.column : .infinity)
            .background(PBTheme.background)
            .navigationTitle("我的")
            .onAppear {
                downloadsBytes = store.downloadsSize()
                vpnMode = VPNCompatMode.stored
                uploadLimit = UploadLimitMode.stored
                networkEnv = NetworkEnvironment.current()
            }
            .confirmationDialog("清除已完成任务记录？",
                                isPresented: $confirmingClearCompleted,
                                titleVisibility: .visible) {
                Button("清除", role: .destructive) { store.clearCompletedTasks() }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog("清空已下载文件？",
                                isPresented: $confirmingClearFiles,
                                titleVisibility: .visible) {
                Button("清空", role: .destructive) {
                    store.clearDownloadedFiles()
                    downloadsBytes = store.downloadsSize()
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    @ViewBuilder
    private func engineRow(_ engine: DownloadEngine) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: engine.isAvailable
                      ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(engine.isAvailable ? .green : .orange)
                Text(engine.displayName)
                Spacer()
                Text(engine.isAvailable ? "已链接" : "尚未链接")
                    .foregroundStyle(.secondary)
            }
            if let reason = engine.unavailableReason {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
