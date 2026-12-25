import SwiftUI

@main
struct PlayBoxPlusApp: App {
    @StateObject private var store = TaskStore()
    @State private var injectedUITestMagnet = false

    /// Magnet injected by `--uitest-magnet` for the simulator
    /// self-test. The UI test cannot use the pasteboard: reading
    /// `UIPasteboard.general.string` written by the test runner
    /// blocks the app's main thread on the paste-permission
    /// prompt in the simulator (CI run #18: main thread busy
    /// 30.0s), so the link arrives via launch argument instead,
    /// through the same pendingParseText path as a real
    /// magnet: URL opened from another app.
    private static let uiTestMagnet =
        "magnet:?xt=urn:btih:dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c"
        + "&dn=Big+Buck+Bunny"
        + "&tr=https%3A%2F%2Ftracker.tamersunion.org%3A443%2Fannounce"
        + "&ws=https%3A%2F%2Fwebtorrent.io%2Ftorrents%2F"

    var body: some Scene {
        WindowGroup {
            Group {
                if ProcessInfo.processInfo.arguments
                    .contains("--uitest-cloud-play") {
                    UITestCloudPlayView()
                } else if ProcessInfo.processInfo.arguments
                    .contains("--uitest-player"),
                   let sample = Bundle.main.url(
                       forResource: "uitest-sample",
                       withExtension: "mp4") {
                    PlayerView(url: sample, title: "uitest-sample.mp4")
                } else {
                    ContentView()
                }
            }
                .environmentObject(store)
                .preferredColorScheme(.dark)
                .onAppear {
                    if !injectedUITestMagnet,
                       ProcessInfo.processInfo.arguments
                           .contains("--uitest-magnet") {
                        injectedUITestMagnet = true
                        store.pendingParseText = Self.uiTestMagnet
                        store.requestedTab = 1
                    }
                }
                .onOpenURL { url in
                    handleIncoming(url)
                }
        }
    }

    /// magnet: / ed2k:// links and .torrent files opened from other apps
    /// land on the parse tab for preview instead of starting silently.
    private func handleIncoming(_ url: URL) {
        if url.isFileURL {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) {
                store.pendingTorrent = (name: url.lastPathComponent, data: data)
                store.requestedTab = 1
            }
            return
        }
        store.pendingParseText = url.absoluteString
        store.requestedTab = 1
    }
}


/// Simulator mock of the cloud-play path (v1.5.2): tap fetches a
/// "signed URL" (bundled sample via file URL after a delay, or
/// an injected failure), then presents the player exactly like
/// CloudTaskSection does (fullScreenCover). Lets CI assert the
/// player opens, controls respond, back returns, and the
/// fetch-failure path toasts instead of freezing.
private struct UITestCloudPlayView: View {
    @State private var busy = false
    @State private var playItem: CloudPlayItem?
    @State private var toast: PBToast?

    var body: some View {
        VStack(spacing: 20) {
            Text("云端文件（自测）")
            Button {
                fetch(fail: false)
            } label: {
                PBActionLabel(title: "云端播放",
                              systemImage: "play.circle.fill",
                              busyTitle: "正在获取播放地址…",
                              isBusy: busy)
            }
            .accessibilityIdentifier("cloud-play-mock")
            Button("云端播放（模拟失败）") { fetch(fail: true) }
                .accessibilityIdentifier("cloud-play-mock-fail")
        }
        .pbToast($toast)
        .fullScreenCover(item: $playItem) { item in
            PlayerView(url: item.url, headers: item.headers,
                       title: item.title)
        }
    }

    private func fetch(fail: Bool) {
        busy = true
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            busy = false
            if fail {
                toast = .warn("云端播放失败：获取播放地址超时，请重试")
            } else if let sample = Bundle.main.url(
                forResource: "uitest-sample", withExtension: "mp4") {
                playItem = CloudPlayItem(url: sample,
                                         title: "uitest-sample.mp4")
            }
        }
    }
}
