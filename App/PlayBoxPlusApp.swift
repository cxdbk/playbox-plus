import SwiftUI

@main
struct PlayBoxPlusApp: App {
    @StateObject private var store = TaskStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .preferredColorScheme(.dark)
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
