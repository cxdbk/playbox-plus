import Foundation

enum TaskKind: String, Codable, CaseIterable {
    case magnet
    case torrentFile
    case ed2k
    /// Plain http(s) link: cloud offline download only (no local engine).
    case http

    var label: String {
        switch self {
        case .magnet: return "磁力"
        case .torrentFile: return "种子文件"
        case .ed2k: return "ed2k"
        case .http: return "HTTP"
        }
    }
}

enum TaskStatus: String, Codable {
    /// Parsed and stored, but no download engine is linked yet.
    case waitingEngine
    case queued
    case downloading
    case paused
    case completed
    case failed

    var label: String {
        switch self {
        case .waitingEngine: return "等待下载引擎"
        case .queued: return "排队中"
        case .downloading: return "下载中"
        case .paused: return "已暂停"
        case .completed: return "已完成"
        case .failed: return "失败"
        }
    }
}

struct TaskFile: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    /// Index inside the torrent (nil for tasks created before streaming
    /// support; falls back to list position).
    var index: Int?
    var path: String
    var length: Int64
    var downloadedBytes: Int64 = 0
    /// Relative path inside the app Documents directory once downloaded.
    var localRelativePath: String?

    var isMedia: Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["mp4", "m4v", "mov", "mkv", "avi", "rmvb", "rm", "flv", "wmv", "ts", "m2ts", "webm", "mpg", "mpeg", "vob", "asf", "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus"].contains(ext)
    }

    /// AVPlayer can play these containers natively; MKV/AVI need VLCKit.
    var isAVPlayerPlayable: Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["mp4", "m4v", "mov", "mp3", "m4a", "aac", "wav"].contains(ext)
    }
}

struct DownloadTask: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var kind: TaskKind
    var title: String
    /// Original link text the user pasted (magnet / ed2k), or the .torrent
    /// file name for torrent-file tasks.
    var source: String
    var infoHash: String?
    var totalSize: Int64?
    var trackers: [String] = []
    var files: [TaskFile] = []
    var status: TaskStatus = .queued
    /// 0...1, only meaningful once an engine reports progress.
    var progress: Double = 0
    var addedAt: Date = Date()
    var lastError: String?
    /// Torrent file indexes the user chose to download; nil = all files.
    var selectedFileIndexes: [Int]?
    // Cloud offline-download association (v1.1). All optional so task
    // records written by v1 still decode. These are association ids
    // only; credentials live in the Keychain, never here.
    var cloudProviderRaw: String?
    var cloudTaskID: String?
    var cloudResultFileID: String?
    var cloudResultIsDir: Bool?
    var cloudStatusText: String?

    /// nil = local on-device download.
    var cloudProvider: CloudProvider? {
        cloudProviderRaw.flatMap(CloudProvider.init(rawValue:))
    }

    var isCloudTask: Bool { cloudProvider != nil }

    /// Badge shown in the task list: 光鸭 / 115 / 本地.
    var sourceBadge: String { cloudProvider?.label ?? "本地" }

    var formattedSize: String {
        guard let totalSize else { return "大小未知" }
        return ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file)
    }
}

extension DownloadTask {
    static func from(magnet: MagnetLink, raw: String) -> DownloadTask {
        DownloadTask(
            kind: .magnet,
            title: magnet.displayName ?? magnet.primaryInfoHash ?? "未命名磁力任务",
            source: raw,
            infoHash: magnet.primaryInfoHash,
            totalSize: magnet.exactLength,
            trackers: magnet.trackers,
            files: []
        )
    }

    static func from(ed2k: Ed2kLink, raw: String) -> DownloadTask {
        var files: [TaskFile] = []
        if let name = ed2k.fileName, let size = ed2k.fileSize {
            files = [TaskFile(index: 0, path: name, length: size)]
        }
        return DownloadTask(
            kind: .ed2k,
            title: ed2k.fileName ?? "未命名 ed2k 任务",
            source: raw,
            infoHash: ed2k.fileHash,
            totalSize: ed2k.fileSize,
            trackers: [],
            files: files
        )
    }

    static func from(torrent: TorrentMetainfo, fileName: String) -> DownloadTask {
        DownloadTask(
            kind: .torrentFile,
            title: torrent.name,
            source: fileName,
            infoHash: torrent.infoHashV1,
            totalSize: torrent.totalLength,
            trackers: torrent.trackers,
            files: torrent.files.enumerated().map { TaskFile(index: $0.offset, path: $0.element.path, length: $0.element.length) }
        )
    }
}

extension DownloadTask {
    static func from(httpLink raw: String) -> DownloadTask {
        let name = URL(string: raw)?.lastPathComponent
        return DownloadTask(
            kind: .http,
            title: (name?.isEmpty == false ? name! : raw),
            source: raw
        )
    }
}
