import SwiftUI
import UIKit

/// Orientation policy (v1.8.19): iPhone app pages are portrait
/// only; the player may auto-rotate with the device
/// (allButUpsideDown) and the fullscreen button pins a target
/// during its transition, then releases back to the player
/// mask. Before this the default mask was allButUpsideDown
/// everywhere, so rotating in the player flipped the whole
/// app shell (and, via the size-class branch in ContentView,
/// dismissed the player). iPad is never pinned.
enum OrientationLock {
    private(set) static var mask: UIInterfaceOrientationMask = .portrait
    private static var generation = 0
    private static var playerActive = false

    private static var restingMask: UIInterfaceOrientationMask {
        playerActive ? .allButUpsideDown : .portrait
    }

    /// Player opened: allow device auto-rotation inside it.
    static func playerEntered() {
        playerActive = true
        generation += 1
        mask = restingMask
    }

    static func pin(_ newMask: UIInterfaceOrientationMask) {
        generation += 1
        mask = newMask
    }

    /// Back to the resting mask for the current context
    /// (player auto-rotate, or portrait outside the player).
    static func release() {
        mask = restingMask
    }

    /// Leaving the player: force portrait (v1.8.55 device
    /// report: sometimes stayed landscape until switching
    /// tabs). The old code requested once, only if the
    /// scene already reported landscape during dismissal,
    /// and never told the root VC the mask changed, so the
    /// request could be dropped. Now: pin portrait, notify
    /// supported-orientations, and retry while the scene
    /// is still landscape.
    static func restorePortrait() {
        playerActive = false
        pin(.portrait)
        let gen = generation
        for delay in [0.0, 0.35, 0.8, 1.5] {
            DispatchQueue.main.asyncAfter(
                deadline: .now() + delay) {
                guard generation == gen,
                      !playerActive else { return }
                requestPortrait()
            }
        }
    }

    /// Re-assert portrait outside the player (tab pages
    /// call this on appear as a safety net).
    static func enforcePortrait() {
        guard !playerActive else { return }
        if mask != .portrait { pin(.portrait) }
        requestPortrait()
    }

    private static func requestPortrait() {
        guard let scene = UIApplication.shared
            .connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first
        else { return }
        scene.keyWindow?.rootViewController?
            .setNeedsUpdateOfSupportedInterfaceOrientations()
        if scene.interfaceOrientation.isLandscape {
            scene.requestGeometryUpdate(
                .iOS(interfaceOrientations: .portrait)) { _ in
                scene.keyWindow?.rootViewController?
                    .setNeedsUpdateOfSupportedInterfaceOrientations()
            }
        }
    }
}

final class PlayBoxAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions:
            [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Downloads that outlived the app (background
        // URLSession): reconnect so finished files land.
        CloudFileDownloader.reconnectPending()
        AppLog.log("app launched", category: "app")
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        CloudFileDownloader.handleBackgroundEvents(
            identifier: identifier,
            completion: completionHandler)
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        if UIDevice.current.userInterfaceIdiom == .pad {
            return .all
        }
        return OrientationLock.mask
    }
}

@main
struct PlayBoxPlusApp: App {
    @UIApplicationDelegateAdaptor(PlayBoxAppDelegate.self)
    private var appDelegate
    @StateObject private var store = TaskStore()
    @ObservedObject private var themeStore = PBThemeStore.shared

    init() {
        // UI-test determinism/speed on slow simulators: XCUI
        // waits for animations to settle before snapshots and
        // taps; disabling them under --uitest-* only (real use
        // unchanged) removes a whole class of timing flakes.
        if TaskStore.isUITest {
            UIView.setAnimationsEnabled(false)
        }
    }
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
                   // Source-flow tests also pass --uitest-player
                   // for the mock sample, but they must start on
                   // the tab shell to tap 视频源 (run #69: the
                   // direct-player branch hid tab-4 entirely).
                   !ProcessInfo.processInfo.arguments
                    .contains("--uitest-sources"),
                   let sample = Bundle.main.url(
                       forResource: "uitest-sample",
                       withExtension: "mp4") {
                    PlayerView(url: sample, title: "uitest-sample.mp4")
                } else {
                    ContentView()
                }
            }
                .environmentObject(store)
                // Live system light/dark bridge for 跟随系统:
                // reports window trait flips to PBThemeStore
                // (incl. flips landing while backgrounded).
                // Transparent, non-interactive, behind content.
                .background { PBAppearanceProbe() }
                // Fixed-dark themes pin .dark here so the
                // SwiftUI environment (system colours,
                // materials) flips in the same render as the
                // tap; 跟随系统 passes nil. The dark -> nil
                // transition alone does not reliably clear
                // the override, so PBThemeStore ALSO drives
                // window.overrideUserInterfaceStyle
                // (.unspecified = system) and re-asserts it
                // next runloop after this modifier updates —
                // together the switch applies immediately,
                // no 切 App needed.
                .preferredColorScheme(
                    themeStore.style == .system
                        ? nil : .dark)
                .onAppear {
                    themeStore.applyWindowOverride()
                    // 后台热更新：启动拉源配置合并 +
                    // 未读公告（失败静默，UI 测试跳过）。
                    AdminBackend.shared.start()
                    if !injectedUITestMagnet,
                       ProcessInfo.processInfo.arguments
                           .contains("--uitest-magnet") {
                        injectedUITestMagnet = true
                        store.pendingParseText = Self.uiTestMagnet
                        store.requestedTab = 0
                    }
                }
                .onOpenURL { url in
                    handleIncoming(url)
                }
        }
    }

    /// magnet: / ed2k:// links and .torrent files opened from other apps
    /// land on 首页's parse section for preview instead of starting silently.
    private func handleIncoming(_ url: URL) {
        // Launch-path hardening (v1.8.140): signing
        // tools that "repair file import" rewrite
        // Info.plist/entitlements; whatever they do,
        // import handling must never take launch
        // down. Read off-main with a size cap (the
        // old synchronous Data(contentsOf:) on an
        // arbitrary shared file could jetsam/crash
        // at open), log every step, fail silent.
        AppLog.log(
            "incoming url: \(url.scheme ?? "?") "
            + url.lastPathComponent,
            category: "app")
        guard url.isFileURL else {
            store.pendingParseText = url.absoluteString
            store.requestedTab = 0
            return
        }
        let store = self.store
        Task.detached(priority: .userInitiated) {
            let scoped = url
                .startAccessingSecurityScopedResource()
            defer {
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            let size = (try? url.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard size > 0, size <= 10 * 1024 * 1024,
                  let data = try? Data(contentsOf: url)
            else {
                AppLog.log(
                    "incoming file skipped size=\(size)",
                    category: "app")
                return
            }
            await MainActor.run {
                if url.pathExtension.lowercased()
                    == "torrent" {
                    store.pendingTorrent = (
                        name: url.lastPathComponent,
                        data: data)
                    store.requestedTab = 0
                } else if let imported = try?
                    SourceConfigImport.parse(
                        data: data,
                        sourceURL: url.lastPathComponent),
                    !imported.isEmpty {
                    VideoSourceStore.shared.sources
                        .append(contentsOf: imported)
                    store.requestedTab = 2
                } else {
                    store.pendingTorrent = (
                        name: url.lastPathComponent,
                        data: data)
                    store.requestedTab = 0
                }
            }
        }
    }
}


/// Simulator mock of the cloud-play path (v1.5.2): tap fetches a
/// "signed URL" (bundled sample via file URL after a delay, or
/// an injected failure), then presents the player exactly like
/// CloudTaskSection does (fullScreenCover). Lets CI assert the
/// player opens, controls respond, back returns, and the
/// fetch-failure path toasts instead of freezing.
private struct UITestCloudPlayView: View {
    @State private var playItem: CloudPlayItem?
    @State private var toast: PBToast?

    var body: some View {
        VStack(spacing: 20) {
            Text("云端文件（自测）")
            Button("云端播放") { play(fail: false) }
                .accessibilityIdentifier("cloud-play-mock")
            Button("云端播放（模拟失败）") { play(fail: true) }
                .accessibilityIdentifier("cloud-play-mock-fail")
        }
        .pbToast($toast)
        .fullScreenCover(item: $playItem) { item in
            PlayerView(cloudItem: item)
        }
    }

    /// v1.8: the player opens immediately and resolves inside,
    /// exactly like the real cloud paths; the mock fetch takes
    /// 3s so CI can assert the loading stage appears first
    /// (CI run #28: at 1.2s the stage could be gone before
    /// XCUI's first accessibility snapshot on a slow runner).
    private func play(fail: Bool) {
        playItem = CloudPlayItem(title: "uitest-sample.mp4") {
            try await Task.sleep(nanoseconds: 6_000_000_000)
            if fail {
                throw GuangYaClient.GuangYaError.server(
                    "获取播放地址超时，请重试")
            }
            guard let sample = Bundle.main.url(
                forResource: "uitest-sample", withExtension: "mp4")
            else {
                throw GuangYaClient.GuangYaError.emptyResponse("自测样本")
            }
            return (sample, [:])
        }
    }
}
