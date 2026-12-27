import SwiftUI

/// Navigation state restoration (二级界面切别的软件复制
/// 再回来自己退出).
///
/// Two layers, because the report has two causes:
/// 1. In-memory: ContentView used to carry
///    `.id(theme-systemScheme)`, so a theme switch or a
///    system light/dark flip (which can land while the
///    app is backgrounded) rebuilt the whole shell and
///    destroyed every tab's NavigationStack. The `.id`
///    is gone; theme tokens re-read through the observed
///    PBThemeStore instead.
/// 2. Process death: iOS may reclaim the app while the
///    user is in another app copying a link. Each tab's
///    path is mirrored into @SceneStorage as JSON and
///    restored on relaunch, so the user lands back on
///    the same 二级界面 instead of the tab root.
///
/// UI tests never read or write the stored paths: CI
/// launches share one app container, and a path restored
/// from a previous test would break determinism
/// (same isolation rule as TaskStore.isUITest).

/// 首页 stack routes. Value-based (not destination
/// links) so the whole stack is one Codable array.
/// Nested pushes （收藏→剧集详情、本地文件→挂载文件夹）
/// are cases here too; the shared child views take a
/// route-builder closure so each tab's stack stays
/// homogeneous.
enum HomeRoute: Hashable, Codable {
    case task(UUID)
    case favorites
    case guangyaDrive
    case localFiles
    case source(SourceVideo)
    case mountedFolder(UUID)
}

/// 我的 stack routes, same shape as HomeRoute.
enum MeRoute: Hashable, Codable {
    case favorites
    case guangyaLogin
    case pan115Login
    case localFiles
    case feedback
    case logExport
    case source(SourceVideo)
    case mountedFolder(UUID)
}

enum PBNavRestore {
    static var isUITest: Bool { TaskStore.isUITest }

    /// Dock ids in use: 0 首页 / 2 任务 / 4 视频源 / 3 我的.
    /// Id 1 was the removed 解析 tab; anything else
    /// (stale stored value) falls back to 首页.
    static func validatedTab(_ raw: Int) -> Int {
        [0, 2, 4, 3].contains(raw) ? raw : 0
    }

    /// Empty path encodes to "" so pop-to-root clears
    /// the stored value instead of leaving a stale stack
    /// that would resurrect on the next relaunch.
    static func encodePath<Route: Codable>(
        _ path: [Route]) -> String {
        guard !path.isEmpty,
              let data = try? JSONEncoder().encode(path)
        else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// nil for empty/corrupt storage: nothing to restore,
    /// start at the root rather than crash or half-restore.
    static func decodePath<Route: Codable>(
        _ stored: String) -> [Route]? {
        let value = stored.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              let decoded = try? JSONDecoder().decode(
                  [Route].self, from: Data(value.utf8)),
              !decoded.isEmpty else { return nil }
        // A real stack is a handful deep; cap a corrupt
        // or hand-edited value instead of pushing forever.
        return Array(decoded.prefix(20))
    }

    /// Truncate at the first route whose target no
    /// longer exists (task deleted, mount removed while
    /// the app was dead): restoring past it would land
    /// on a blank detail page. Truncation, not filtering,
    /// keeps stack semantics (levels below a dead level
    /// were reached through it).
    static func sanitizedHomePath(
        _ path: [HomeRoute],
        taskIDs: Set<UUID>,
        mountedIDs: Set<UUID>) -> [HomeRoute] {
        Array(path.prefix { route in
            switch route {
            case .task(let id): return taskIDs.contains(id)
            case .mountedFolder(let id):
                return mountedIDs.contains(id)
            case .favorites, .guangyaDrive, .localFiles,
                 .source:
                return true
            }
        })
    }

    static func sanitizedMePath(
        _ path: [MeRoute],
        mountedIDs: Set<UUID>) -> [MeRoute] {
        Array(path.prefix { route in
            switch route {
            case .mountedFolder(let id):
                return mountedIDs.contains(id)
            case .favorites, .guangyaLogin, .pan115Login,
                 .localFiles, .feedback, .logExport, .source:
                return true
            }
        })
    }

    static func sanitizedTaskPath(
        _ path: [UUID], taskIDs: Set<UUID>) -> [UUID] {
        Array(path.prefix { taskIDs.contains($0) })
    }
}

/// Mirrors a tab's navigation path into @SceneStorage
/// and restores it once per view instance.
///
/// Restore-once matters: the root view's onAppear fires
/// again when popping back to it, and re-restoring then
/// would resurrect a stack the user just left. A fresh
/// instance (relaunch, or iPad split↔tab shell switch
/// recreating the section) restores from storage, which
/// pop-to-root/back has already kept up to date through
/// the onChange write-through.
struct PBNavPathRestore<Route: Codable & Equatable>:
    ViewModifier {
    @Binding var path: [Route]
    @Binding var stored: String
    var sanitize: ([Route]) -> [Route]
    @State private var didRestore = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard !didRestore else { return }
                didRestore = true
                guard !PBNavRestore.isUITest,
                      path.isEmpty,
                      let restored: [Route] =
                          PBNavRestore.decodePath(stored)
                else { return }
                let clean = sanitize(restored)
                if !clean.isEmpty {
                    path = clean
                } else if clean.count != restored.count {
                    // Everything stored is dead; clear it
                    // so it is not retried every launch.
                    stored = ""
                }
            }
            .onChange(of: path) { newPath in
                guard !PBNavRestore.isUITest else { return }
                stored = PBNavRestore.encodePath(newPath)
            }
    }
}

extension View {
    func pbRestoreNavPath<Route: Codable & Equatable>(
        _ path: Binding<[Route]>,
        stored: Binding<String>,
        sanitize: @escaping ([Route]) -> [Route] = { $0 }
    ) -> some View {
        modifier(PBNavPathRestore(
            path: path, stored: stored, sanitize: sanitize))
    }
}
