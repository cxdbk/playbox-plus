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
    var bookmark: Data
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

    static let mediaExtensions: Set<String> = [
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
        guard Self.isReadableMount(url) else {
            AppLog.log(
                "mount add: picker folder unreadable "
                + "\(url.lastPathComponent) scoped=\(scoped)",
                category: "files", level: .warning)
            if scoped { url.stopAccessingSecurityScopedResource() }
            return "挂载失败：选中的文件夹或文件读不到，"
                + "请换一个文件夹或视频文件再试。"
        }
        do {
            let bookmark = try url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil)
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
            if let resolvedURL = try? URL(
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
            _ = liveScoped
            resolved[folder.id] = liveURL
            persist()
            AppLog.log(
                "mount add ok: \(folder.name) "
                + "scoped=\(scoped) videos="
                + "\(videos(in: folder).count)",
                category: "files")
            return nil
        } catch {
            AppLog.log(
                "mount add failed: "
                + error.localizedDescription,
                category: "files")
            if scoped { url.stopAccessingSecurityScopedResource() }
            return "挂载失败：\(error.localizedDescription)"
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
        persist()
        AppLog.log(
            "mount add by bookmark ok: \(folder.name) "
            + "scoped=\(scoped) videos="
            + "\(videos(in: folder).count)",
            category: "files")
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

    /// Remove a mount. Only the authorization record goes;
    /// the folder and its files are untouched.
    func remove(_ folder: MountedFolder) {
        if let url = resolved[folder.id] {
            url.stopAccessingSecurityScopedResource()
        }
        resolved[folder.id] = nil
        folders.removeAll { $0.id == folder.id }
        persist()
    }

    // MARK: - Listing

    /// All media files under a mount, recursive, sorted by
    /// relative path. Empty when the mount is unavailable.
    func videos(in folder: MountedFolder) -> [URL] {
        guard let root = resolved[folder.id] else { return [] }
        // Single-file mount: the mount itself is the video.
        var rootIsDirectory: ObjCBool = false
        if FileManager.default.fileExists(
            atPath: root.path, isDirectory: &rootIsDirectory),
           !rootIsDirectory.boolValue {
            return Self.mediaExtensions.contains(
                root.pathExtension.lowercased()) ? [root] : []
        }
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var out: [URL] = []
        for case let url as URL in enumerator {
            if Self.mediaExtensions.contains(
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

    func relativePath(of url: URL, in folder: MountedFolder) -> String {
        guard let root = resolved[folder.id] else {
            return url.lastPathComponent
        }
        return relativePath(
            of: url, rootPath: root.standardizedFileURL.path)
    }

    private func relativePath(of url: URL, rootPath: String) -> String {
        let path = url.standardizedFileURL.path
        if path.hasPrefix(rootPath + "/") {
            return String(path.dropFirst(rootPath.count + 1))
        }
        return url.lastPathComponent
    }

    func isAvailable(_ folder: MountedFolder) -> Bool {
        resolved[folder.id] != nil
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
        if let data = try? JSONEncoder().encode(folders) {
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
        for index in folders.indices {
            var stale = false
            guard let url = try? URL(
                resolvingBookmarkData: folders[index].bookmark,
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
