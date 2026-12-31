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
/// 3. Scene discard + in-page stacks: @SceneStorage is
///    gone when the system discards the scene, and the
///    光鸭 drive's folder breadcrumb was plain @State,
///    so returning from another app inside a folder
///    landed one level up (the drive root). Every path
///    is therefore also mirrored into UserDefaults
///    (durable across scene discard / process kill),
///    and the GuangYa breadcrumb chain （面包屑 /
///    当前文件夹 id 链） is persisted the same way and
///    validated against the server on restore: a folder
///    that no longer exists truncates the chain at its
///    parent instead of restoring into a dead folder.
/// 4. Presented sheets: 源管理 was a plain @State sheet,
///    so it was the one level none of the above covered
///    — 切别的软件复制（进程被回收/场景被丢弃）再回来，
///    tab 和导航栈都恢复了，源管理却消失了。Its
///    presentation is now persisted the same way
///    (PBPresentedRestore) and re-presented on return;
///    only an explicit dismiss while the app is active
///    clears it.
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
    case povList
    case source(SourceVideo)
    case mountedFolder(UUID)
}

/// One level of the 光鸭云盘 breadcrumb chain. `id` is
/// the folder's fileID ("" = drive root); the whole
/// chain is the drive's internal navigation stack, so
/// it is persisted exactly like a tab's route path.
struct GuangYaCrumb: Identifiable, Hashable, Codable {
    let id: String
    let name: String

    static let root = GuangYaCrumb(id: "", name: "光鸭云盘")
}

enum PBNavRestore {
    static var isUITest: Bool { TaskStore.isUITest }

    /// 退出再打开回首页 (user 2026-12-31): a cold launch
    /// lands on 首页 root — no tab, stack or sheet is
    /// restored from SceneStorage/UserDefaults. In-session
    /// survival is untouched: backgrounding with the
    /// process alive keeps everything, and the in-memory
    /// PBNavPathCache still hands paths back across iPad
    /// section switches within this launch. Only the
    /// cross-launch restore is suppressed.
    static let coldLaunchSuppressesRestore = true

    static func shouldRestoreFromStorage(
        coldLaunch: Bool = coldLaunchSuppressesRestore,
        uiTest: Bool = isUITest) -> Bool {
        !coldLaunch && !uiTest
    }

    /// Storage keys, shared by @SceneStorage and the
    /// UserDefaults durable mirror so both layers hold
    /// the same value under the same name.
    static let tabKey = "pb-selected-tab-v1"
    static let homeKey = "pb-nav-home-v1"
    static let tasksKey = "pb-nav-tasks-v1"
    static let sourcesKey = "pb-nav-sources-v1"
    static let sourcesCategoryKey =
        "pb-nav-sources-category-v1"
    static let meKey = "pb-nav-me-v1"
    static let guangyaKey = "pb-nav-guangya-v1"
    /// 源管理 sheet presentation ("1" = open). Same
    /// @SceneStorage + durable-mirror pairing as the
    /// nav paths, under its own key.
    static let sourcesManageKey =
        "pb-sheet-sources-manage-v1"
    /// 主观视角片单 pushed from 视频源 top entry
    /// ("1" = open), same pairing as above.
    static let sourcesPOVKey = "pb-nav-sources-pov-v1"
    static let cloudLoginKey = "pb-sheet-cloud-login-v1"

    // MARK: - Durable mirror (UserDefaults)

    /// @SceneStorage survives process death only while
    /// the system keeps the scene; a discarded scene
    /// (swipe-kill, memory pressure reclaiming the
    /// scene) loses it. The durable mirror is the
    /// fallback that still restores the exact level.
    /// Empty value removes the key, so pop-to-root
    /// leaves nothing stale to resurrect.
    static func durableValue(
        forKey key: String,
        defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: key) ?? ""
    }

    static func setDurableValue(
        _ value: String, forKey key: String,
        defaults: UserDefaults = .standard) {
        if value.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(value, forKey: key)
        }
    }

    /// Restore candidate: durable mirror first (it is
    /// written on every change, so it is never older
    /// than the scene copy), scene value as fallback
    /// for paths stored by builds without the mirror.
    static func restoreCandidate(
        sceneValue: String, storageKey: String?,
        defaults: UserDefaults = .standard) -> String {
        if let storageKey {
            let durable = durableValue(
                forKey: storageKey, defaults: defaults)
            if !durable.isEmpty { return durable }
        }
        return sceneValue
    }

    /// Dock ids in use: 0 首页 / 2 任务 / 4 视频源 / 3 我的.
    /// Id 1 was the removed 解析 tab; anything else
    /// (stale stored value) falls back to 首页.
    static func validatedTab(_ raw: Int) -> Int {
        [0, 2, 5, 4, 3].contains(raw) ? raw : 0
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
            case .source(let video):
                return isValidSourceVideo(video)
            case .favorites, .guangyaDrive, .localFiles:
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
            case .source(let video):
                return isValidSourceVideo(video)
            case .favorites, .guangyaLogin, .pan115Login,
                 .localFiles, .feedback, .logExport,
                 .povList:
                return true
            }
        })
    }

    static func sanitizedTaskPath(
        _ path: [UUID], taskIDs: Set<UUID>) -> [UUID] {
        Array(path.prefix { taskIDs.contains($0) })
    }

    /// A restored 视频源详情 carries its full snapshot
    /// (lines/episodes), so it stays valid even if the
    /// source was later removed/disabled or the detail
    /// came from 收藏； only a structurally empty entry
    /// (corrupt/hand-edited storage) is dead and
    /// truncates the stack at that level.
    static func isValidSourceVideo(
        _ video: SourceVideo) -> Bool {
        !video.vodID.trimmingCharacters(
            in: .whitespacesAndNewlines).isEmpty
            && !video.title.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty
    }

    static func sanitizedSourcePath(
        _ path: [SourceVideo]) -> [SourceVideo] {
        Array(path.prefix { isValidSourceVideo($0) })
    }

    // MARK: - 视频源 category (root-level context)

    /// The category row is the 视频源 root's level
    /// context: popping back from a restored detail
    /// should land on the same category list, not the
    /// default one. Stored as "sourceID|categoryID" so
    /// a category from another source never applies;
    /// reload() additionally drops ids the source no
    /// longer offers （失效截断 to the first category).
    static func encodeSourcesCategory(
        sourceID: UUID, categoryID: String) -> String {
        "\(sourceID.uuidString)|\(categoryID)"
    }

    static func decodeSourcesCategory(
        _ stored: String, sourceID: UUID) -> String? {
        let parts = stored.split(
            separator: "|", maxSplits: 1,
            omittingEmptySubsequences: false)
        guard parts.count == 2,
              String(parts[0]) == sourceID.uuidString
        else { return nil }
        return String(parts[1])
    }

    // MARK: - 光鸭 breadcrumb chain

    /// Canonical chain: root first, no empty-id levels,
    /// no repeated folder id (a repeat means corrupt
    /// storage or a cycle — truncate there), depth
    /// capped like route paths.
    static func normalizedGuangYaPath(
        _ crumbs: [GuangYaCrumb]) -> [GuangYaCrumb] {
        var result: [GuangYaCrumb] = [.root]
        for crumb in crumbs {
            if crumb.id.isEmpty { continue }
            if result.contains(where: { $0.id == crumb.id }) {
                break
            }
            result.append(GuangYaCrumb(
                id: crumb.id,
                name: crumb.name.isEmpty
                    ? "文件夹" : crumb.name))
            if result.count >= 20 { break }
        }
        return result
    }

    /// Root-only encodes to "" so returning to the
    /// drive root clears storage instead of leaving a
    /// stale chain to resurrect.
    static func encodeGuangYaPath(
        _ crumbs: [GuangYaCrumb]) -> String {
        let normalized = normalizedGuangYaPath(crumbs)
        guard normalized.count > 1 else { return "" }
        return encodePath(normalized)
    }

    static func decodeGuangYaPath(
        _ stored: String) -> [GuangYaCrumb]? {
        guard let decoded: [GuangYaCrumb] =
                decodePath(stored) else { return nil }
        let normalized = normalizedGuangYaPath(decoded)
        return normalized.count > 1 ? normalized : nil
    }

    /// Validate a restored chain against the folders
    /// actually present under each parent.
    /// `childrenByParent` holds only parents that were
    /// successfully listed: a crumb missing from its
    /// parent's listing is dead (deleted/moved while
    /// the app was gone) and truncates the chain at
    /// that parent; a parent that could not be listed
    /// (network/auth failure) is unknown, so the rest
    /// of the chain is kept as-is rather than thrown
    /// away on a transient error. Surviving crumbs get
    /// their current server-side names (renames while
    /// away show correctly in the breadcrumb).
    static func sanitizedGuangYaPath(
        _ crumbs: [GuangYaCrumb],
        childrenByParent: [String: [GuangYaCrumb]]
    ) -> [GuangYaCrumb] {
        let normalized = normalizedGuangYaPath(crumbs)
        var result: [GuangYaCrumb] = [.root]
        for (index, crumb) in normalized.enumerated()
        where index > 0 {
            guard let children =
                    childrenByParent[result[index - 1].id]
            else {
                result.append(
                    contentsOf: normalized[index...])
                return result
            }
            guard let match = children.first(
                where: { $0.id == crumb.id }) else {
                return result
            }
            result.append(GuangYaCrumb(
                id: match.id,
                name: match.name.isEmpty
                    ? crumb.name : match.name))
        }
        return result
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
/// In-memory path cache, keyed by storage key. On iPad
/// the split detail renders one section at a time, so
/// switching sections recreates the section view and its
/// @State path; this cache (process-lifetime, so UI tests
/// start clean each launch) hands the path back on
/// return — 二级界面 survives tab switch without stacking
/// hidden NavigationStacks (CI #129).
enum PBNavPathCache {
    static var encodedByKey: [String: String] = [:]
    /// Presented-sheet flags, same in-memory role as
    /// encodedByKey (section/shell switch recreating
    /// the presenting view within this process).
    static var presentedByKey: [String: Bool] = [:]
}

struct PBNavPathRestore<Route: Codable & Equatable>:
    ViewModifier {
    @Binding var path: [Route]
    @Binding var stored: String
    /// UserDefaults mirror key (same name as the
    /// @SceneStorage key); nil keeps scene-only.
    var storageKey: String?
    var sanitize: ([Route]) -> [Route]
    @State private var didRestore = false

    private func writeStored(_ value: String) {
        stored = value
        if let storageKey {
            PBNavRestore.setDurableValue(
                value, forKey: storageKey)
        }
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard !didRestore else { return }
                didRestore = true
                guard path.isEmpty else { return }
                // In-memory cache first (section switch
                // within this process, incl. UI tests);
                // durable storage only on real launches.
                let cached = storageKey.flatMap {
                    PBNavPathCache.encodedByKey[$0]
                }
                let candidate = cached
                    ?? (!PBNavRestore
                            .shouldRestoreFromStorage()
                        ? ""
                        : PBNavRestore.restoreCandidate(
                            sceneValue: stored,
                            storageKey: storageKey))
                guard let restored: [Route] =
                        PBNavRestore.decodePath(candidate)
                else {
                    // Corrupt/foreign stored value: clear
                    // both layers so it is not retried on
                    // every launch.
                    if !candidate.isEmpty {
                        writeStored("")
                    }
                    return
                }
                let clean = sanitize(restored)
                if clean.isEmpty {
                    // Everything stored is dead; clear it
                    // so it is not retried every launch.
                    writeStored("")
                } else {
                    path = clean
                    if clean != restored {
                        // Truncated at a dead level: write
                        // the surviving stack back so the
                        // dead level stays gone.
                        writeStored(
                            PBNavRestore.encodePath(clean))
                    }
                }
            }
            .onChange(of: path) { newPath in
                let encoded =
                    PBNavRestore.encodePath(newPath)
                if let storageKey {
                    PBNavPathCache
                        .encodedByKey[storageKey] = encoded
                }
                guard !PBNavRestore.isUITest else { return }
                writeStored(encoded)
            }
    }
}

extension View {
    func pbRestoreNavPath<Route: Codable & Equatable>(
        _ path: Binding<[Route]>,
        stored: Binding<String>,
        storageKey: String? = nil,
        sanitize: @escaping ([Route]) -> [Route] = { $0 }
    ) -> some View {
        modifier(PBNavPathRestore(
            path: path, stored: stored,
            storageKey: storageKey, sanitize: sanitize))
    }
}

/// Persists a sheet's presentation （源管理） and
/// re-presents it after 切别的软件复制再回来：
///
/// - Process death / scene discard while backgrounded:
///   the open flag is mirrored into @SceneStorage and
///   UserDefaults on every change (like nav paths), and
///   restored once when the presenting view appears
///   again — relaunch lands back in 源管理， not on the
///   视频源 root. The selected tab is already durable
///   (ContentView), so the presenting section is the
///   one that appears.
/// - View recreation within the process (iPad section /
///   shell switch): the in-memory cache hands the flag
///   back, same as PBNavPathRestore.
/// - System teardown while backgrounded: a dismissal
///   that lands while the scene is not active is not
///   the user closing the sheet, so it does not clear
///   the stored flag; on return to active the sheet is
///   re-presented if it was open when backgrounded.
/// Only an explicit dismiss （完成 / swipe) while active
/// clears the flag, so a sheet the user closed never
/// resurrects. UI tests never read/write the stored
/// flag (shared container determinism, as nav paths);
/// the in-memory cache still applies within a launch.
struct PBPresentedRestore: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var stored: Bool
    var storageKey: String
    @Environment(\.scenePhase) private var scenePhase
    @State private var didRestore = false
    @State private var wasPresentedWhenBackgrounded =
        false

    private func writeStored(_ value: Bool) {
        PBNavPathCache.presentedByKey[storageKey] = value
        guard !PBNavRestore.isUITest else { return }
        stored = value
        PBNavRestore.setDurableValue(
            value ? "1" : "", forKey: storageKey)
    }

    private func represent() {
        // Next runloop: presenting during the appear /
        // scene-phase update itself can be dropped by
        // SwiftUI, and the nav-path restore on the same
        // view should settle first.
        DispatchQueue.main.async {
            if !isPresented { isPresented = true }
        }
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard !didRestore else { return }
                didRestore = true
                guard !isPresented else { return }
                let cached = PBNavPathCache
                    .presentedByKey[storageKey]
                let shouldRestore = cached
                    ?? (PBNavRestore
                            .shouldRestoreFromStorage()
                        && (stored
                            || PBNavRestore.durableValue(
                                forKey: storageKey)
                                == "1"))
                if shouldRestore { represent() }
            }
            .onChange(of: isPresented) { presented in
                // Dismissed while not active = system
                // teardown in the background, not the
                // user: keep the stored flag so the
                // foreground / relaunch restore above
                // brings the sheet back.
                if !presented, scenePhase != .active {
                    return
                }
                writeStored(presented)
            }
            .onChange(of: scenePhase) { phase in
                if phase != .active {
                    if isPresented {
                        wasPresentedWhenBackgrounded = true
                    }
                } else if wasPresentedWhenBackgrounded {
                    wasPresentedWhenBackgrounded = false
                    if !isPresented { represent() }
                }
            }
    }
}

/// Item variant of PBPresentedRestore for the cloud
/// login sheet (item = CloudProvider): the popped
/// login page stays resident across backgrounding /
/// process reclaim — 切后台回来登录界面还在，不
/// 自动返回 (user 2026-12-31). Stored value is the
/// provider rawValue; explicit dismiss while active
/// clears it, background teardown does not.
struct PBPresentedItemRestore: ViewModifier {
    @Binding var item: CloudProvider?
    @Binding var stored: String
    var storageKey: String
    @Environment(\.scenePhase) private var scenePhase
    @State private var didRestore = false
    @State private var wasPresentedWhenBackgrounded =
        false

    private func writeStored(_ value: CloudProvider?) {
        guard !PBNavRestore.isUITest else { return }
        stored = value?.rawValue ?? ""
        PBNavRestore.setDurableValue(
            stored, forKey: storageKey)
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard !didRestore else { return }
                didRestore = true
                guard item == nil,
                      PBNavRestore
                        .shouldRestoreFromStorage()
                else { return }
                let raw = stored.isEmpty
                    ? PBNavRestore.durableValue(
                        forKey: storageKey)
                    : stored
                if let provider = CloudProvider(
                    rawValue: raw) {
                    DispatchQueue.main.async {
                        if item == nil {
                            item = provider
                        }
                    }
                }
            }
            .onChange(of: item) { newItem in
                if newItem == nil,
                   scenePhase != .active {
                    return
                }
                writeStored(newItem)
            }
            .onChange(of: scenePhase) { phase in
                if phase != .active {
                    if item != nil {
                        wasPresentedWhenBackgrounded =
                            true
                    }
                } else if wasPresentedWhenBackgrounded {
                    wasPresentedWhenBackgrounded = false
                    if item == nil,
                       let provider = CloudProvider(
                           rawValue: stored) {
                        DispatchQueue.main.async {
                            if item == nil {
                                item = provider
                            }
                        }
                    }
                }
            }
    }
}

extension View {
    func pbRestorePresentedItem(
        _ item: Binding<CloudProvider?>,
        stored: Binding<String>,
        storageKey: String
    ) -> some View {
        modifier(PBPresentedItemRestore(
            item: item, stored: stored,
            storageKey: storageKey))
    }

    func pbRestorePresented(
        _ isPresented: Binding<Bool>,
        stored: Binding<Bool>,
        storageKey: String
    ) -> some View {
        modifier(PBPresentedRestore(
            isPresented: isPresented, stored: stored,
            storageKey: storageKey))
    }
}
