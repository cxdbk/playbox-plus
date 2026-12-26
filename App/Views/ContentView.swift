import SwiftUI
import UIKit

/// PlayBox+ shell: 首页 / 解析 / 任务 / 我的 (dark UI).
/// v1.5 iPad canvas: regular width (iPad full screen, either
/// orientation) gets a NavigationSplitView sidebar; compact width
/// (iPhone, iPad split-screen narrow window) keeps the tab bar.
/// Switching is driven purely by horizontalSizeClass.
struct ContentView: View {
    @EnvironmentObject private var store: TaskStore
    @ObservedObject private var themeStore = PBThemeStore.shared
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selectedTab = 0
    // iPad portrait: NavigationSplitView hides the sidebar by
    // default (detail full-width, toggle to reveal), so the four
    // sections are not visible/tappable on launch. Force both
    // columns visible; also what the iPad canvas wants.
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @Namespace private var tabLens

    private struct Section: Identifiable {
        let id: Int
        let title: String
        let systemImage: String
    }

    private let sections = [
        Section(id: 0, title: "首页", systemImage: "house.fill"),
        Section(id: 1, title: "解析", systemImage: "link.badge.plus"),
        Section(id: 2, title: "任务", systemImage: "arrow.down.circle.fill"),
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
            if UIDevice.current.userInterfaceIdiom == .pad,
               sizeClass == .regular {
                splitShell
            } else {
                tabShell
            }
        }
        // Theme switch (or system light/dark flip in 跟随系统)
        // rebuilds the shell so every surface re-reads the style
        // tokens immediately; selectedTab lives here and survives.
        .id("\(themeStore.style.rawValue)-\(systemScheme)")
        .tint(PBTheme.accent)
        // v1.5.1: every button/link/menu in the app gets pressed
        // scale/opacity + haptic unless it opts into a variant.
        .buttonStyle(.pbPlain)
        .onChange(of: selectedTab) { _ in PBHaptics.tap() }
        .onChange(of: store.requestedTab) { tab in
            if let tab {
                selectedTab = tab
                store.requestedTab = nil
            }
        }
    }

    // MARK: - Compact (iPhone / narrow split-screen)

    private var tabShell: some View {
        TabView(selection: $selectedTab) {
            ForEach(sections) { section in
                sectionView(section.id)
                    .toolbar(.hidden, for: .tabBar)
                    .tag(section.id)
            }
        }
        // Reserve room so page content scrolls clear of the
        // floating island instead of hiding under it.
        .safeAreaInset(edge: .bottom) {
            Color.clear.frame(height: 86)
        }
        .overlay(alignment: .bottom) { floatingTabBar }
    }

    /// v1.8.22 磨砂透镜+浮岛底栏 (original implementation):
    /// a floating glass capsule; the selected tab sits under a
    /// magnified elliptical lens that springs between tabs via
    /// matchedGeometryEffect, icon enlarged with its label
    /// shown, unselected tabs icon-only and dimmed.
    private var floatingTabBar: some View {
        HStack(spacing: 2) {
            ForEach(sections) { section in
                tabButton(section)
            }
        }
        .padding(6)
        .frame(maxWidth: 520)
        .background { tabBarSurface }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var tabBarSurface: some View {
        if PBTheme.isGlass {
            Capsule(style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    Capsule(style: .continuous)
                        .fill(LinearGradient(
                            colors: [
                                Color.white.opacity(
                                    PBTheme.isLight ? 0.38 : 0.14),
                                Color.white.opacity(0.02),
                                Color.clear,
                            ],
                            startPoint: .top, endPoint: .center)))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(PBTheme.glassStroke, lineWidth: 0.75))
                .shadow(color: PBTheme.glassShadow,
                        radius: 24, y: 10)
        } else {
            Capsule(style: .continuous)
                .fill(PBTheme.card)
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color.white.opacity(0.10),
                                lineWidth: 0.75))
                .shadow(color: .black.opacity(0.35),
                        radius: 18, y: 8)
        }
    }

    private func tabButton(_ section: Section) -> some View {
        let selected = selectedTab == section.id
        return Button {
            withAnimation(.spring(response: 0.42,
                                  dampingFraction: 0.72)) {
                selectedTab = section.id
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: section.systemImage)
                    .font(.system(size: 19, weight: .semibold))
                    .scaleEffect(selected ? 1.16 : 1.0)
                if selected {
                    Text(section.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .transition(.opacity.combined(
                            with: .move(edge: .leading)))
                }
            }
            .foregroundStyle(selected
                ? AnyShapeStyle(PBTheme.accent)
                : AnyShapeStyle(.secondary))
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background {
                if selected {
                    Capsule(style: .continuous)
                        .fill(PBTheme.isGlass
                            ? AnyShapeStyle(.ultraThinMaterial)
                            : AnyShapeStyle(
                                PBTheme.accent.opacity(0.20)))
                        .overlay(
                            Capsule(style: .continuous)
                                .fill(LinearGradient(
                                    colors: [
                                        Color.white.opacity(
                                            PBTheme.isLight
                                                ? 0.55 : 0.28),
                                        Color.white.opacity(0.04),
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom)))
                        .overlay(
                            Capsule(style: .continuous)
                                .stroke(PBTheme.glassStroke,
                                        lineWidth: 0.75))
                        .shadow(color: PBTheme.accent
                                    .opacity(0.28),
                                radius: 12, y: 4)
                        .matchedGeometryEffect(id: "tab-lens",
                                               in: tabLens)
                }
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("tab-\(section.id)")
        .accessibilityLabel(section.title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .animation(.spring(response: 0.38, dampingFraction: 0.55),
                   value: selectedTab)
    }

    // MARK: - Regular (iPad)

    private var splitShell: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: sidebarSelection) {
                SwiftUI.Section {
                    ForEach(sections) { section in
                        Label(section.title, systemImage: section.systemImage)
                            .accessibilityIdentifier("section-\(section.id)")
                            .tag(section.id)
                            .listRowBackground(Color.clear)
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
            sectionView(selectedTab)
        }
        .navigationSplitViewStyle(.balanced)
    }

    private var sidebarSelection: Binding<Int?> {
        Binding(
            get: { selectedTab },
            set: { if let value = $0 { selectedTab = value } })
    }

    @ViewBuilder
    private func sectionView(_ id: Int) -> some View {
        switch id {
        case 1: ParseView()
        case 2: TaskListView()
        case 3: MeView()
        default: HomeView()
        }
    }
}
