import SwiftUI
import UIKit

extension Notification.Name {
    /// Dock tap on the already-selected tab: pop that
    /// section's navigation stack to its root.
    static let pbPopToRoot =
        Notification.Name("pb-pop-to-root")
}

/// PlayBox+ shell: 首页 / 任务 / 已下载 / 视频源 / 我的.
/// v1.8.58: 解析 tab removed — link parsing lives on 首页
/// (paste entry + embedded parse section); 视频源 sits
/// immediately left of 我的.
/// v1.5 iPad canvas: regular width (iPad full screen, either
/// orientation) gets a NavigationSplitView sidebar; compact width
/// (iPhone, iPad split-screen narrow window) keeps the tab bar.
/// Switching is driven purely by horizontalSizeClass.
struct ContentView: View {
    @EnvironmentObject private var store: TaskStore
    @ObservedObject private var themeStore = PBThemeStore.shared
    @ObservedObject private var adminBackend = AdminBackend.shared
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    // SceneStorage, not @State: if iOS reclaims the app
    // while the user is in another app, relaunch lands
    // back on the same tab (and each tab restores its
    // own stack, see NavigationRestoration.swift).
    // 冷启动回首页：不用 SceneStorage 恢复旧
    // tab（恢复到已下载页时首帧就建本地文件/
    // 挂载恢复，iPad 巨魔启动闪退嫌疑路径；
    // 且用户要求退出再打开在首页）。
    @State private var selectedTab = 0
    /// Process-lifetime, not @State: a recreated shell
    /// (size-class / split switch) must not re-validate
    /// against a possibly stale durable mirror and yank
    /// the user back to 首页 mid-session.
    private static var didValidateTab = false
    // iPad portrait: NavigationSplitView hides the sidebar by
    // default (detail full-width, toggle to reveal), so the four
    // sections are not visible/tappable on launch. Force both
    // columns visible; also what the iPad canvas wants.
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @Namespace private var tabLens
    @State private var dockPressIndex: Int?
    /// Tab selected when the dock gesture began. Pop-to-root
    /// only on a re-tap of that tab: onChanged switches
    /// selectedTab live, so comparing at onEnded popped the
    /// stack of every tab the user switched TO (二级界面
    /// survives tab switch, CI #127).
    @State private var dockStartTab: Int?
    private struct Section: Identifiable {
        let id: Int
        let title: String
        let systemImage: String
    }

    // Order is the dock order:
    // 首页 / 任务 / 已下载 / 视频源 / 我的.
    // Ids stay stable (已下载=5, 视频源=4, 任务=2,
    // 我的=3); id 1 was the removed 解析 tab.
    private let sections = [
        Section(id: 0, title: "首页", systemImage: "house.fill"),
        Section(id: 2, title: "任务", systemImage: "arrow.down.circle.fill"),
        Section(id: 5, title: "已下载",
                systemImage: "folder.fill"),
        Section(id: 4, title: "视频源",
                systemImage: "play.rectangle.on.rectangle.fill"),
        Section(id: 3, title: "我的", systemImage: "person.crop.circle.fill"),
    ]

    var body: some View {
        Group {
            // Idiom, not size class alone: a Max/Plus iPhone in
            // landscape reports regular width, so branching on
            // sizeClass alone rebuilt the whole shell on rotate
            // and destroyed the presented player cover (v1.8.18
            // device report: fullscreen tap rotated the whole
            // app and the video exited). iPhone always tabs;
            // iPad split-screen narrow still falls back to tabs.
            // iPadOS 16 NavigationSplitView (balanced +
            // columnVisibility .all + sidebar List) is
            // the iPad-only launch path that white-screen
            // crashes under TrollStore on 16.4.1 while
            // iPhone (tab shell) and iOS 17+ iPad run.
            // iOS 16 iPad gets the same dock shell as
            // iPhone; split view returns on iOS 17+.
            if UIDevice.current.userInterfaceIdiom == .pad,
               sizeClass == .regular,
               ProcessInfo.processInfo
                   .isOperatingSystemAtLeast(
                       OperatingSystemVersion(
                           majorVersion: 17,
                           minorVersion: 0,
                           patchVersion: 0)) {
                splitShell
            } else {
                tabShell
            }
        }
        // NO .id(theme-scheme) rebuild here: changing the
        // shell's identity destroyed every tab's
        // NavigationStack, so a theme switch — or a system
        // light/dark flip landing while backgrounded —
        // popped 二级界面 back to the root on return
        // (device report: 切别的软件复制再回来自己退出).
        // Theme restyle does not need it: every themed
        // surface observes PBThemeStore itself (see
        // Theme.swift — this view observing it alone left
        // pages stale until 切后台, because unchanged child
        // bodies are skipped), so a switch restyles in
        // place, stacks and presented covers intact.
        .tint(PBTheme.accent)
        // 后台未读公告横幅：顶部浮层逐条展示，
        // 「知道了」记已读不再重复（AdminBackend）。
        .overlay(alignment: .top) {
            if let announcement =
                adminBackend.pendingAnnouncements.first {
                AdminAnnouncementBanner(
                    announcement: announcement,
                    remainingCount:
                        adminBackend.pendingAnnouncements.count,
                    onDismiss: {
                        withAnimation {
                            adminBackend.markAnnouncementRead(
                                announcement)
                        }
                    })
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .transition(.move(edge: .top)
                        .combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.25),
                   value: adminBackend
                       .pendingAnnouncements.first?.id)
        // Feed the real system scheme to the theme store:
        // with the window override unspecified (跟随系统) the
        // environment scheme IS the system appearance and
        // flips live; PBTheme.isLight reads the store, not
        // the (possibly overridden) trait collection.
        .onAppear {
            if !Self.didValidateTab {
                Self.didValidateTab = true
                // UI tests share one container across
                // launches: a restored tab from a previous
                // test would break determinism, so tests
                // always start on 首页. Real launches only
                // validate the stored id (1 was the removed
                // 解析 tab). First appear only — a later
                // onAppear (cover dismissed) must not yank
                // the user back to 首页.
                // 退出再打开回首页 (user 2026-12-31):
                // cold launch always lands on 首页,
                // whatever tab was open when the app
                // was killed. In-session tab/stack
                // survival across backgrounding is
                // unchanged.
                if selectedTab != 0 { selectedTab = 0 }
            }
            // Safety net: tab shell is portrait-only; if a
            // player exit left the scene landscape, force
            // it back without waiting for a tab switch.
            OrientationLock.enforcePortrait()
            themeStore.syncSystemSchemeFromWindow()
            // Cold launch counts as 回前台: scenePhase
            // onChange does not fire for the initial
            // .active, so check here too (changeCount
            // gate keeps this read-free unless the
            // clipboard changed while we were gone).
            if !PBLaunchGuard.safeMode {
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 2.0) {
                    PBLaunchGuard.stage("clipboard")
                    ClipboardMagnet
                        .checkOnForeground(store: store)
                }
            }
        }
        .onChange(of: systemScheme) { scheme in
            if themeStore.style == .system {
                themeStore.syncSystemScheme(
                    isLight: scheme == .light)
            }
        }
        .onChange(of: themeStore.style) { _ in
            themeStore.syncSystemSchemeFromWindow()
        }
        // A system light/dark flip can land while the app is
        // backgrounded, where colorScheme onChange delivery
        // on return is not guaranteed: re-assert the window
        // override and re-read the system appearance on
        // foreground. Surfaces observing PBThemeStore then
        // restyle in place — no shell rebuild, stacks intact.
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                themeStore.applyWindowOverride()
                // Clipboard gained a magnet while we
                // were away -> fill 首页 parse box
                // (gated so plain returns never read
                // the pasteboard; see ClipboardMagnet).
                ClipboardMagnet
                    .checkOnForeground(store: store)
            } else {
                ClipboardMagnet.noteBackgrounded()
            }
        }
        // v1.5.1: every button/link/menu in the app gets pressed
        // scale/opacity + haptic unless it opts into a variant.
        .buttonStyle(.pbPlain)
        .onChange(of: selectedTab) { tab in
            PBHaptics.tap()
            if !PBNavRestore.isUITest {
                PBNavRestore.setDurableValue(
                    String(tab), forKey: PBNavRestore.tabKey)
            }
        }
        .onChange(of: store.requestedTab) { tab in
            if let tab {
                selectedTab = tab
                store.requestedTab = nil
            }
        }
    }

    // MARK: - Compact (iPhone / narrow split-screen)

    private var tabShell: some View {
        // Only the selected section is built.
        // TabView instantiated every tab at launch
        // (已下载/挂载 store, sources, me), all on
        // the iPadOS 16 launch path; dock + section
        // is enough, stacks restore via PBNavRestore.
        ZStack {
            sectionView(selectedTab)
                    // Reserve room so page content scrolls clear
                    // of the floating island instead of hiding
                    // under it. Per-section, not on the TabView:
                    // TabView resets each tab's safe area, so a
                    // TabView-level inset never reached the pages
                    // (run #53: cloud-pan115, gy-retry and the
                    // local batch-delete bar all sat under the
                    // capsule and their taps were swallowed).
                    // Applied outside each section's
                    // NavigationStack, the inset also lifts
                    // pushed pages' bottom bars above the island.
                    .safeAreaInset(edge: .bottom) {
                        Color.clear.frame(height: 86)
                            .allowsHitTesting(false)
                    }
        }
        .overlay(alignment: .bottom) { floatingTabBar.zIndex(999) }
    }

    /// v1.8.22 磨砂透镜+浮岛底栏 (original implementation):
    /// a floating glass capsule; the selected tab sits under a
    /// magnified elliptical lens that springs between tabs via
    /// matchedGeometryEffect, icon enlarged with its label
    /// shown, unselected tabs icon-only and dimmed.
    private var floatingTabBar: some View {
        // Press-and-slide (v1.8.67, iOS glass style):
        // touch down and slide across the dock, the lens
        // follows the finger and switches live; a plain
        // tap is just a zero-distance slide. Tapping the
        // already-selected tab pops its stack to root
        // (集数/简介界面点 dock 没反应 report).
        GeometryReader { geo in
            HStack(spacing: 2) {
                ForEach(Array(sections.enumerated()),
                        id: \.element.id) { index, section in
                    tabCell(section, index: index)
                }
            }
            .padding(6)
            .background { tabBarSurface }
            .contentShape(Capsule(style: .continuous))
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let width = geo.size.width - 12
                        let slot = width
                            / CGFloat(sections.count)
                        let index = min(
                            max(Int((value.location.x - 6)
                                    / slot), 0),
                            sections.count - 1)
                        if dockPressIndex == nil {
                            dockStartTab = selectedTab
                        }
                        if dockPressIndex != index {
                            dockPressIndex = index
                            PBHaptics.tap()
                            // 底栏最高优先级、点击直达:
                            // switch in the same touch
                            // turn, no spring transaction
                            // gating the page change
                            // (lens still springs via
                            // tabCell's own animation).
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                selectedTab =
                                    sections[index].id
                            }
                        }
                    }
                    .onEnded { _ in
                        // 点击底栏就返回对应界面根页:
                        // every dock tap pops the target
                        // section to its root, not only
                        // a re-tap of the current tab.
                        if dockPressIndex != nil {
                            NotificationCenter.default.post(
                                name: .pbPopToRoot,
                                object: selectedTab)
                        }
                        dockPressIndex = nil
                        dockStartTab = nil
                    })
        }
        .frame(height: 64)
        .frame(maxWidth: 560)
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private var tabBarSurface: some View {
        // v1.8.23 liquid glass: neutral refractive capsule,
        // background colour shows through, no tint of its own.
        PBLiquidLens(shape: Capsule(style: .continuous),
                     originalFill: PBTheme.card)
            .shadow(color: PBTheme.glassShadow, radius: 12, y: 6)
    }

    private func tabCell(_ section: Section,
                         index: Int) -> some View {
        let selected = selectedTab == section.id
        let pressed = dockPressIndex == index
        return HStack(spacing: 5) {
            Image(systemName: section.systemImage)
                .font(.system(size: 18, weight: .semibold))
                .scaleEffect(selected ? 1.20 : 1.0)
            if selected {
                Text(section.title)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize()
                    .transition(.opacity.combined(
                        with: .move(edge: .leading)))
            }
        }
        .foregroundStyle(selected
            ? AnyShapeStyle(PBTheme.accent)
            : AnyShapeStyle(.secondary))
        .frame(maxWidth: .infinity)
        .frame(height: 52)
        .scaleEffect(pressed ? 0.94 : 1)
        .background {
            if selected {
                PBLiquidLens(shape: Capsule(style: .continuous))
                    .matchedGeometryEffect(id: "tab-lens",
                                           in: tabLens)
            }
        }
        .contentShape(Capsule(style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("tab-\(section.id)")
        .accessibilityLabel(section.title)
        .accessibilityAddTraits(
            selected ? [.isButton, .isSelected] : [.isButton])
        .animation(.spring(response: 0.28, dampingFraction: 0.82),
                   value: selectedTab)
        .animation(.easeOut(duration: 0.12), value: pressed)
    }

    // MARK: - Regular (iPad)

    private var splitShell: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            // Plain Button rows, NOT List(selection:) +
            // simultaneous TapGesture: the gesture on a
            // selectable row swallowed List selection on
            // iPad (CI runs #105/#107: every test tapping a
            // non-home sidebar section stayed on 首页, so
            // 任务/视频源/我的 content never appeared; only
            // 首页 taps passed). A Button row switches
            // explicitly and still posts pop-to-root on a
            // re-tap of the selected section.
            List {
                SwiftUI.Section {
                    ForEach(sections) { section in
                        Button {
                            // 底栏最高优先级、点击直达
                            // (2026-12-31): switch AND pop
                            // the target section to its
                            // root, same as the iPhone dock
                            // — not only on a re-tap. Post
                            // after the switch so the newly
                            // shown section receives it.
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                selectedTab = section.id
                            }
                            DispatchQueue.main.async {
                                NotificationCenter.default
                                    .post(name: .pbPopToRoot,
                                          object: section.id)
                            }
                        } label: {
                            Label(section.title,
                                  systemImage: section.systemImage)
                                .frame(maxWidth: .infinity,
                                       alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier(
                            "section-\(section.id)")
                        .accessibilityAddTraits(
                            selectedTab == section.id
                                ? [.isSelected] : [])
                        .listRowBackground(
                            selectedTab == section.id
                                ? Color.primary.opacity(0.12)
                                : Color.clear)
                    }
                } header: {
                    Text("PlayBox+")
                        .font(.title3.bold())
                        .foregroundStyle(.primary)
                        .textCase(nil)
                }
            }
            .scrollContentBackground(.hidden)
            .pbGlassBackground()
            .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 300)
        } detail: {
            // ONE section at a time. Stacking every visited
            // section in a ZStack (1.8.95 keep-alive) put
            // several NavigationStacks in the split detail
            // column and pushes landed in a hidden stack:
            // CI #129 iPad task detail / source detail /
            // episode list never appeared. Stack survival
            // across switches is PBNavPathRestore's
            // in-memory path cache instead.
            sectionView(selectedTab)
        }
        .navigationSplitViewStyle(.balanced)
    }

    @ViewBuilder
    private func sectionView(_ id: Int) -> some View {
        switch id {
        case 5: DownloadedTabView()
        case 4: SourcesView()
        case 2: TaskListView()
        case 3: MeView()
        default: HomeView()
        }
    }
}


/// 已下载底栏页 (user 2026-12-31): the same
/// LocalFilesView （挂载文件夹 + 已下载文件 +
/// 播放记录） as its own dock section, with its
/// own navigation stack / mounted-folder route.
// NOT a single-case enum: Xcode 27's Swift emits a
// strong import of swift_initEnumMetadataSingleCase
// for single-case enum metadata, which the iOS 16
// Swift runtime does not export — dyld killed the
// app pre-main on iPad (iOS 16.4.1 white-screen
// flash, 1.8.251/252) while iOS 27 phone/simulator
// ran fine. A struct route has no enum metadata.
private struct DownloadedRoute: Hashable {
    let mountedFolderID: UUID
}

private struct DownloadedTabView: View {
    @State private var path: [DownloadedRoute] = []
    @ObservedObject private var mounts =
        MountedFolderStore.shared

    var body: some View {
        NavigationStack(path: $path) {
            LocalFilesView<DownloadedRoute>(
                mountedRoute: {
                    DownloadedRoute(
                        mountedFolderID: $0.id)
                })
            .navigationDestination(
                for: DownloadedRoute.self
            ) { route in
                if let folder = mounts.folders
                    .first(where: {
                        $0.id == route.mountedFolderID
                    }) {
                    MountedFolderDetailView(
                        folder: folder)
                }
            }
        }
        .onReceive(NotificationCenter.default
            .publisher(for: .pbPopToRoot)) { note in
            if (note.object as? Int) == 5 {
                path = []
            }
        }
    }
}
