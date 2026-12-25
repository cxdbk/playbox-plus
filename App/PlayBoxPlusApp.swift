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
