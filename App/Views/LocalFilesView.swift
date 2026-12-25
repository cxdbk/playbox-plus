import SwiftUI

/// Media files already in the app sandbox (Documents/Downloads). Files can
/// arrive via a linked download engine or by copying through the Files app
/// (file sharing is enabled in Info.plist).
struct LocalFilesView: View {
    @EnvironmentObject private var store: TaskStore
    @State private var files: [URL] = []

    var body: some View {
        NavigationStack {
            Group {
                if files.isEmpty {
                    EmptyStateView(title: "本地暂无媒体文件", systemImage: "folder", message: "下载完成的文件会出现在这里；也可以通过「文件」App 把视频拷进本应用的 Downloads 文件夹。")
                } else {
                    List(files, id: \.self) { url in
                        NavigationLink(value: url) {
                            HStack {
                                Image(systemName: "film")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading) {
                                    Text(url.lastPathComponent).lineLimit(2)
                                    Text(fileSizeText(url))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("本地文件")
            .scrollContentBackground(.hidden)
            .background(PBTheme.background)
            .navigationDestination(for: URL.self) { url in
                PlayerView(url: url)
            }
            .refreshable { files = store.localMediaFiles() }
            .onAppear { files = store.localMediaFiles() }
        }
    }

    private func fileSizeText(_ url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }
}
