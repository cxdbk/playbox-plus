import SwiftUI

/// PlayBox+ shell: 首页 / 解析 / 任务 / 我的 (dark UI, v1 design).
struct ContentView: View {
    @EnvironmentObject private var store: TaskStore
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            HomeView()
                .tabItem { Label("首页", systemImage: "house.fill") }
                .tag(0)
            ParseView()
                .tabItem { Label("解析", systemImage: "link.badge.plus") }
                .tag(1)
            TaskListView()
                .tabItem { Label("任务", systemImage: "arrow.down.circle.fill") }
                .tag(2)
            MeView()
                .tabItem { Label("我的", systemImage: "person.crop.circle.fill") }
                .tag(3)
        }
        .tint(PBTheme.accent)
        .onChange(of: store.requestedTab) { tab in
            if let tab {
                selectedTab = tab
                store.requestedTab = nil
            }
        }
    }
}
