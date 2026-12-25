import AVKit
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
                                    Text(title.isEmpty ? url.lastPathComponent : title).lineLimit(2)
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

/// AVPlayer-based playback. AVPlayer natively supports MP4/M4V/MOV and
/// HLS; MKV/AVI containers will fail to load — integrate VLCKit for those
/// (see RESEARCH.md; the package is declared, commented out, in project.yml).
struct PlayerView: View {
    let url: URL
    /// Extra HTTP headers for remote URLs (115 direct links are bound
    /// to the User-Agent used to request them).
    var headers: [String: String] = [:]
    /// Display title override (cloud URLs have opaque file names).
    var title: String = ""
    @State private var player: AVPlayer?

    private var isAVPlayerContainer: Bool {
        ["mp4", "m4v", "mov", "mp3", "m4a", "aac", "wav"]
            .contains(url.pathExtension.lowercased())
    }

    var body: some View {
        VStack(spacing: 16) {
            if let player {
                VideoPlayer(player: player)
                    .aspectRatio(16 / 9, contentMode: .fit)
            }
            if !isAVPlayerContainer {
                Label(
                    "该容器（\(url.pathExtension.uppercased())）AVPlayer 无法直接播放，需要集成 VLCKit。",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.callout)
                .foregroundStyle(.orange)
                .padding(.horizontal)
            }
            Text(title.isEmpty ? url.lastPathComponent : title)
                .font(.headline)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Spacer()
        }
        .navigationTitle("播放")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            let asset: AVURLAsset
            if headers.isEmpty {
                asset = AVURLAsset(url: url)
            } else {
                asset = AVURLAsset(url: url, options: [
                    "AVURLAssetHTTPHeaderFieldsKey": headers
                ])
            }
            let item = AVPlayerItem(asset: asset)
            let avPlayer = AVPlayer(playerItem: item)
            player = avPlayer
            avPlayer.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}
