import SwiftUI
import UIKit

/// Launch crash-loop guard (iPadOS 16 TrollStore:
/// 1.8.272 opens, dies ~3s in — the deferred launch
/// jobs land at 1.0/1.5/2.0/2.5s, so the killer is
/// one of them, but without a device crash log it
/// cannot be pinned to one). Persist a stage marker
/// synchronously at launch; surviving 6s marks the
/// launch stable. If the previous launch never
/// reached stable, this launch is safe mode: every
/// deferred job (bootstrap auto-restart, mount
/// resolve, admin fetch, clipboard, legacy download
/// reconnect, inbox scan) is skipped, 首页 alone
/// renders, and manual actions still work (they call
/// bootstrap/bind on demand). First launch of a new
/// build may still flash once; the next opens.
enum PBLaunchGuard {
    private static let stageKey = "pb-launch-stage-v1"
    private(set) static var safeMode = false
    private static var began = false

    static func begin() {
        guard !began else { return }
        began = true
        let d = UserDefaults.standard
        let prev = d.string(forKey: stageKey)
        safeMode = prev != nil && prev != "stable"
            && !TaskStore.isUITest
        d.set("launching", forKey: stageKey)
        d.synchronize()
        AppLog.log(
            "launch guard prev=\(prev ?? "none") "
            + "safeMode=\(safeMode)",
            category: "app",
            level: safeMode ? .warning : .info)
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 6.0) {
            d.set("stable", forKey: stageKey)
            d.synchronize()
            AppLog.log("launch guard stable",
                       category: "app")
        }
    }

    /// Stage marker before each deferred job, so a
    /// device log export names the last job started
    /// before a crash.
    static func stage(_ name: String) {
        AppLog.log("launch stage: \(name)",
                   category: "app")
    }
}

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
        guard UIDevice.current.userInterfaceIdiom != .pad
        else { return }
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
        // iPad is never pinned (supported orientations
        // .all); requesting portrait geometry on iPad
        // at launch fights the split/tab shell.
        guard UIDevice.current.userInterfaceIdiom != .pad
        else { return }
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
        AppLog.log("app launched", category: "app")
        PBLaunchGuard.begin()
        // Defer every non-essential launch job past the
        // first frame: background-download reconnect and
        // the SecTask (private dlsym) signing diagnostic
        // both ran synchronously in didFinishLaunching;
        // on iPadOS 16.4.1 TrollStore the app died
        // white-screen before any UI. Neither is needed
        // to show 首页.
        // No SecTask signing diagnostic at launch
        // any more (private dlsym; mount page/refusal
        // logs it on demand). Legacy reconnect is
        // pushed to 8s and skipped in safe mode.
        if !PBLaunchGuard.safeMode {
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 8.0) {
                PBLaunchGuard.stage("reconnectPending")
                _ = PBRunCatchingException {
                    CloudFileDownloader
                        .reconnectPending()
                }
            }
        }
        return true
    }

    /// 分享/「用 PlayBox+ 打开」的 UIKit 入口，与
    /// SwiftUI onOpenURL 双路接住（FileImportCoordinator
    /// 内去重），再加 Documents/Inbox 扫描兜底。
    /// magnet/ed2k 链接也走这里，协调器内分流，
    /// 不会被文件逻辑吞掉。
    func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        Task { @MainActor in
            FileImportCoordinator.shared.handleIncoming(
                url, source: "AppDelegate")
        }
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
    @Environment(\.scenePhase) private var scenePhase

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
                    // First frame first: import bind/inbox
                    // scan, theme window override and the
                    // admin-backend fetch are deferred so
                    // launch on iPadOS 16 cannot die in
                    // them before 首页 renders.
                    if !PBLaunchGuard.safeMode {
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + 1.0) {
                            PBLaunchGuard.stage(
                                "importBind+theme")
                            FileImportCoordinator.shared
                                .bind(store)
                            themeStore
                                .applyWindowOverride()
                        }
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + 4.0) {
                            PBLaunchGuard.stage(
                                "adminStart")
                            AdminBackend.shared.start()
                        }
                    }
                    if !injectedUITestMagnet,
                       ProcessInfo.processInfo.arguments
                           .contains("--uitest-magnet") {
                        injectedUITestMagnet = true
                        store.pendingParseText = Self.uiTestMagnet
                        store.requestedTab = 0
                    }
                }
                .onOpenURL { url in
                    FileImportCoordinator.shared
                        .handleIncoming(
                            url, source: "onOpenURL")
                }
                .onChange(of: scenePhase) { phase in
                    if phase == .active,
                       !PBLaunchGuard.safeMode {
                        FileImportCoordinator.shared
                            .importInboxIfNeeded()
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
