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
            // Keep the scope we just opened: it is the same
            // authorization the bookmark encodes, and listing
            // / playback need it open.
            resolved[folder.id] = url
            persist()
            return nil
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            return "挂载失败：\(error.localizedDescription)"
        }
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
            _ = url.startAccessingSecurityScopedResource()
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
