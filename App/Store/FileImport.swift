import Foundation
import UIKit
import UniformTypeIdentifiers

/// 文件导入/分享导入统一入口（同步 Audio Edit build 5
/// 真机验证过的做法）：
/// 1. 选取用 UIKit UIDocumentPickerViewController
///    (asCopy: true)，不用 SwiftUI fileImporter——后者
///    挂在 keep-alive tab 栈里呈现/回调会被吞，表现为
///    选完文件点打开没反应、失败也不提示。
/// 2. 外部打开三路接住：AppDelegate open URL +
///    SwiftUI onOpenURL 双路（5 秒去重），再加
///    Documents/Inbox 扫描兜底（v1.8.161 起
///    LSSupportsOpeningDocumentsInPlace=true——挂载
///    文件夹的原地授权需要它；分享文件改为原地
///    URL 回调，FileImportReader 带安全作用域读取，
///    Inbox 扫描保留作旧拷贝兜底）。
/// 3. 每一步写 AppLog（category "import"，我的页日志
///    可导出），失败给用户可见提示写明原因，不静默。

enum FileImportKind: Equatable {
    case torrent
    case sourceConfig
    case media
    case other

    static func classify(_ url: URL) -> FileImportKind {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "torrent":
            return .torrent
        case "json", "txt":
            return .sourceConfig
        default:
            // Video/audio opened from the Files app
            // (declared document types, in-place):
            // mount in place, never read into memory
            // through the 10MB torrent/config reader.
            return MountedFolderStore.mediaExtensions
                .contains(ext) ? .media : .other
        }
    }

    /// Inbox 扫描只收声明过的文档类型，避免把无关
    /// 文件当种子塞进解析页。
    static let inboxExtensions: Set<String> = [
        "torrent", "json", "txt",
    ]
}

/// onOpenURL 与 AppDelegate 可能重复回调同一 URL；
/// magnet/ed2k 按完整串、文件按路径去重，窗口 5 秒。
struct FileImportDeduper {
    private var lastKey: String?
    private var lastAt: Date?
    let window: TimeInterval

    init(window: TimeInterval = 5) {
        self.window = window
    }

    mutating func shouldHandle(key: String,
                               now: Date = Date()) -> Bool {
        if lastKey == key, let lastAt,
           now.timeIntervalSince(lastAt) < window {
            return false
        }
        lastKey = key
        lastAt = now
        return true
    }
}

enum FileImportInbox {
    /// Documents/Inbox 里待导入的文件（按文件名排序，
    /// 只收 torrent/json/txt，跳过隐藏文件）。
    static func pendingFiles(documents: URL) -> [URL] {
        let inbox = documents.appendingPathComponent(
            "Inbox", isDirectory: true)
        let urls = (try? FileManager.default
            .contentsOfDirectory(
                at: inbox,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles])) ?? []
        return urls
            .filter {
                FileImportKind.inboxExtensions.contains(
                    $0.pathExtension.lowercased())
            }
            .sorted {
                $0.lastPathComponent
                    < $1.lastPathComponent
            }
    }
}

enum FileImportError: LocalizedError {
    case empty
    case tooLarge(Int)
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .empty:
            return "文件是空的（0 字节）"
        case .tooLarge(let size):
            return "文件太大（\(size / 1024 / 1024)MB，"
                + "上限 10MB），不像种子/配置文件"
        case .unreadable(let reason):
            return "读不到文件内容：\(reason)"
        }
    }
}

enum FileImportReader {
    static let maxBytes = 10 * 1024 * 1024

    /// 安全作用域 + 大小上限读入内存。asCopy 选取和
    /// Inbox 拷贝都在沙盒内，作用域可有可无；in-place
    /// 旧路径/外部文件靠它授权。
    static func readData(at url: URL) throws -> Data {
        let scoped = url
            .startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let size = (try? url.resourceValues(
            forKeys: [.fileSizeKey]))?.fileSize ?? 0
        if size == 0 { throw FileImportError.empty }
        if size > maxBytes {
            throw FileImportError.tooLarge(size)
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw FileImportError.unreadable(
                error.localizedDescription)
        }
    }
}

/// 外部打开（分享/用 PlayBox+ 打开/magnet 链接）的
/// 统一处理。App 启动时把 TaskStore 绑进来；AppDelegate
/// 冷启动先于界面时，pending 先存着，绑定后补发。
@MainActor
final class FileImportCoordinator: ObservableObject {
    static let shared = FileImportCoordinator()

    private weak var taskStore: TaskStore?
    private var deduper = FileImportDeduper()
    /// store 还没绑时收到的外部打开，绑定后重放。
    private var queued: [(url: URL, source: String)] = []

    func bind(_ store: TaskStore) {
        taskStore = store
        let pending = queued
        queued = []
        for item in pending {
            handleIncoming(item.url, source: item.source)
        }
        importInboxIfNeeded()
    }

    /// magnet:/ed2k:// 走链接解析，file:// 走文件导入，
    /// 两条互不吞。source 记日志区分回调来源。
    func handleIncoming(_ url: URL, source: String) {
        AppLog.log(
            "import incoming[\(source)]: "
            + "\(url.scheme ?? "?") "
            + url.lastPathComponent,
            category: "import")
        guard let store = taskStore else {
            queued.append((url, source))
            AppLog.log(
                "import queued (store not bound yet)",
                category: "import")
            return
        }
        let key = url.isFileURL
            ? "file:" + url.path
            : "url:" + url.absoluteString
        guard deduper.shouldHandle(key: key) else {
            AppLog.log(
                "import duplicate callback ignored",
                category: "import")
            return
        }
        guard url.isFileURL else {
            store.pendingParseText = url.absoluteString
            store.requestedTab = 0
            return
        }
        // Folder URL delivered in place (share /
        // open-with): mount it, never feed it to
        // the file reader. No public.folder
        // document type is declared (1.8.236,
        // SenPlayer/rPlayer shape — the picker
        // channel in FolderMountView is the mount
        // entry); this branch only handles a
        // folder URL that arrives anyway.
        // A folder the system copied into
        // Documents/Inbox is a sandbox copy, not a
        // mount — refuse it instead of dressing the
        // copy up as the original.
        let scoped = url
            .startAccessingSecurityScopedResource()
        let isDirectory = (try? url.resourceValues(
            forKeys: [.isDirectoryKey]))?
            .isDirectory == true
        if isDirectory {
            defer {
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            AppLog.log(
                "import folder in-place[\(source)]: "
                + "\(url.lastPathComponent) "
                + "scoped=\(scoped)",
                category: "import")
            if let documents = FileManager.default.urls(
                for: .documentDirectory,
                in: .userDomainMask).first,
               MountedFolderStore.isSandboxInboxCopy(
                   url, documents: documents) {
                AppLog.log(
                    "import folder refused: sandbox "
                    + "Inbox copy, not an in-place mount",
                    category: "import", level: .warning)
                store.pendingImportMessage =
                    "收到的是系统拷贝进沙盒的文件夹，不是原地挂载，已拒绝（不冒充挂载）。"
                    + "原地打开请在文件 App 长按视频/文件夹用 PlayBox+ 打开"
                    + "（同为原地授权，可能同样被系统拒绝）；"
                    + "要稳妥就拷贝导入：把视频拷进 PlayBox+ 的 Downloads 文件夹，"
                    + "在「已下载文件」播放（占空间，不是挂载）。"
                // Toast is consumed on 首页 (ParseView);
                // landing on 任务 (tab 2) left the
                // message unseen until 首页 was visited.
                store.requestedTab = 0
                return
            }
            if let error = MountedFolderStore.shared
                .add(url: url) {
                store.pendingImportMessage = error
            } else {
                store.pendingImportMessage =
                    "已挂载文件夹「\(url.lastPathComponent)」，"
                    + "在首页已下载/挂载区点开播放"
            }
            store.requestedTab = 0
            return
        }
        if scoped {
            url.stopAccessingSecurityScopedResource()
        }
        if FileImportKind.classify(url) == .media {
            // A media file the system copied into
            // Documents/Inbox (in-place open refused
            // for this signing identity, so iOS fell
            // back to a sandbox copy) is NOT a mount:
            // mounting it would dress a copy up as
            // in-place access. Treat it as what it
            // is — copy-import: move it into
            // Downloads so it plays from 已下载文件，
            // and say so (extra space, not a mount).
            if let documents = FileManager.default.urls(
                for: .documentDirectory,
                in: .userDomainMask).first,
               MountedFolderStore.isSandboxInboxCopy(
                   url, documents: documents) {
                store.ensureDownloadsDirectory()
                let destination = Self.uniqueDestination(
                    for: url.lastPathComponent,
                    in: store.downloadsDirectory)
                do {
                    try FileManager.default.moveItem(
                        at: url, to: destination)
                    AppLog.log(
                        "import media copy-import[\(source)]: "
                        + destination.lastPathComponent
                        + " (Inbox copy, not a mount)",
                        category: "import")
                    store.pendingImportMessage =
                        "系统没给原地授权，已改为拷贝导入「\(destination.lastPathComponent)」"
                        + "到「已下载文件」（占一份空间，不是挂载）"
                } catch {
                    AppLog.log(
                        "import media copy-import failed: "
                        + error.localizedDescription,
                        category: "import", level: .warning)
                    store.pendingImportMessage =
                        "拷贝导入「\(url.lastPathComponent)」失败："
                        + error.localizedDescription
                }
                store.requestedTab = 0
                return
            }
            // In-place media open: keep the security
            // scope via a single-file mount so it
            // plays from 首页's mounted section
            // and survives relaunch via bookmark.
            if let error = MountedFolderStore.shared
                .add(url: url) {
                store.pendingImportMessage = error
            } else {
                store.pendingImportMessage =
                    "已挂载「\(url.lastPathComponent)」，"
                    + "在首页已下载/挂载区点开播放"
            }
            store.requestedTab = 0
            return
        }
        importFile(at: url, source: source,
                   deleteAfter: false)
    }

    /// Copy-import destination that never overwrites
    /// an existing download: name.ext, name-1.ext, …
    nonisolated static func uniqueDestination(
        for fileName: String, in directory: URL) -> URL {
        let fm = FileManager.default
        let ext = (fileName as NSString).pathExtension
        let base = ext.isEmpty
            ? fileName
            : String(fileName.dropLast(ext.count + 1))
        var candidate = directory
            .appendingPathComponent(fileName)
        var counter = 1
        while fm.fileExists(atPath: candidate.path) {
            let name = ext.isEmpty
                ? "\(base)-\(counter)"
                : "\(base)-\(counter).\(ext)"
            candidate = directory
                .appendingPathComponent(name)
            counter += 1
        }
        return candidate
    }

    /// 启动/回前台扫 Inbox 兜底：处理完删系统拷贝，
    /// 避免每次回前台重复导入。
    func importInboxIfNeeded() {
        guard taskStore != nil else { return }
        guard let documents = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask).first else { return }
        let urls = FileImportInbox.pendingFiles(
            documents: documents)
        guard !urls.isEmpty else { return }
        AppLog.log(
            "import inbox: \(urls.count) file(s) "
            + urls.map(\.lastPathComponent)
                .joined(separator: ","),
            category: "import")
        for url in urls {
            // Inbox 文件可能与 openURL 回调同一路径，
            // 去重窗口内跳过时也要删拷贝防重复扫。
            let key = "file:" + url.path
            if deduper.shouldHandle(key: key) {
                importFile(at: url, source: "Inbox",
                           deleteAfter: true)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func importFile(at url: URL, source: String,
                            deleteAfter: Bool) {
        guard let store = taskStore else { return }
        let name = url.lastPathComponent
        Task.detached(priority: .userInitiated) {
            let result: Result<Data, Error>
            do {
                result = .success(
                    try FileImportReader.readData(at: url))
            } catch {
                result = .failure(error)
            }
            if deleteAfter {
                try? FileManager.default.removeItem(at: url)
            }
            await MainActor.run {
                switch result {
                case .failure(let error):
                    let message = "导入「\(name)」失败："
                        + error.localizedDescription
                    AppLog.log(
                        "import failed[\(source)] "
                        + message,
                        category: "import",
                        level: .warning)
                    store.pendingImportMessage = message
                    store.requestedTab = 0
                case .success(let data):
                    AppLog.log(
                        "import read ok[\(source)] \(name) "
                        + "\(data.count) bytes",
                        category: "import")
                    Self.route(
                        name: name, data: data,
                        store: store)
                }
            }
        }
    }

    /// 读到的文件进现有流程：种子去首页预览解析，
    /// json/txt 先按源配置解析，解析不出源再按种子
    /// 预览（与旧 handleIncoming 行为一致）。
    private static func route(name: String, data: Data,
                              store: TaskStore) {
        let ext = (name as NSString).pathExtension
            .lowercased()
        if ext == "torrent" {
            store.pendingTorrent = (name: name, data: data)
            store.requestedTab = 0
            return
        }
        if let imported = try? SourceConfigImport.parse(
            data: data, sourceURL: name),
           !imported.isEmpty {
            VideoSourceStore.shared.sources
                .append(contentsOf: imported)
            store.pendingImportMessage =
                "已导入 \(imported.count) 个视频源"
            // 视频源 tab id is 4 (ContentView sections:
            // 0 首页 / 2 任务 / 4 视频源 / 3 我的);
            // tab 2 landed on 任务, away from the
            // imported sources.
            store.requestedTab = 4
            AppLog.log(
                "import source config: "
                + "\(imported.count) source(s)",
                category: "import")
            return
        }
        store.pendingTorrent = (name: name, data: data)
        store.requestedTab = 0
    }
}

/// Picker type-list hygiene, shared by the asCopy
/// import picker and the asCopy=false mount picker.
/// UTType(filenameExtension:) fabricates a dyn.*
/// dynamic type for any extension with no declared
/// type (m2ts was one before its imported
/// declaration landed in Info.plist); a dynamic
/// type in UIDocumentPickerViewController's list
/// matches nothing on disk and can poison the
/// whole pick — files greyed out / 打开 does
/// nothing. Drop dynamic types, dedupe, and log
/// what was dropped so a future undeclared
/// extension is visible in the log instead of
/// silently breaking selection.
enum DocumentPickerTypes {
    static func sanitized(
        _ types: [UTType],
        fallback: [UTType],
        context: String) -> [UTType] {
        var seen = Set<String>()
        var kept: [UTType] = []
        var dropped: [String] = []
        for type in types {
            if type.isDynamic
                || type.identifier.hasPrefix("dyn.") {
                dropped.append(type.identifier)
                continue
            }
            if seen.insert(type.identifier).inserted {
                kept.append(type)
            }
        }
        if !dropped.isEmpty {
            AppLog.log(
                "\(context) picker dropped dynamic "
                + "type(s): "
                + dropped.joined(separator: ",")
                + " (undeclared extension — declare "
                + "it in Info.plist UTImportedType"
                + "Declarations)",
                category: "files", level: .warning)
        }
        return kept.isEmpty ? fallback : kept
    }
}

/// One document-picker request. Pure value so the
/// mount channel's shape is unit-testable: mount is
/// [.folder] + asCopy=false (in-place grant, never a
/// copy), copy-import is media types + asCopy=true.
/// 1.8.240 A/B: mount moved off SwiftUI fileImporter
/// (1.8.239 device: still cannot mount, and the
/// exported log had no mount lines at all to tell
/// cancel from refused grant) onto this UIKit
/// channel — rPlayer/Apple shape:
/// UIDocumentPickerViewController([.folder],
/// asCopy: false) presented from the topmost VC,
/// delegate strongly held by the shared presenter,
/// picked/cancelled/dismissed all call back and log
/// openSeconds under channel=uikit-document-picker
/// so a device log separates this channel from the
/// old fileImporter one at a glance.
struct DocumentPickerRequest: Equatable {
    var typeIdentifiers: [String]
    var asCopy: Bool
    var allowsMultipleSelection: Bool
    /// Log prefix / A/B channel tag.
    var context: String

    static let mount = DocumentPickerRequest(
        typeIdentifiers: [UTType.folder.identifier],
        asCopy: false,
        allowsMultipleSelection: false,
        context: "mount")

    /// 选文件原地挂载兜底：多选媒体 asCopy=false，
    /// 逐个单文件挂载。文件夹授权被拒时文件授权
    /// 有时能过（不占空间）；同样被拒则回落到
    /// 类型只用已声明的系统类型，
    /// 动态类型会被 sanitized 丢弃。
    static let mountFiles = DocumentPickerRequest(
        typeIdentifiers: [
            UTType.movie.identifier,
            UTType.video.identifier,
            UTType.audiovisualContent.identifier,
        ],
        asCopy: false,
        allowsMultipleSelection: true,
        context: "mount-files")

    var types: [UTType] {
        typeIdentifiers.compactMap {
            UTType($0)
        }
    }
}

/// UIKit 文档选择器，从最上层 VC 呈现。asCopy 由
/// request 决定：拷贝导入 true，挂载文件夹 false
/// （绝不 asCopy，拷贝不算挂载）。强持有 picker +
/// completion 防回调被吃，交互下滑关闭也回调
/// cancelled，呈现失败给可见错误。picked /
/// cancelled / dismissed 三路必回调并记
/// openSeconds（fileImporter 取消不回调、关闭无
/// completion 时日志无从判别，正是换通道的原因）。
final class DocumentPickerPresenter: NSObject,
    UIDocumentPickerDelegate,
    UIAdaptivePresentationControllerDelegate {
    static let shared = DocumentPickerPresenter()

    enum Result {
        case picked([URL])
        case cancelled
        case failed(String)
        /// asCopy=false 点「打开」后按 cancelled
        /// 返回 = 系统拒绝原地授权（非用户取消）。
        /// 单独成 case，挂载页据此弹兜底（选文件
        /// 原地挂载），而不是只弹一
        /// 句失败；其他调用方按 failed 文案处理。
        case refusedGrant(openSeconds: Int)

        var refusedGrantMessage: String {
            switch self {
            case .refusedGrant(let seconds):
                return "选择器按取消返回了"
                    + "（openSeconds=\(seconds)）。"
                    + "若你刚点了「打开」，是系统"
                    + "拒绝了原地授权，不是你取消的。"
            default:
                return ""
            }
        }
    }

    private var completion: ((Result) -> Void)?
    private var presentedPicker:
        UIDocumentPickerViewController?
    private var presentedAt: Date?
    private var context = "import"
    private var asCopy = true
    /// Invalidates pending presentation retries
    /// when a request finishes or a new one starts,
    /// so a stale retry can never present a picker
    /// nobody is waiting for.
    private var presentationGeneration = 0

    /// Presentation retry budget: the fallback
    /// confirmationDialog (UIAlertController) is
    /// still dismissing when its button action runs,
    /// and presenting the picker from that alert —
    /// or from a VC mid-transition — is the
    /// fallback-dialog crash shape (picker presented,
    /// app restarted ~1s later). Wait for a stable
    /// top VC instead: 24 × 0.2s ≈ 4.8s, then fail
    /// visibly. Never present into a dismissal.
    static let maxPresentationAttempts = 24
    static let presentationRetryDelay: TimeInterval = 0.2

    /// Why the current top VC must not present yet,
    /// or nil when it is stable. Pure, unit-tested.
    static func presentationBlocker(
        isAlert: Bool,
        isDocumentPicker: Bool,
        isBeingDismissed: Bool,
        isBeingPresented: Bool,
        hasTransitionCoordinator: Bool,
        hasWindow: Bool
    ) -> String? {
        if isDocumentPicker {
            return "document-picker-already-top"
        }
        if isAlert { return "alert-top" }
        if isBeingDismissed {
            return "top-being-dismissed"
        }
        if isBeingPresented {
            return "top-being-presented"
        }
        if hasTransitionCoordinator {
            return "top-transitioning"
        }
        if !hasWindow { return "top-no-window" }
        return nil
    }

    private var openSeconds: Int {
        guard let presentedAt else { return 0 }
        return Int(Date().timeIntervalSince(presentedAt))
    }

    func present(types: [UTType],
                 asCopy: Bool = true,
                 allowsMultipleSelection: Bool = false,
                 context: String = "import",
                 completion: @escaping (Result) -> Void) {
        present(request: DocumentPickerRequest(
            typeIdentifiers: types.map(\.identifier),
            asCopy: asCopy,
            allowsMultipleSelection:
                allowsMultipleSelection,
            context: context),
            completion: completion)
    }

    func present(request: DocumentPickerRequest,
                 completion: @escaping (Result) -> Void) {
        if self.completion != nil,
           presentedPicker == nil {
            self.completion = nil
            presentationGeneration += 1
        }
        guard self.completion == nil else {
            completion(.failed(
                "文件选择器已打开，请先完成选择。"))
            return
        }
        self.completion = completion
        context = request.context
        // 系统硬规则：含 public.folder 的选择器
        // 必须 asCopy=false，否则 init 直接抛
        // "Folder import is not supported. Use
        // asCopy: false"（真机截图）。任何调用方
        // 传错都在这里纠正，挂载永远原地授权。
        var request = request
        if request.typeIdentifiers.contains(
            UTType.folder.identifier),
           request.asCopy {
            AppLog.log(
                "\(context) picker asCopy forced "
                + "false (folder type present)",
                category: "files", level: .warning)
            request.asCopy = false
        }
        asCopy = request.asCopy
        let fallback: [UTType] = request.asCopy
            ? [.movie] : [.folder]
        let types = DocumentPickerTypes.sanitized(
            request.types, fallback: fallback,
            context: request.context)
        var createdPicker:
            UIDocumentPickerViewController?
        let createError = PBRunCatchingException {
            createdPicker =
                UIDocumentPickerViewController(
                    forOpeningContentTypes: types,
                    asCopy: request.asCopy)
        }
        guard let picker = createdPicker else {
            AppLog.log(
                "\(context) picker creation raised: "
                + (createError ?? "unknown")
                + " (signer file-import fix?)",
                category: "files", level: .warning)
            let done = self.completion
            self.completion = nil
            done?(.failed(
                "文件选择器打不开（系统抛异常："
                + (createError ?? "未知")
                + "）。多半是签名软件「修复文件导入」"
                + "改坏了文件导入通道；关掉它重签，"
                + "或改用巨魔安装，挂载即可用。"))
            return
        }
        picker.delegate = self
        picker.allowsMultipleSelection =
            request.allowsMultipleSelection
        // iPad: .automatic can resolve to a
        // popover with no source anchor and
        // crash on present; formSheet is the
        // proven SourcesView shape.
        picker.modalPresentationStyle = .formSheet
        picker.isModalInPresentation = false
        picker.presentationController?.delegate = self
        AppLog.log(
            "\(context) picker presenting "
            + "channel=uikit-document-picker "
            + "asCopy=\(request.asCopy) types="
            + types.map(\.identifier)
                .joined(separator: ","),
            category: "files")
        presentedPicker = picker
        presentedAt = nil
        presentationGeneration += 1
        let generation = presentationGeneration
        // Async first attempt: callers run inside
        // SwiftUI button actions (menu / fallback
        // confirmationDialog) whose dismissal has
        // not even started in this runloop turn.
        DispatchQueue.main.async { [weak self] in
            self?.attemptPresent(
                picker, generation: generation,
                attempt: 0)
        }
    }

    /// Present only from a stable top VC. If the
    /// top is the fallback dialog's UIAlertController
    /// (still up or dismissing), another picker, a
    /// VC mid-transition, or off-window, wait and
    /// retry with a freshly resolved top VC; after
    /// the budget, fail visibly instead of crashing
    /// or silently doing nothing.
    private func attemptPresent(
        _ picker: UIDocumentPickerViewController,
        generation: Int, attempt: Int
    ) {
        guard completion != nil,
              presentedPicker === picker,
              generation == presentationGeneration,
              picker.presentingViewController == nil
        else { return }
        guard let top = Self.topViewController() else {
            retryOrFailPresentation(
                picker, generation: generation,
                attempt: attempt, blocker: "no-top")
            return
        }
        let blocker = Self.presentationBlocker(
            isAlert: top is UIAlertController,
            isDocumentPicker:
                top is UIDocumentPickerViewController,
            isBeingDismissed: top.isBeingDismissed
                || (top.presentedViewController?
                    .isBeingDismissed ?? false),
            isBeingPresented: top.isBeingPresented,
            hasTransitionCoordinator:
                top.transitionCoordinator != nil,
            hasWindow: top.viewIfLoaded?.window != nil)
        if let blocker {
            retryOrFailPresentation(
                picker, generation: generation,
                attempt: attempt, blocker: blocker)
            return
        }
        // Belt and braces for iPad popover
        // resolution: always give an anchor.
        if let pop = picker
            .popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(
                x: top.view.bounds.midX,
                y: top.view.bounds.midY,
                width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        presentedAt = Date()
        var presentError: String?
        presentError = PBRunCatchingException {
            // iPadOS 16 folder picker present
            // crashed with animation; present
            // unanimated on iPad.
            top.present(
                picker,
                animated: UIDevice.current
                    .userInterfaceIdiom != .pad) {
            AppLog.log(
                "\(self.context) picker presented "
                + "channel=uikit-document-picker "
                + "asCopy=\(self.asCopy) "
                + "top=\(type(of: top)) "
                + "attempt=\(attempt)",
                category: "files")
            }
        }
        if let presentError {
            AppLog.log(
                "\(context) picker present raised: "
                + presentError
                + " (signer file-import fix?)",
                category: "files", level: .warning)
            finish(.failed(
                "文件选择器打不开（系统抛异常："
                + presentError
                + "）。多半是签名软件「修复文件导入」"
                + "改坏了文件导入通道；关掉它重签，"
                + "或改用巨魔安装，挂载即可用。"))
        }
    }

    private func retryOrFailPresentation(
        _ picker: UIDocumentPickerViewController,
        generation: Int, attempt: Int,
        blocker: String
    ) {
        guard attempt < Self.maxPresentationAttempts
        else {
            AppLog.log(
                "\(context) picker present failed: "
                + "blocker=\(blocker) "
                + "attempts=\(attempt) "
                + "channel=uikit-document-picker "
                + "asCopy=\(asCopy)",
                category: "files", level: .warning)
            finish(.failed(
                "文件选择器没能打开（界面正忙，"
                + blocker
                + "），请回到本页再点一次。"))
            return
        }
        if attempt == 0 || attempt % 5 == 0 {
            AppLog.log(
                "\(context) picker present waiting "
                + "blocker=\(blocker) "
                + "attempt=\(attempt) "
                + "channel=uikit-document-picker "
                + "asCopy=\(asCopy)",
                category: "files")
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now()
                + Self.presentationRetryDelay
        ) { [weak self] in
            self?.attemptPresent(
                picker, generation: generation,
                attempt: attempt + 1)
        }
    }

    private func finish(_ result: Result) {
        let done = completion
        completion = nil
        presentedPicker = nil
        presentedAt = nil
        presentationGeneration += 1
        done?(result)
    }

    func documentPicker(
        _ controller: UIDocumentPickerViewController,
        didPickDocumentsAt urls: [URL]) {
        let seconds = openSeconds
        controller.dismiss(animated: true)
        AppLog.log(
            "\(context) picker picked \(urls.count): "
            + urls.map(\.lastPathComponent)
                .joined(separator: ",")
            + " channel=uikit-document-picker"
            + " asCopy=\(asCopy)"
            + " openSeconds=\(seconds)",
            category: "files")
        if urls.isEmpty {
            finish(.failed("没选到文件，请再点一次。"))
        } else {
            finish(.picked(urls))
        }
    }

    /// A folder pick (asCopy=false) that comes back
    /// cancelled after the user had time to navigate
    /// and tap Open is the system refusing the
    /// in-place grant, not a user cancel (device logs
    /// 1.8.240: cancelled at openSeconds 3-13 after
    /// tapping Open, repeatedly; root cause was the
    /// identity-less package, see
    /// docs/MOUNT-ENTITLEMENTS-20261230.md). Surface
    /// it as a failure with guidance instead of
    /// silently doing nothing. Quick cancels and
    /// asCopy picks stay silent cancels.
    static func cancelIsRefusedGrant(
        asCopy: Bool, openSeconds: Int) -> Bool {
        !asCopy && openSeconds >= 2
    }

    func documentPickerWasCancelled(
        _ controller: UIDocumentPickerViewController) {
        let seconds = openSeconds
        AppLog.log(
            "\(context) picker cancelled "
            + "channel=uikit-document-picker "
            + "asCopy=\(asCopy) "
            + "openSeconds=\(seconds)",
            category: "files")
        if Self.cancelIsRefusedGrant(
            asCopy: asCopy, openSeconds: seconds) {
            // 被拒当场记签名身份，日志直接判别
            // 证书签坏法（改 bundle id / 保留假
            // entitlements / 剥离 / 通配）。
            SigningDiagnostics.logSummary(
                context: "mount-refused")
            finish(.refusedGrant(
                openSeconds: seconds))
        } else {
            finish(.cancelled)
        }
    }

    func presentationControllerDidDismiss(
        _ presentationController:
            UIPresentationController) {
        guard completion != nil else { return }
        AppLog.log(
            "\(context) picker dismissed "
            + "(swipe-down, treated as cancel) "
            + "channel=uikit-document-picker "
            + "asCopy=\(asCopy) "
            + "openSeconds=\(openSeconds)",
            category: "files")
        finish(.cancelled)
    }

    /// Topmost VC: presented chain first, then
    /// nav/tab/split containers down to the visible
    /// leaf, so the picker presents from the page
    /// the user actually sees (iPad split detail
    /// included) instead of a covered root.
    private static func topViewController()
        -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows)
            .first { $0.isKeyWindow }
            ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let current = top {
            if let presented =
                current.presentedViewController {
                top = presented
            } else if let nav =
                current as? UINavigationController,
                let visible = nav.visibleViewController {
                top = visible
            } else if let tab =
                current as? UITabBarController,
                let selected = tab.selectedViewController {
                top = selected
            } else if let split =
                current as? UISplitViewController,
                let last = split.viewControllers.last {
                top = last
            } else {
                break
            }
            if top === current { break }
        }
        return top
    }
}

/// UIKit share sheet presenter (1.8.283). SwiftUI
/// ShareLink silently did nothing on iPad for
/// mounted (security-scoped, outside-sandbox) files:
/// no popover anchor in custom overlays/dialogs and
/// no security-scope access held while the sheet
/// reads the file. Present UIActivityViewController
/// directly, anchored for iPad popover, holding
/// startAccessingSecurityScopedResource until the
/// sheet completes, and log every step so a failure
/// is visible in the exported log instead of silent.
enum FileSharePresenter {
    static func present(url: URL) {
        DispatchQueue.main.async {
            guard let top = topViewController() else {
                AppLog.log(
                    "share present failed: no top VC file="
                    + url.lastPathComponent,
                    category: "files", level: .warning)
                return
            }
            let scoped = url
                .startAccessingSecurityScopedResource()
            let sheet = UIActivityViewController(
                activityItems: [url],
                applicationActivities: nil)
            if let pop = sheet.popoverPresentationController {
                pop.sourceView = top.view
                pop.sourceRect = CGRect(
                    x: top.view.bounds.midX,
                    y: top.view.bounds.midY,
                    width: 1, height: 1)
                pop.permittedArrowDirections = []
            }
            sheet.completionWithItemsHandler = {
                _, completed, _, error in
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
                AppLog.log(
                    "share sheet completed="
                    + "\(completed) error="
                    + (error?.localizedDescription ?? "none")
                    + " file=" + url.lastPathComponent,
                    category: "files")
            }
            AppLog.log(
                "share presenting file="
                + url.lastPathComponent
                + " scoped=\(scoped)",
                category: "files")
            top.present(sheet, animated: true)
        }
    }

    private static func topViewController()
        -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
            ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
