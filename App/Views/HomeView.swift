import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 首页: quick parse entry, recent tasks, local videos.
/// v1 intentionally has no built-in video sources (original PlayBox
/// sources are not replicated in this build).
struct HomeView: View {
    @EnvironmentObject private var store: TaskStore
    @Environment(\.horizontalSizeClass) private var sizeClass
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
                .padding(sizeClass == .regular ? 24 : 16)
                .pbContentWidth(PBLayout.wide)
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
                .font(sizeClass == .regular ? .largeTitle.bold() : .title2.bold())
            Text("粘贴链接或导入种子，云下载优先，本地兜底。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .pbCard()
    }

    private var quickActions: some View {
        // iPad: the two entries sit side by side instead of stacking
        // full-width bars across a wide canvas.
        let layout = sizeClass == .regular
            ? AnyLayout(HStackLayout(spacing: 12))
            : AnyLayout(VStackLayout(spacing: 10))
        return layout {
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
                Text("暂无任务，解析链接后会出现在这里。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .pbCard()
            } else if sizeClass == .regular {
                // iPad: recent tasks as a multi-column card grid.
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 300), spacing: 12)],
                    spacing: 12
                ) {
                    ForEach(Array(store.tasks.prefix(8))) { task in
                        NavigationLink(value: task.id) {
                            TaskRow(task: task)
                                .pbCard()
                        }
                        .buttonStyle(.plain)
                    }
                }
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
        NavigationLink {
            LocalFilesView()
        } label: {
            HStack {
                Image(systemName: "film.stack")
                    .foregroundStyle(PBTheme.accent)
                Text("本地视频")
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
