import Foundation

/// 挂载文件夹 — SenPlayer 6.2.3 包内实证
/// (~/SenPlayer6.2.3.ipa 反汇编 + Info.plist/
/// entitlements, 2026-12-30):
///   Info.plist: LSSupportsOpeningDocumentsInPlace
///     + UIFileSharingEnabled, both true. No
///     public.folder document-type declaration;
///     per-extension Viewer/Default media entries,
///     public.video/movie/iso-image Default with
///     NO CFBundleTypeRole, UTImported only own
///     subtitle + own movie type. Info.plist also
///     literally carries the macOS sandbox keys
///     com.apple.security.files.bookmarks.app-scope
///     + com.apple.security.files.user-selected.
///     read-write = true (inert on iOS, mirrored
///     here for shape parity). Entitlements:
///     application-identifier/team/iCloud/app-group,
///     NO file entitlement — in-place grant needs
///     none.
///   Pick: 1.8.240 single-variable A/B — UIKit
///     UIDocumentPickerViewController([.folder],
///     asCopy: false) from the topmost VC (the
///     fileImporter channel still failed on device
///     1.8.239 with no mount lines in the exported
///     log). Entry menu/cards unchanged; see
///     FolderMountView / DocumentPickerPresenter.
///   Grant: synchronously startAccessing +
///     bookmarkData in the picker callback.
///     Here: minimalBookmark FIRST (1.8.240),
///     plain (options []) as fallback, resolve
///     options [], stale re-mint minimal-first.
///     Deliberate deviation: the scope
///     stays open while mounted (balanced on
///     remove) instead of SenPlayer's stop-after-
///     bookmark + re-resolve per access, so
///     in-place playback never loses access
///     mid-stream; listing scans through
///     NSFileCoordinator in the background.
/// Root cause found 1.8.241: the UIKit channel
/// also returned cancelled after tapping Open
/// (openSeconds 3-13). The shipped binary had NO
/// code signature / entitlements at all (CI
/// CODE_SIGNING_ALLOWED=NO), so TrollStore had no
/// application-identifier to preserve and iOS
/// refused the in-place grant for the identity-
/// less install. Packaging now ldid fake-signs
/// Packaging/PlayBoxPlus.entitlements
/// (application-identifier suffix == bundle id)
/// into the main executable; see
/// docs/MOUNT-ENTITLEMENTS-20261230.md. A
/// cancelled-after-Open now surfaces as a failure
/// with guidance (DocumentPickerPresenter), never
/// a silent no-op.
struct MountedFolder: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    /// nil = session-only mount: the picker grant
    /// was live and readable but bookmark minting
    /// was refused. Works until relaunch, never
    /// persisted. Optional also decodes mounts
    /// persisted by older builds unchanged.
    var bookmark: Data?
}

@MainActor
final class MountedFolderStore: ObservableObject {
    static let shared = MountedFolderStore()

    @Published private(set) var folders: [MountedFolder] = []
    /// Resolved + access-open folder URLs by mount
    /// id. Missing = bookmark no longer resolves /
    /// folder unreadable （授权失效 row).
    @Published private(set) var resolved: [UUID: URL] = [:]
    /// Last completed background scan per mount;
    /// the UI only reads this cache, never recurses
    /// on the main thread. Missing = scan pending.
    @Published private(set) var cachedVideos: [UUID: [URL]] = [:]

    /// Same key as before the rewrite: mounts the
    /// user already authorized survive the upgrade.
    private static let defaultsKey = "mountedFolders.v1"
    /// Mounts whose scope startAccessing returned
    /// true; remove() stops exactly those (stopping
    /// a scope never started is unbalanced).
    private var scopedIDs: Set<UUID> = []
    private var scanTasks: [UUID: Task<[URL], Never>] = [:]
    private var scanGenerations: [UUID: Int] = [:]

    nonisolated static let mediaExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "avi", "webm", "ts",
        "m2ts", "flv", "wmv", "rmvb", "rm", "mpg", "mpeg",
        "3gp", "vob", "mp3", "m4a", "aac", "flac", "wav",
    ]

    /// Bookmark mint order: minimalBookmark
    /// first, plain fallback (see add()).
    nonisolated static let bookmarkMintOrder:
        [(URL.BookmarkCreationOptions, String)] = [
            (.minimalBookmark, "minimal"),
            ([], "plain"),
        ]

    /// Discriminating checks shown on every mount
    /// refusal, so a device failure separates
    /// folder-location/privacy causes from a stale
    /// authorization instead of reading as a dead
    /// button. (TrollStore install: signing
    /// identity is not the suspect.)
    nonisolated static let failureGuidance =
        "判别办法：①在文件 App 的 iCloud 云盘或"
        + "「我的 iPhone/iPad」根目录新建一个文件夹，"
        + "放一个视频再挂载它——能挂说明原文件夹位置"
        + "或权限有问题；②设置→隐私与安全性→"
        + "文件和文件夹，确认 PlayBox+ 开关打开；"
        + "③若重装/换包后旧挂载失效，先移除旧挂载"
        + "再重新挂载（旧授权绑旧安装）；"
        + "④若同机 SenPlayer 能挂、PlayBox+ 不能，"
        + "是安装/签名身份问题（系统不给原地授权）："
        + "巨魔装请用 1.8.241 或更新的包（旧包没有"
        + "签名身份，挂载必被拒）；证书签（lssign/"
        + "Feather 等）重签时不要改 bundle id、不要"
        + "「保留原 entitlements/保留权限」、不要剥离"
        + "权限，描述文件用显式 App ID（后缀="
        + "com.blmay.playboxplus），否则身份后缀与"
        + " bundle id 不一致必被拒（日志 signing "
        + "diag 行 verdict 会写明）；"
        + "新建文件夹也挂不上，把日志里 mount "
        + "picker 那几行发出来判别（channel="
        + "uikit-document-picker：picked 是选到了、"
        + "cancelled 是取消、picked 后 refused 是"
        + "系统没给原地授权）。"
        + "实在不行可用菜单「拷贝文件夹导入」把整个"
        + "文件夹拷进本地播放，或「文件管理导入」"
        + "拷单个视频（都占空间，不是挂载）。"

    private init() {
        load()
        resolveAll()
    }

    // MARK: - Add / remove

    /// Mount a folder (or single media file opened
    /// in place). MUST be called synchronously from
    /// the document-picker callback: the security
    /// scope is opened and the bookmark minted here,
    /// in the same call stack that received the
    /// grant. Returns an error message, nil on
    /// success (including duplicate = already
    /// mounted).
    func add(url: URL) -> String? {
        if Self.isPickerInboxCopy(url) {
            AppLog.log(
                "mount refused: picker Inbox copy "
                + url.lastPathComponent,
                category: "files", level: .warning)
            return "没挂载上：系统只给了拷贝（Inbox），"
                + "没给原地授权，拷贝不算挂载。"
                + Self.failureGuidance
        }
        // Synchronous grant handling, no hop.
        let scoped = url.startAccessingSecurityScopedResource()
        if resolved.values.contains(where: {
            $0.standardizedFileURL.path
                == url.standardizedFileURL.path
        }) {
            if scoped { url.stopAccessingSecurityScopedResource() }
            AppLog.log(
                "mount add duplicate ignored: "
                + url.lastPathComponent,
                category: "files")
            return nil
        }
        guard Self.isReadableMount(url) else {
            AppLog.log(
                "mount refused: unreadable "
                + "\(url.lastPathComponent) scoped=\(scoped)",
                category: "files", level: .warning)
            if scoped { url.stopAccessingSecurityScopedResource() }
            return "挂载失败：选中的文件夹读不到"
                + "（系统没给原地授权）。"
                + Self.failureGuidance
        }
        // Bookmark is only for relaunch; it never
        // vetoes a live readable grant.
        // minimalBookmark FIRST (1.8.240): it needs
        // no app-scope entitlement and is the shape
        // most likely to mint under a re-signed
        // identity; plain (options []) is the
        // fallback, then session-only.
        var bookmark: Data?
        var bookmarkKind = "none"
        var mintErrors: [String] = []
        for (options, kind) in Self.bookmarkMintOrder {
            do {
                bookmark = try url.bookmarkData(
                    options: options,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil)
                bookmarkKind = kind
                break
            } catch {
                mintErrors.append(
                    kind + ": "
                    + error.localizedDescription)
            }
        }
        if bookmarkKind != "minimal" {
            AppLog.log(
                "mount bookmark minimal-first mint -> "
                + bookmarkKind + " ("
                + mintErrors.joined(separator: "; ")
                + ")",
                category: "files", level: .warning)
        }
        let folder = MountedFolder(
            id: UUID(),
            name: url.lastPathComponent.isEmpty
                ? "文件夹" : url.lastPathComponent,
            bookmark: bookmark)
        folders.append(folder)
        resolved[folder.id] = url
        if scoped { scopedIDs.insert(folder.id) }
        persist()
        AppLog.log(
            "mount add ok: \(folder.name) scoped=\(scoped) "
            + "bookmark=\(bookmarkKind) "
            + "sessionOnly=\(bookmark == nil)",
            category: "files")
        kickScan(folder)
        return nil
    }

    /// Remove a mount. Only the authorization record
    /// goes; folder and files are untouched.
    func remove(_ folder: MountedFolder) {
        scanGenerations[folder.id] =
            (scanGenerations[folder.id] ?? 0) + 1
        scanTasks[folder.id]?.cancel()
        scanTasks[folder.id] = nil
        cachedVideos[folder.id] = nil
        if scopedIDs.remove(folder.id) != nil,
           let url = resolved[folder.id] {
            url.stopAccessingSecurityScopedResource()
        }
        resolved[folder.id] = nil
        folders.removeAll { $0.id == folder.id }
        persist()
        AppLog.log("mount removed: \(folder.name)",
                   category: "files")
    }

    // MARK: - Listing

    func videos(in folder: MountedFolder) -> [URL] {
        cachedVideos[folder.id] ?? []
    }

    /// nil while the first scan is pending (row
    /// shows 正在统计， not a wrong 0).
    func cachedVideoCount(in folder: MountedFolder) -> Int? {
        cachedVideos[folder.id]?.count
    }

    func kickScan(_ folder: MountedFolder) {
        Task { _ = await self.refreshVideos(in: folder) }
    }

    @discardableResult
    func refreshVideos(
        in folder: MountedFolder,
        force: Bool = false) async -> [URL] {
        if let inFlight = scanTasks[folder.id] {
            let result = await inFlight.value
            if !force { return result }
            guard folders.contains(
                where: { $0.id == folder.id })
            else { return [] }
        }
        guard let root = resolved[folder.id] else {
            cachedVideos[folder.id] = nil
            return []
        }
        let generation =
            (scanGenerations[folder.id] ?? 0) + 1
        scanGenerations[folder.id] = generation
        let task = Task { () -> [URL] in
            let result = await Task.detached(
                priority: .userInitiated) {
                Self.scanMediaFiles(root: root)
            }.value
            if self.scanGenerations[folder.id] == generation {
                self.scanTasks[folder.id] = nil
                if self.folders.contains(
                    where: { $0.id == folder.id }),
                   self.resolved[folder.id]?
                    .standardizedFileURL.path
                    == root.standardizedFileURL.path {
                    self.cachedVideos[folder.id] = result
                    return result
                }
            }
            return self.cachedVideos[folder.id] ?? []
        }
        scanTasks[folder.id] = task
        return await task.value
    }

    /// Recursive media enumeration under a
    /// coordinated read (file-provider folders —
    /// iCloud/SMB — vend placeholders that a plain
    /// FileManager walk can miss or stall on).
    /// Runs detached, never on the main thread.
    nonisolated static func scanMediaFiles(
        root: URL) -> [URL] {
        var rootIsDirectory: ObjCBool = false
        if FileManager.default.fileExists(
            atPath: root.path,
            isDirectory: &rootIsDirectory),
           !rootIsDirectory.boolValue {
            return mediaExtensions.contains(
                root.pathExtension.lowercased())
                ? [root] : []
        }
        var out: [URL] = []
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(
            readingItemAt: root,
            options: [.withoutChanges],
            error: &coordinationError
        ) { coordinatedRoot in
            guard let enumerator = FileManager.default
                .enumerator(
                    at: coordinatedRoot,
                    includingPropertiesForKeys: [
                        .fileSizeKey, .isDirectoryKey],
                    options: [.skipsHiddenFiles])
            else { return }
            for case let url as URL in enumerator {
                if mediaExtensions.contains(
                    url.pathExtension.lowercased()) {
                    out.append(url)
                    if out.count >= 3000 { break }
                }
            }
        }
        if let coordinationError {
            AppLog.log(
                "mount scan coordination failed: "
                + coordinationError.localizedDescription,
                category: "files", level: .warning)
        }
        let rootPath = root.standardizedFileURL.path
        return out.sorted {
            relativePath(of: $0, rootPath: rootPath)
                < relativePath(of: $1, rootPath: rootPath)
        }
    }

    func relativePath(
        of url: URL, in folder: MountedFolder) -> String {
        guard let root = resolved[folder.id] else {
            return url.lastPathComponent
        }
        return Self.relativePath(
            of: url,
            rootPath: root.standardizedFileURL.path)
    }

    private nonisolated static func relativePath(
        of url: URL, rootPath: String) -> String {
        let path = url.standardizedFileURL.path
        if path.hasPrefix(rootPath + "/") {
            return String(path.dropFirst(rootPath.count + 1))
        }
        return url.lastPathComponent
    }

    func isAvailable(_ folder: MountedFolder) -> Bool {
        resolved[folder.id] != nil
    }

    // MARK: - Playback scope (history)

    /// True when `url` is the mount root itself or
    /// lives under it (sibling sharing a name prefix
    /// is NOT inside).
    nonisolated static func url(
        _ url: URL, isInside root: URL) -> Bool {
        let path = url.resolvingSymlinksInPath()
            .standardizedFileURL.path
        let rootPath = root.resolvingSymlinksInPath()
            .standardizedFileURL.path
        if path == rootPath { return true }
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        return path.hasPrefix(prefix)
    }

    /// Open the containing mount's scope before
    /// playback from 播放记录 (a bare file URL whose
    /// mount may not have resolved at launch).
    /// No-op for sandbox/network URLs.
    @discardableResult
    func ensureAccess(for url: URL) -> Bool {
        guard url.isFileURL else { return false }
        for folder in folders {
            guard let root = resolved[folder.id],
                  Self.url(url, isInside: root)
            else { continue }
            if scopedIDs.contains(folder.id) { return true }
            if root.startAccessingSecurityScopedResource() {
                scopedIDs.insert(folder.id)
                return true
            }
            if FileManager.default.fileExists(atPath: url.path) {
                return true
            }
        }
        for index in folders.indices
        where resolved[folders[index].id] == nil {
            if reresolve(at: index),
               let root = resolved[folders[index].id],
               Self.url(url, isInside: root) {
                return true
            }
        }
        return false
    }

    // MARK: - Copy detection

    /// Inside this app's Documents/Inbox = a system
    /// copy, not the user's original folder.
    nonisolated static func isSandboxInboxCopy(
        _ url: URL, documents: URL) -> Bool {
        let inbox = documents
            .appendingPathComponent("Inbox", isDirectory: true)
            .standardizedFileURL.path
        let path = url.standardizedFileURL.path
        return path == inbox || path.hasPrefix(inbox + "/")
    }

    /// Picker/system Inbox copy container
    /// (Documents/Inbox or tmp "<bundle-id>-Inbox").
    /// A copy is never a mount.
    nonisolated static func isPickerInboxCopy(
        _ url: URL) -> Bool {
        let components = url.standardizedFileURL.pathComponents
        if components.contains(where: {
            $0.hasSuffix("-Inbox") && $0.contains(".")
        }) { return true }
        for index in components.indices.dropLast()
        where components[index] == "Documents"
            && components[index + 1] == "Inbox" {
            return true
        }
        return false
    }

    // MARK: - Persistence / resolution

    private func load() {
        guard let data = UserDefaults.standard.data(
            forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode(
                [MountedFolder].self, from: data)
        else { return }
        folders = decoded
    }

    private func persist() {
        // Session-only mounts have no relaunch
        // authorization; persisting one would leave
        // a dead 授权失效 row next launch.
        let persisted = folders.filter { $0.bookmark != nil }
        if let data = try? JSONEncoder().encode(persisted) {
            UserDefaults.standard.set(
                data, forKey: Self.defaultsKey)
        }
    }

    nonisolated static func isReadableDirectory(
        _ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return false }
        var readable = false
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(
            readingItemAt: url,
            options: [.withoutChanges],
            error: &coordinationError
        ) { coordinatedURL in
            readable = (try? FileManager.default
                .contentsOfDirectory(
                    at: coordinatedURL,
                    includingPropertiesForKeys: nil)) != nil
        }
        return readable && coordinationError == nil
    }

    /// Folder mount must list; single-file mount
    /// must exist and be a media file.
    nonisolated static func isReadableMount(
        _ url: URL) -> Bool {
        if isReadableDirectory(url) { return true }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else { return false }
        return mediaExtensions.contains(
            url.pathExtension.lowercased())
    }

    @discardableResult
    private func reresolve(at index: Int) -> Bool {
        var stale = false
        guard let bookmark = folders[index].bookmark,
              let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &stale)
        else { return false }
        let scoped = url.startAccessingSecurityScopedResource()
        guard Self.isReadableMount(url) else {
            if scoped { url.stopAccessingSecurityScopedResource() }
            return false
        }
        resolved[folders[index].id] = url
        if scoped { scopedIDs.insert(folders[index].id) }
        if stale {
            for (options, _) in Self.bookmarkMintOrder {
                if let fresh = try? url.bookmarkData(
                    options: options,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil) {
                    folders[index].bookmark = fresh
                    persist()
                    break
                }
            }
        }
        kickScan(folders[index])
        return true
    }

    private func resolveAll() {
        // Purge rows that can never resolve again:
        // session-only rows somehow persisted, and
        // picker-Inbox-copy mounts from old builds.
        let beforeCount = folders.count
        folders.removeAll { folder in
            guard let bookmark = folder.bookmark
            else { return true }
            var stale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &stale) {
                return Self.isPickerInboxCopy(url)
            }
            return folder.name.hasSuffix("-Inbox")
                && folder.name.contains(".")
        }
        if folders.count != beforeCount {
            AppLog.log(
                "mount purge: removed "
                + "\(beforeCount - folders.count) "
                + "dead mount(s)",
                category: "files", level: .warning)
            persist()
        }
        for index in folders.indices {
            _ = reresolve(at: index)
        }
        let unavailable = folders.filter {
            resolved[$0.id] == nil
        }.count
        if !folders.isEmpty {
            AppLog.log(
                "mount resolveAll: \(folders.count) mount(s), "
                + "\(unavailable) unavailable",
                category: "files",
                level: unavailable > 0 ? .warning : .info)
        }
    }

    /// UI-test seed: mount a sandbox folder with one
    /// video so list/remove flows assert without the
    /// Files picker (XCUI cannot drive it reliably).
    func seedMockMount(in downloads: URL) {
        let dir = downloads.appendingPathComponent(
            "uitest-mount", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let video = dir.appendingPathComponent("uitest-mount.mp4")
        if !FileManager.default.fileExists(atPath: video.path) {
            try? Data(repeating: 0, count: 1024).write(to: video)
        }
        if !folders.contains(where: { $0.name == "uitest-mount" }) {
            _ = add(url: dir)
        }
    }
}

/// 拷贝文件夹兜底 — 原地授权被拒（证书签身份
/// 不符等，App 内修不了签名）时保证能播的路：
/// UIDocumentPicker [.folder] asCopy=true，系统
/// 先把整个文件夹拷进 tmp，再把其中媒体文件按
/// 原相对结构移进 Downloads/<文件夹名>/，已下载
/// 文件列表递归扫描即可见可播。明确是拷贝：
/// 占一份空间、原文件夹后续增删不跟随，界面与
/// 日志都写明不是挂载。非媒体文件不搬（留在
/// tmp 由系统清理），避免把整个资料库塞进沙盒。
enum FolderCopyImport {

    struct Result: Equatable {
        var copied: Int
        var skipped: Int
        var bytes: Int64
        var destination: URL
    }

    enum CopyError: LocalizedError, Equatable {
        case noMediaFiles
        case insufficientSpace(
            needed: Int64, available: Int64)

        var errorDescription: String? {
            switch self {
            case .noMediaFiles:
                return "这个文件夹里没有可播放的"
                    + "视频/音频文件，没拷贝。"
            case .insufficientSpace(
                let needed, let available):
                return "空间不够：要拷 "
                    + PBFormat.bytes(needed)
                    + "，可用约 "
                    + PBFormat.bytes(available)
                    + "。先清理空间，或改拷单个视频。"
            }
        }
    }

    /// Downloads 下不重名的目标文件夹：
    /// name、name-1、name-2…（不覆盖已有下载）。
    nonisolated static func uniqueDestinationDirectory(
        name: String, in parent: URL
    ) -> URL {
        let base = name.isEmpty ? "文件夹拷贝" : name
        var candidate = parent.appendingPathComponent(
            base, isDirectory: true)
        var counter = 1
        while FileManager.default.fileExists(
            atPath: candidate.path) {
            candidate = parent.appendingPathComponent(
                "\(base)-\(counter)", isDirectory: true)
            counter += 1
        }
        return candidate
    }

    /// 源文件在目标文件夹内的落点（保留相对
    /// 子目录结构）。不在源根下的文件退回文件名，
    /// 绝不写出目标文件夹外。
    nonisolated static func destinationURL(
        for file: URL, sourceRoot: URL,
        destinationRoot: URL
    ) -> URL {
        let rootPath = sourceRoot
            .standardizedFileURL.path
        let filePath = file.standardizedFileURL.path
        guard filePath.hasPrefix(rootPath + "/")
        else {
            return destinationRoot.appendingPathComponent(
                file.lastPathComponent)
        }
        let relative = String(
            filePath.dropFirst(rootPath.count + 1))
        return destinationRoot.appendingPathComponent(
            relative)
    }

    /// 空间判定：可用未知（取不到）不拦；留
    /// 50MB 余量防拷满系统盘。注意 asCopy 选取
    /// 时系统已先拷一份进 tmp，峰值占用约两倍，
    /// 界面文案已提醒。
    nonisolated static func hasEnoughSpace(
        needed: Int64, available: Int64?
    ) -> Bool {
        guard let available else { return true }
        return available > needed + 50_000_000
    }

    /// 同步执行（调用方放后台队列）：扫描媒体
    /// 文件 → 空间检查 → 逐个移/拷。move=true
    /// 用于 asCopy 选取的 tmp 拷贝（同卷 rename，
    /// 不再占第二份）；失败逐个计 skipped 不中断
    /// 全批。progress 只在百分比档位变化时回调
    /// （done, total, percent），界面据此刷 toast
    /// 不闪烁。
    nonisolated static func copyMediaFiles(
        from source: URL,
        intoDownloads downloads: URL,
        move: Bool,
        progress: @Sendable (Int, Int, Int) -> Void
            = { _, _, _ in }
    ) throws -> Result {
        let files = MountedFolderStore
            .scanMediaFiles(root: source)
        guard !files.isEmpty else {
            throw CopyError.noMediaFiles
        }
        let sizes = files.map {
            Int64((try? $0.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        let totalBytes = sizes.reduce(0, +)
        let available = (try? downloads.resourceValues(
            forKeys: [
                .volumeAvailableCapacityForImportantUsageKey
            ]))?.volumeAvailableCapacityForImportantUsage
        guard hasEnoughSpace(
            needed: totalBytes, available: available)
        else {
            throw CopyError.insufficientSpace(
                needed: totalBytes,
                available: available ?? 0)
        }
        let destination = uniqueDestinationDirectory(
            name: source.lastPathComponent,
            in: downloads)
        let fm = FileManager.default
        var copied = 0
        var skipped = 0
        var bytes: Int64 = 0
        var lastPercent = -1
        for (index, file) in files.enumerated() {
            let target = destinationURL(
                for: file, sourceRoot: source,
                destinationRoot: destination)
            do {
                try fm.createDirectory(
                    at: target.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                if move {
                    do {
                        try fm.moveItem(
                            at: file, to: target)
                    } catch {
                        // 跨卷/权限时退回拷贝+删源，
                        // 仍失败才算 skipped。
                        try fm.copyItem(
                            at: file, to: target)
                        try? fm.removeItem(at: file)
                    }
                } else {
                    try fm.copyItem(at: file, to: target)
                }
                copied += 1
                bytes += sizes[index]
            } catch {
                skipped += 1
                AppLog.log(
                    "copy-folder file failed "
                    + file.lastPathComponent + ": "
                    + error.localizedDescription,
                    category: "files", level: .warning)
            }
            let done = index + 1
            let percent = done * 100 / files.count
            if percent != lastPercent {
                lastPercent = percent
                progress(done, files.count, percent)
            }
        }
        AppLog.log(
            "copy-folder done copied=\(copied) "
            + "skipped=\(skipped) bytes=\(bytes) "
            + "dest=\(destination.lastPathComponent) "
            + "(copy, not a mount)",
            category: "files")
        return Result(
            copied: copied, skipped: skipped,
            bytes: bytes, destination: destination)
    }
}
