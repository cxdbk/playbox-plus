import Foundation

/// v1.8.73: 挂载文件夹播放. The user picks a folder in the
/// Files app (fileImporter, .folder); we keep a security-
/// scoped bookmark so the authorization survives relaunch
/// without copying anything into the sandbox. Videos are
/// listed recursively and played in place — the folder's
/// security scope stays open while mounted (a handful of
/// mounts, balanced on remove) so playback never loses
/// access mid-stream.
struct MountedFolder: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    /// nil = session-only mount: the picker
    /// grant was live and readable but minting
    /// a bookmark failed (re-signed installs
    /// can refuse minimalBookmark). The mount
    /// works until relaunch and is never
    /// persisted (persist() filters it out),
    /// instead of the bookmark failure vetoing
    /// a folder the user just authorized.
    /// Optional decodes old persisted Data
    /// unchanged.
    var bookmark: Data?
}

@MainActor
final class MountedFolderStore: ObservableObject {
    static let shared = MountedFolderStore()

    @Published private(set) var folders: [MountedFolder] = []
    /// Resolved + access-open folder URLs by mount id.
    /// Missing entry = bookmark no longer resolves
    /// (folder moved/deleted/authorization revoked).
    @Published private(set) var resolved: [UUID: URL] = [:]

    private static let defaultsKey = "mountedFolders.v1"
    /// Mount ids whose security scope we actually
    /// opened (startAccessing returned true).
    /// remove() must only stop those: stopping a
    /// scope that was never started (in-sandbox /
    /// picker-copy mounts log scoped=false) is
    /// unbalanced and undefined behaviour.
    private var scopedIDs: Set<UUID> = []

    /// Last completed background scan per mount
    /// (1.8.222, SenPlayer audit): listing used
    /// to recurse the whole mount synchronously
    /// on the main thread on every row render
    /// (count) and every detail appear. Now
    /// scans run detached, results land here,
    /// and the UI only ever reads the cache —
    /// a missing entry means "scan pending",
    /// never "zero videos".
    @Published private(set) var cachedVideos: [UUID: [URL]] = [:]
    /// In-flight scan per mount, so row + detail
    /// + add() coalesce onto one enumeration.
    private var scanTasks: [UUID: Task<[URL], Never>] = [:]
    /// Bumped on remove / superseding scan; a
    /// scan that finishes with a stale
    /// generation must not resurrect cache for
    /// a removed mount.
    private var scanGenerations: [UUID: Int] = [:]

    nonisolated static let mediaExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "avi", "webm", "ts",
        "m2ts", "flv", "wmv", "rmvb", "rm", "mpg", "mpeg",
        "3gp", "vob", "mp3", "m4a", "aac", "flac", "wav",
    ]

    private init() {
        load()
        resolveAll()
    }

    // MARK: - Add / remove

    /// Mount a folder picked via fileImporter. Returns an
    /// error message, or nil on success.
    func add(url: URL) -> String? {
        // 1.8.186 device log: 选视频挂载 picked a
        // video whose parent was
        // com.blmay.playboxplus-Inbox — the picker
        // vended a sandbox/tmp copy, not an in-place
        // grant — and the parent was mounted
        // (scoped=false). That bogus mount points
        // into a copy container the system cleans
        // up; opening it afterwards crashed the app
        // (点打开闪退）. A copy is never a mount:
        // refuse here so every channel (folder pick,
        // video pick parent, file pick) is covered.
        // The video-pick handler copy-imports the
        // file instead and says so.
        if Self.isPickerInboxCopy(url) {
            AppLog.log(
                "mount add refused: picker Inbox copy "
                + url.lastPathComponent
                + " parent="
                + url.deletingLastPathComponent()
                    .lastPathComponent,
                category: "files", level: .warning)
            return "没挂载上：系统只给了拷贝（Inbox），"
                + "没给原地授权，拷贝不算挂载。"
        }
        let scoped = url.startAccessingSecurityScopedResource()
        // Duplicate mount of the same folder: no-op success.
        if resolved.values.contains(where: {
            $0.standardizedFileURL.path
                == url.standardizedFileURL.path
        }) {
            if scoped { url.stopAccessingSecurityScopedResource() }
            return nil
        }
        // The picker URL itself is the authorization
        // the user just granted: if it lists, the
        // mount must succeed now. v1.8.137 gated the
        // mount on a bookmark round-trip resolving to
        // a readable folder; on device that read
        // failed for picker folders outside the
        // sandbox, so tapping 打开 in the picker
        // appeared to do nothing (device report).
        // The bookmark is only for relaunch; it must
        // never veto a live, readable picker grant.
        // Readability veto, narrowed: only an
        // unscoped AND unreadable URL is refused
        // (missing folder / no grant at all).
        // scoped=true means iOS just minted a
        // live grant for this exact folder; a
        // first listing failing anyway (iCloud
        // folder not materialized, provider
        // hiccup) must not throw that grant
        // away — mount it, the background scan
        // and pull-to-refresh re-list under the
        // open scope.
        if !Self.isReadableMount(url) {
            AppLog.log(
                "mount add: picker folder unreadable "
                + "\(url.lastPathComponent) scoped=\(scoped)",
                category: "files", level: .warning)
            if !scoped || !FileManager.default
                .fileExists(atPath: url.path) {
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
                return "挂载失败：选中的文件夹或文件读不到，"
                    + "请换一个文件夹或视频文件再试。"
            }
        }
        // Bookmark is ONLY for relaunch; it must
        // never veto a live grant. The old
        // do/catch returned failure when
        // bookmarkData threw, so on installs
        // where minimalBookmark minting is
        // refused (re-signed / no-team signing
        // is the standing suspect) tapping 打开
        // closed the picker and mounted
        // nothing. Try minimal, then a plain
        // bookmark; if both fail, mount
        // session-only (bookmark=nil, not
        // persisted) and retry minting shortly
        // after, while the scope is open.
        var bookmark: Data?
        var bookmarkError: String?
        do {
            bookmark = try url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil)
        } catch {
            bookmarkError = error.localizedDescription
            bookmark = try? url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil)
            AppLog.log(
                "mount add: minimalBookmark failed ("
                + "\(bookmarkError ?? "?")), plain "
                + "bookmark "
                + (bookmark == nil ? "also failed"
                                   : "ok"),
                category: "files", level: .warning)
        }
        let folder = MountedFolder(
            id: UUID(),
            name: url.lastPathComponent.isEmpty
                ? "文件夹" : url.lastPathComponent,
            bookmark: bookmark)
        folders.append(folder)
        // Prefer the bookmark-resolved URL (its
        // scope is the one that survives relaunch
        // semantics); fall back to the picker URL
        // with its scope kept open when resolution
        // does not read back — listing/playback
        // this session must work either way, and
        // resolveAll retries the bookmark at next
        // launch.
        var liveURL = url
        var liveScoped = scoped
        var stale = false
        if let bookmark,
           let resolvedURL = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withoutUI],
            relativeTo: nil,
            bookmarkDataIsStale: &stale) {
            let resolvedScoped = resolvedURL
                .startAccessingSecurityScopedResource()
            if Self.isReadableMount(resolvedURL) {
                liveURL = resolvedURL
                liveScoped = resolvedScoped
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
            } else {
                if resolvedScoped {
                    resolvedURL
                        .stopAccessingSecurityScopedResource()
                }
                AppLog.log(
                    "mount add: bookmark round-trip "
                    + "unreadable, keeping picker URL",
                    category: "files")
            }
        }
        if liveScoped { scopedIDs.insert(folder.id) }
        resolved[folder.id] = liveURL
        persist()
        AppLog.log(
            "mount add ok: \(folder.name) "
            + "scoped=\(scoped) "
            + "sessionOnly=\(bookmark == nil)",
            category: "files")
        kickScan(folder)
        if bookmark == nil {
            retryBookmarkMint(for: folder.id)
        }
        return nil
    }

    /// Session-only mount: one delayed retry
    /// to mint the relaunch bookmark while
    /// the grant scope is still open (the
    /// refusal can be transient while the
    /// picker dismissal settles). Success
    /// upgrades the row to a persisted mount
    /// in place; failure just stays
    /// session-only, already mounted.
    private func retryBookmarkMint(for id: UUID) {
        Task { [weak self] in
            try? await Task.sleep(
                nanoseconds: 2_000_000_000)
            guard let self,
                  let index = self.folders.firstIndex(
                      where: { $0.id == id }),
                  self.folders[index].bookmark == nil,
                  let url = self.resolved[id]
            else { return }
            let minted = (try? url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil))
                ?? (try? url.bookmarkData(
                    options: [],
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil))
            guard let minted else {
                AppLog.log(
                    "mount bookmark retry still "
                    + "refused, staying session-only: "
                    + self.folders[index].name,
                    category: "files", level: .warning)
                return
            }
            self.folders[index].bookmark = minted
            self.persist()
            AppLog.log(
                "mount bookmark retry ok, now "
                + "persisted: "
                + self.folders[index].name,
                category: "files")
        }
    }

    /// Mount from a bookmark minted while an
    /// in-place grant was live (drag/paste item
    /// provider handler). Resolving the bookmark
    /// is the real test: if it does not resolve to
    /// a readable folder/file, nothing is mounted
    /// and no dead row is persisted.
    func add(bookmarkData: Data, name: String) -> String? {
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withoutUI],
            relativeTo: nil,
            bookmarkDataIsStale: &stale)
        else {
            AppLog.log(
                "mount add by bookmark: resolve failed "
                + name,
                category: "files", level: .warning)
            return "挂载失败：「\(name)」的原地授权解析不了，"
                + "请换一种方式再试（文件 App 长按文件夹用 PlayBox+ 打开）。"
        }
        if Self.isPickerInboxCopy(url) {
            AppLog.log(
                "mount add by bookmark refused: "
                + "picker Inbox copy " + name,
                category: "files", level: .warning)
            return "没挂载上：「\(name)」是系统拷贝，"
                + "不是原地授权，拷贝不算挂载。"
        }
        let scoped = url.startAccessingSecurityScopedResource()
        if resolved.values.contains(where: {
            $0.standardizedFileURL.path
                == url.standardizedFileURL.path
        }) {
            if scoped { url.stopAccessingSecurityScopedResource() }
            return nil
        }
        guard Self.isReadableMount(url) else {
            AppLog.log(
                "mount add by bookmark: unreadable "
                + "\(url.lastPathComponent) scoped=\(scoped)",
                category: "files", level: .warning)
            if scoped { url.stopAccessingSecurityScopedResource() }
            return "挂载失败：「\(name)」读不到，"
                + "系统没给原地授权，请换一种方式再试。"
        }
        var bookmark = bookmarkData
        if stale,
           let fresh = try? url.bookmarkData(
               options: .minimalBookmark,
               includingResourceValuesForKeys: nil,
               relativeTo: nil) {
            bookmark = fresh
        }
        let folder = MountedFolder(
            id: UUID(),
            name: name.isEmpty
                ? url.lastPathComponent : name,
            bookmark: bookmark)
        folders.append(folder)
        resolved[folder.id] = url
        if scoped { scopedIDs.insert(folder.id) }
        persist()
        AppLog.log(
            "mount add by bookmark ok: \(folder.name) "
            + "scoped=\(scoped)",
            category: "files")
        kickScan(folder)
        return nil
    }

    /// True when the URL is inside this app's
    /// Documents/Inbox — i.e. a copy the system
    /// dropped in the sandbox, not the user's
    /// original folder. Mounting it would dress a
    /// copy up as an in-place mount, so callers
    /// refuse it.
    nonisolated static func isSandboxInboxCopy(
        _ url: URL, documents: URL) -> Bool {
        let inbox = documents
            .appendingPathComponent(
                "Inbox", isDirectory: true)
            .standardizedFileURL.path
        let path = url.standardizedFileURL.path
        return path == inbox
            || path.hasPrefix(inbox + "/")
    }

    /// True when the URL lives in a picker/system
    /// Inbox copy container: Documents/Inbox, or
    /// the tmp "<bundle-id>-Inbox" folder the
    /// document picker copies into when it cannot
    /// vend an in-place grant (1.8.186 log parent=
    /// com.blmay.playboxplus-Inbox). Such a URL is
    /// a copy the system may clean up at any time;
    /// mounting it (or its parent) leaves a row
    /// that crashes / dead-ends when opened.
    nonisolated static func isPickerInboxCopy(
        _ url: URL) -> Bool {
        let components = url.standardizedFileURL
            .pathComponents
        // tmp "<bundle-id>-Inbox" copy container.
        if components.contains(where: {
            $0.hasSuffix("-Inbox") && $0.contains(".")
        }) { return true }
        // Documents/Inbox copy drop. A bare
        // "Inbox" component anywhere used to
        // veto legit user folders named Inbox
        // (or nested under one) that the picker
        // had genuinely granted; only the
        // Documents/Inbox shape is a copy box.
        for index in components.indices.dropLast()
        where components[index] == "Documents"
            && components[index + 1] == "Inbox" {
            return true
        }
        return false
    }

    /// Remove a mount. Only the authorization record goes;
    /// the folder and its files are untouched.
    func remove(_ folder: MountedFolder) {
        // Invalidate any in-flight scan first:
        // its result must not resurrect a cache
        // entry (or a count) for a removed mount.
        scanGenerations[folder.id] =
            (scanGenerations[folder.id] ?? 0) + 1
        scanTasks[folder.id]?.cancel()
        scanTasks[folder.id] = nil
        cachedVideos[folder.id] = nil
        // Only stop a scope we actually opened;
        // scoped=false mounts (in-sandbox) never
        // started one.
        if scopedIDs.remove(folder.id) != nil,
           let url = resolved[folder.id] {
            url.stopAccessingSecurityScopedResource()
        }
        resolved[folder.id] = nil
        folders.removeAll { $0.id == folder.id }
        persist()
    }

    // MARK: - Listing

    /// Cached media list for a mount, from the
    /// last completed background scan. NEVER
    /// enumerates: safe to call from a view
    /// body (row count, detail list). Empty
    /// when no scan has landed yet or the
    /// mount is unavailable — use
    /// cachedVideoCount to tell "pending"
    /// (nil) from "scanned, none" (0).
    func videos(in folder: MountedFolder) -> [URL] {
        cachedVideos[folder.id] ?? []
    }

    /// Cached count, nil while the first scan
    /// is still pending (row shows 正在统计
    /// instead of a wrong 0).
    func cachedVideoCount(
        in folder: MountedFolder) -> Int? {
        cachedVideos[folder.id]?.count
    }

    /// Fire-and-forget background scan (add /
    /// launch / re-resolve). Coalesces with
    /// any scan already in flight.
    func kickScan(_ folder: MountedFolder) {
        Task { _ = await self.refreshVideos(in: folder) }
    }

    /// Scan a mount off the main thread and
    /// publish the result into the cache.
    /// Concurrent callers coalesce onto the
    /// in-flight scan; force=true (pull to
    /// refresh) waits for it, then rescans so
    /// the result is never older than the
    /// gesture. The mount's security scope
    /// stays open in the store while mounted,
    /// so the detached enumeration runs under
    /// the same grant; if the mount is removed
    /// mid-scan the generation guard drops
    /// the result instead of resurrecting it.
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
            // Back on the main actor (inherited):
            // cache lands before any awaiter
            // resumes, so coalesced callers never
            // read a stale empty cache.
            if self.scanGenerations[folder.id]
                == generation {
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

    /// The recursive enumeration itself, pure
    /// file-system work with no store state:
    /// runs detached, never on the main
    /// thread. All media under the root,
    /// sorted by relative path, capped at
    /// 3000 like the old synchronous listing.
    nonisolated static func scanMediaFiles(
        root: URL) -> [URL] {
        // Single-file mount: the mount itself
        // is the video.
        var rootIsDirectory: ObjCBool = false
        if FileManager.default.fileExists(
            atPath: root.path,
            isDirectory: &rootIsDirectory),
           !rootIsDirectory.boolValue {
            return mediaExtensions.contains(
                root.pathExtension.lowercased())
                ? [root] : []
        }
        guard let enumerator = FileManager.default
            .enumerator(
                at: root,
                includingPropertiesForKeys: [
                    .fileSizeKey, .isDirectoryKey],
                options: [.skipsHiddenFiles])
        else { return [] }
        var out: [URL] = []
        for case let url as URL in enumerator {
            if mediaExtensions.contains(
                url.pathExtension.lowercased()) {
                out.append(url)
                if out.count >= 3000 { break }
            }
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
            return String(
                path.dropFirst(rootPath.count + 1))
        }
        return url.lastPathComponent
    }

    func isAvailable(_ folder: MountedFolder) -> Bool {
        resolved[folder.id] != nil
    }

    // MARK: - Playback scope (history)

    /// True when `url` is the mount root
    /// itself (single-file mount) or lives
    /// under it. Pure path check, so the
    /// boundary rule (sibling folder whose
    /// name merely shares a prefix is NOT
    /// inside) is unit-testable.
    nonisolated static func url(
        _ url: URL, isInside root: URL) -> Bool {
        // Symlink-resolved both sides: a history
        // URL may carry /var/... while the
        // bookmark-resolved root is
        // /private/var/... for the same folder.
        let path = url.resolvingSymlinksInPath()
            .standardizedFileURL.path
        let rootPath = root.resolvingSymlinksInPath()
            .standardizedFileURL.path
        if path == rootPath { return true }
        let prefix = rootPath == "/"
            ? "/" : rootPath + "/"
        return path.hasPrefix(prefix)
    }

    /// Make sure the security scope covering
    /// `url` is open before playback
    /// (1.8.222): history rows replay a bare
    /// file URL, and if the containing
    /// mount's bookmark failed to resolve at
    /// launch — or its scope call returned
    /// false then — the file is unreadable
    /// even though the mount list plays it
    /// fine. Resolved mounts get their scope
    /// (re)opened; unresolved mounts get one
    /// fresh bookmark resolution attempt.
    /// Returns true when a mount covers the
    /// URL and it is readable under an open
    /// scope (or needs none, in-sandbox).
    /// False for network / sandbox-download
    /// URLs no mount covers — playback
    /// proceeds exactly as before.
    @discardableResult
    func ensureAccess(for url: URL) -> Bool {
        guard url.isFileURL else { return false }
        for folder in folders {
            guard let root = resolved[folder.id],
                  Self.url(url, isInside: root)
            else { continue }
            if scopedIDs.contains(folder.id) {
                return true
            }
            if root.startAccessingSecurityScopedResource() {
                scopedIDs.insert(folder.id)
                AppLog.log(
                    "mount ensureAccess: scope opened "
                    + "for " + folder.name,
                    category: "files")
                return true
            }
            // In-sandbox mount: no scope exists
            // to open; readable means covered.
            // Not readable: keep looking, a
            // nested mount may still cover it.
            if FileManager.default.fileExists(
                atPath: url.path) {
                return true
            }
        }
        // No resolved mount covers it: a mount
        // that failed resolution at launch may
        // resolve now (folder back, grant
        // restored). Retry those bookmarks
        // once per playback attempt.
        for index in folders.indices
        where resolved[folders[index].id] == nil {
            if reresolve(at: index),
               let root = resolved[folders[index].id],
               Self.url(url, isInside: root) {
                AppLog.log(
                    "mount ensureAccess: re-resolved "
                    + folders[index].name
                    + " for history playback",
                    category: "files")
                return true
            }
        }
        return false
    }

    /// One fresh bookmark resolution for a
    /// mount that is currently unavailable
    /// (same readability bar as resolveAll).
    /// On success the mount becomes available
    /// again and its scan is kicked.
    @discardableResult
    private func reresolve(at index: Int) -> Bool {
        var stale = false
        guard let bookmark = folders[index].bookmark,
              let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withoutUI],
            relativeTo: nil,
            bookmarkDataIsStale: &stale)
        else { return false }
        let scoped = url
            .startAccessingSecurityScopedResource()
        guard Self.isReadableMount(url) else {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
            return false
        }
        resolved[folders[index].id] = url
        if scoped {
            scopedIDs.insert(folders[index].id)
        }
        if stale,
           let fresh = try? url.bookmarkData(
               options: .minimalBookmark,
               includingResourceValuesForKeys: nil,
               relativeTo: nil) {
            folders[index].bookmark = fresh
            persist()
        }
        kickScan(folders[index])
        return true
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
        // Session-only mounts (bookmark=nil)
        // have no relaunch authorization to
        // restore; persisting them would leave
        // a dead 授权失效 row next launch.
        let persisted = folders.filter {
            $0.bookmark != nil
        }
        if let data = try? JSONEncoder()
            .encode(persisted) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    /// Resolve every bookmark at launch and open its scope.
    /// Stale bookmarks are refreshed in place; unresolvable
    /// ones stay listed as unavailable so the user can
    /// remove / re-mount instead of silently losing the row.
    /// A resolved bookmark only counts as available
    /// when the folder can actually be listed.
    /// startAccessing returning false is normal for
    /// in-sandbox folders, so readability — not the
    /// scope call — is the availability test.
    static func isReadableDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return false }
        return (try? FileManager.default
            .contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil)) != nil
    }

    /// Folder mount must list; single-file mount must
    /// exist and be a media file.
    static func isReadableMount(_ url: URL) -> Bool {
        if isReadableDirectory(url) { return true }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else { return false }
        return mediaExtensions.contains(
            url.pathExtension.lowercased())
    }

    private func resolveAll() {
        var refreshed = false
        // Purge bogus mounts persisted by older
        // builds that mounted a picker Inbox copy
        // (1.8.186: parent com.blmay.playboxplus-
        // Inbox, scoped=false; opening the row
        // crashed). The copy container is gone or
        // going; keeping the row only re-offers the
        // crash. Files themselves are untouched.
        let beforeCount = folders.count
        folders.removeAll { folder in
            // Session-only row that somehow got
            // persisted: its grant died with the
            // last process, nothing to restore.
            guard let bookmark = folder.bookmark
            else { return true }
            var stale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withoutUI],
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
                + "picker Inbox copy mount(s)",
                category: "files", level: .warning)
            refreshed = true
        }
        for index in folders.indices {
            var stale = false
            guard let bookmark = folders[index].bookmark,
                  let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &stale)
            else { continue }
            let scoped = url
                .startAccessingSecurityScopedResource()
            guard Self.isReadableMount(url) else {
                // Bookmark resolves but the folder is
                // gone/unreadable: leave the row listed
                // as unavailable （授权失效） instead of
                // available-but-empty.
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
                continue
            }
            resolved[folders[index].id] = url
            if scoped {
                scopedIDs.insert(folders[index].id)
            }
            if stale,
               let fresh = try? url.bookmarkData(
                   options: .minimalBookmark,
                   includingResourceValuesForKeys: nil,
                   relativeTo: nil) {
                folders[index].bookmark = fresh
                refreshed = true
            }
        }
        if refreshed { persist() }
        // Warm the listing cache in the
        // background so row counts are ready
        // without ever recursing on the main
        // thread (1.8.222).
        for folder in folders
        where resolved[folder.id] != nil {
            kickScan(folder)
        }
    }

    /// UI-test seed: mount a sandbox folder with one video
    /// so mount/list/remove flows assert without the Files
    /// picker (which XCUI cannot drive reliably).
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
