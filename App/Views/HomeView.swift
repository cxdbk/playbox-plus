import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 首页: quick parse entry, recent tasks, local videos.
/// v1 intentionally has no built-in video sources (original PlayBox
/// sources are not replicated in this build).
struct HomeView: View {
    @EnvironmentObject private var store: TaskStore
    @State private var showingTorrentImporter = false
    @State private var importError: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    quickActions
                    recentSection
                    localSection
                }
                .padding(16)
            }
            .background(PBTheme.background)
            .navigationTitle("PlayBox+")
            .navigationDestination(for: UUID.self) { id in
                if let task = store.task(id: id) {
                    TaskDetailView(task: task)
                }
            }
            .fileImporter(
                isPresented: $showingTorrentImporter,
                allowedContentTypes: [UTType(filenameExtension: "torrent") ?? .data]
            ) { result in
                switch result {
                case .success(let url):
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let data = try Data(contentsOf: url)
                        store.pendingTorrent = (name: url.lastPathComponent, data: data)
                        store.requestedTab = 1
                    } catch {
                        importError = error.localizedDescription
                    }
                case .failure(let error):
                    importError = error.localizedDescription
                }
            }
            .alert("导入失败", isPresented: .constant(importError != nil)) {
                Button("好") { importError = nil }
            } message: {
                Text(importError ?? "")
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("磁力 · ed2k · torrent 解析")
                .font(.title2.bold())
            Text("粘贴链接或导入种子，优先用光鸭/115 云下载（缓存命中秒完成），本地下载兜底。只处理你自己提供的链接和文件。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .pbCard()
    }

    private var quickActions: some View {
        VStack(spacing: 10) {
            Button {
                if let pasted = UIPasteboard.general.string,
                   !pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    store.pendingParseText = pasted
                }
                store.requestedTab = 1
            } label: {
                Label("粘贴链接解析", systemImage: "doc.on.clipboard")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(PBTheme.accent)

            HStack(spacing: 10) {
                Button {
                    store.requestedTab = 1
                } label: {
                    Label("手动输入", systemImage: "keyboard")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)

                Button {
                    showingTorrentImporter = true
                } label: {
                    Label("导入 .torrent", systemImage: "doc.badge.plus")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("最近任务").font(.headline)
                Spacer()
                if !store.tasks.isEmpty {
                    Button("全部") { store.requestedTab = 2 }
                        .font(.subheadline)
                }
            }
            if store.tasks.isEmpty {
                Text("暂无任务。解析一个磁力、ed2k 链接或 .torrent 文件后会出现在这里。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .pbCard()
            } else {
                ForEach(Array(store.tasks.prefix(5))) { task in
                    NavigationLink(value: task.id) {
                        TaskRow(task: task)
                            .pbCard()
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var localSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("本地视频").font(.headline)
            NavigationLink {
                LocalFilesView()
            } label: {
                HStack {
                    Image(systemName: "film.stack")
                        .foregroundStyle(PBTheme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已下载与本地文件")
                        Text("播放 Downloads 文件夹里的视频")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .pbCard()
            }
            .buttonStyle(.plain)
        }
    }
}
