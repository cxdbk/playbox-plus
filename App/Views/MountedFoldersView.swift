import Security
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Folder/video picker for in-place mount
/// (asCopy=false: the system must mint a
/// security-scoped grant for the original folder;
/// nothing is copied into the sandbox).
///
/// Diagnosis (1.8.137–1.8.171, iPadOS 16.4.1):
/// every presentation knob was varied across those
/// builds — modal style, popover anchor, split
/// folder/file type lists, LSSupportsOpening-
/// DocumentsInPlace (now true, logged at present
/// time), declared document types — and the log
/// still ends "presented" → "cancelled" for BOTH
/// the folder pick and the single-video pick,
/// while every asCopy=true picker in this app and
/// in Audio Edit (same device, same re-signing)
/// picks fine. asCopy=true needs no grant: the
/// system copies the file into the sandbox.
/// asCopy=false is the only path that needs iOS
/// to create a security-scoped grant bound to
/// this app's signing identity / Files-and-Folders
/// privacy record / file provider, and
/// documentPickerWasCancelled is also what UIKit
/// delivers when the user taps 打开 and iOS
/// declines to mint that grant — the API cannot
/// distinguish the two. So the failure sits in
/// grant minting for this re-signed build, not in
/// presentation, delegate retention or UTType
/// lists, and no picker knob can force it.
///
/// What this file does about it:
/// 1. The picker now matches the device-proven
///    Audio Edit import picker shape exactly:
///    fresh retained delegate object, synchronous
///    present from the top view controller, no
///    explicit dismiss, no modal/presentation
///    extras, no pending-state blocking (a
///    swipe-dismissed picker can never wedge
///    later taps). The only deliberate difference
///    from Audio Edit is asCopy=false, which is
///    the whole point of a mount.
/// 2. Cancelled logging carries folderOnly and
///    how long the picker was open, so a grant
///    refusal after navigating into a folder is
///    distinguishable in the log from an instant
///    Cancel tap, and the toast stops blaming
///    the user and names the checks/alternatives.
/// 3. Two more in-place grant channels that do
///    not go through the document picker:
///    drag-and-drop from Files (iPad split view)
///    and paste after copying a folder in Files,
///    both via loadInPlaceFileRepresentation.
///    If the system only vends a copy
///    (isInPlace=false) the mount is refused —
///    a sandbox copy is never dressed up as a
///    mount. Files-app "open with PlayBox+" for
///    a folder is the third channel, handled in
///    FileImportCoordinator.
enum FolderPickerPresenter {
    enum Result {
        case picked(URL)
        case cancelled
        case failed(String)
    }

    /// Retained until the delegate fires; replaced
    /// by the next presentation, so a picker that
    /// was dismissed without a callback (swipe)
    /// never blocks later taps.
    private static var retainedDelegate:
        FolderPickerDelegate?
    /// The picker itself is also strongly held
    /// until its delegate fires. UIDocumentPicker-
    /// ViewController's delegate is weak and the
    /// presenting VC only retains it while it is
    /// in the presentation chain; holding both
    /// sides here means neither can deallocate
    /// mid-pick and eat the 打开 callback.
    private static var retainedPicker:
        UIDocumentPickerViewController?

    static func present(folderOnly: Bool = true,
                        completion: @escaping (Result)
                            -> Void) {
        // Folder and file pickers stay separate
        // entries with separate type lists: mixing
        // .folder with file types made the nav-bar
        // 打开 unreliable. File pick also names the
        // container types iOS has no system UTType
        // for (declared as imported types in
        // Info.plist) so mkv/rmvb/flv are selectable.
        // Explicit identifiers only — never
        // UTType(filenameExtension:), which mints a
        // dyn.* dynamic type for any extension with
        // no declared type (m2ts, before its imported
        // declaration) and can poison the pick.
        // UTType(_:) returns nil for an identifier
        // with no active declaration, so a missing
        // Info.plist declaration drops that one type
        // instead of breaking selection; sanitized()
        // is the second line of defence.
        let mediaTypes: [UTType] =
            [.movie, .video, .audiovisualContent,
             .audio, .avi, .mpeg2TransportStream]
            + ["org.matroska.mkv",
               "org.webmproject.webm",
               "com.adobe.flash.video",
               "com.microsoft.windows-media-wmv",
               "com.real.realmedia",
               "org.xiph.flac"]
                .compactMap { UTType($0) }
        let types: [UTType] = DocumentPickerTypes
            .sanitized(
                folderOnly ? [.folder] : mediaTypes,
                fallback: folderOnly
                    ? [.folder] : [.movie],
                context: "mount")
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: types,
            asCopy: false)
        picker.allowsMultipleSelection = false
        if !folderOnly {
            picker.shouldShowFileExtensions = true
        }
        let inPlace = Bundle.main.infoDictionary?[
            "LSSupportsOpeningDocumentsInPlace"]
            as? Bool ?? false
        AppLog.log(
            "folder picker presenting "
            + "folderOnly=\(folderOnly) "
            + "asCopy=false inPlace=\(inPlace) "
            + "bundle="
            + (Bundle.main.bundleIdentifier ?? "?")
            + " types="
            + types.map(\.identifier)
                .joined(separator: ","),
            category: "files")
        // The in-place grant is minted against this
        // build's signing identity; log what the
        // re-signed bundle actually carries so a
        // refused grant can be told apart from a
        // picker/declaration problem (see
        // SigningDiagnostics).
        SigningDiagnostics.logOnce()
        guard let top = topViewController(),
              !(top is UIDocumentPickerViewController)
        else {
            completion(.failed(
                "文件夹选择器没能打开，请回到本页再点一次「挂载文件夹」。"))
            return
        }
        let delegate = FolderPickerDelegate(
            folderOnly: folderOnly) { result in
            DispatchQueue.main.async {
                retainedDelegate = nil
                retainedPicker = nil
            }
            completion(result)
        }
        retainedDelegate = delegate
        retainedPicker = picker
        picker.delegate = delegate
        picker.presentationController?.delegate =
            delegate
        // Synchronous present, exactly like the
        // working Audio Edit import picker; the
        // system dismisses the picker itself on
        // pick/cancel.
        top.present(picker, animated: true) {
            AppLog.log(
                "folder picker presented "
                + "folderOnly=\(folderOnly)",
                category: "files")
        }
    }

    private static func topViewController()
        -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows)
            .first { $0.isKeyWindow }
            ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}

private final class FolderPickerDelegate: NSObject,
    UIDocumentPickerDelegate,
    UIAdaptivePresentationControllerDelegate {
    private let folderOnly: Bool
    private let presentedAt = Date()
    private let completion: (FolderPickerPresenter.Result)
        -> Void
    private var finished = false

    init(folderOnly: Bool,
         completion: @escaping (FolderPickerPresenter.Result)
             -> Void) {
        self.folderOnly = folderOnly
        self.completion = completion
    }

    private var openSeconds: Int {
        Int(Date().timeIntervalSince(presentedAt))
    }

    func documentPicker(
        _ controller: UIDocumentPickerViewController,
        didPickDocumentsAt urls: [URL]) {
        guard !finished else { return }
        finished = true
        AppLog.log(
            "folder picker picked: "
            + (urls.first?.lastPathComponent ?? "none")
            + " folderOnly=\(folderOnly) "
            + "openSeconds=\(openSeconds)",
            category: "files")
        if let url = urls.first {
            completion(.picked(url))
        } else {
            completion(.failed(
                "没选到文件夹，请再点一次「挂载文件夹」。"))
        }
    }

    func documentPickerWasCancelled(
        _ controller: UIDocumentPickerViewController) {
        guard !finished else { return }
        finished = true
        // Also delivered when 打开 was tapped but
        // iOS refused the security-scoped grant;
        // openSeconds is the only separator (an
        // instant close is a Cancel tap, a close
        // after navigating into a folder is not).
        AppLog.log(
            "folder picker closed without pick "
            + "(delegate cancelled) "
            + "folderOnly=\(folderOnly) "
            + "openSeconds=\(openSeconds)",
            category: "files", level: .warning)
        completion(.cancelled)
    }

    /// Swipe-dismiss: neither picker delegate
    /// method fires, so without this the retained
    /// picker/delegate would linger until the next
    /// presentation replaced them. Programmatic
    /// dismissal after pick/cancel does not call
    /// this, and `finished` guards the race anyway.
    func presentationControllerDidDismiss(
        _ presentationController:
            UIPresentationController) {
        guard !finished else { return }
        finished = true
        AppLog.log(
            "folder picker swipe-dismissed "
            + "folderOnly=\(folderOnly) "
            + "openSeconds=\(openSeconds)",
            category: "files")
        completion(.cancelled)
    }
}

/// One-shot signing/permission diagnostic for the
/// mount grant. This app ships unsigned and is
/// re-signed on device (lssign), so what matters
/// for the asCopy=false grant is what the
/// re-signing actually produced: team, signing
/// identifier, entitlements present, provisioning
/// profile present, and the Info.plist document
/// declarations. There is no entitlement that
/// grants Files access — the picker grant is
/// bound to the signing identity — so if 打开
/// still closes without a pick while this log
/// shows inPlace=true, declared folder/video
/// types and no dynamic picker types, the
/// refusal is in grant minting for that signing
/// identity (e.g. entitlements stripped or an
/// application-identifier that does not match
/// the bundle id), not in app code. Keys and
/// presence only; no certificate or profile
/// contents are logged.
enum SigningDiagnostics {
    private static var logged = false

    static func logOnce() {
        guard !logged else { return }
        logged = true
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"]
            as? String ?? "?"
        let build = info?["CFBundleVersion"]
            as? String ?? "?"
        let inPlace = info?[
            "LSSupportsOpeningDocumentsInPlace"]
            as? Bool ?? false
        let fileSharing = info?["UIFileSharingEnabled"]
            as? Bool ?? false
        let docTypes = (info?["CFBundleDocumentTypes"]
            as? [[String: Any]] ?? []).map { entry in
            let name = entry["CFBundleTypeName"]
                as? String ?? "?"
            let role = entry["CFBundleTypeRole"]
                as? String ?? "MISSING"
            let types = (entry["LSItemContentTypes"]
                as? [String] ?? [])
                .joined(separator: "+")
            return "\(name):\(role):\(types)"
        }.joined(separator: " | ")
        let provision = Bundle.main.path(
            forResource: "embedded",
            ofType: "mobileprovision") != nil

        var team = "?"
        var signingID = "?"
        var entitlementKeys = "unavailable"
        var appID = "missing"
        // SecCode* is macOS-only (CI #225 compile
        // failure on iOS). Parse the embedded
        // provisioning profile plist instead: team,
        // application-identifier and entitlement
        // keys are all in it; absent profile (the
        // unsigned/lssign case) logs provision=false
        // which is itself the diagnostic.
        if let path = Bundle.main.path(
            forResource: "embedded",
            ofType: "mobileprovision"),
           let data = try? Data(
               contentsOf: URL(fileURLWithPath: path)),
           let text = String(
               data: data, encoding: .isoLatin1),
           let start = text.range(of: "<?xml"),
           let end = text.range(of: "</plist>"),
           let plistData = String(
               text[start.lowerBound..<end.upperBound])
               .data(using: .utf8),
           let plist = try? PropertyListSerialization
               .propertyList(
                   from: plistData, format: nil)
               as? [String: Any] {
            if let teams = plist["TeamIdentifier"]
                as? [String], let first = teams.first {
                team = first
            }
            signingID = plist["AppIDName"] as? String
                ?? "?"
            if let entitlements = plist["Entitlements"]
                as? [String: Any] {
                entitlementKeys = entitlements.keys
                    .sorted().joined(separator: ",")
                appID = entitlements[
                    "application-identifier"]
                    as? String ?? "missing"
            } else {
                entitlementKeys = "none"
            }
        }
        AppLog.log(
            "signing diag: version=\(version) "
            + "build=\(build) bundle="
            + (Bundle.main.bundleIdentifier ?? "?")
            + " inPlace=\(inPlace) "
            + "fileSharing=\(fileSharing) "
            + "provision=\(provision) "
            + "team=\(team) signingID=\(signingID) "
            + "appID=\(appID) "
            + "entitlements=[\(entitlementKeys)] "
            + "docTypes=[\(docTypes)]",
            category: "files")
    }
}

/// v1.8.73: 挂载文件夹 section (top of 已下载文件 page) +
/// per-folder video list. Picking a folder authorizes it
/// once; the bookmark in MountedFolderStore keeps it
/// available across relaunches. Removing a mount only
/// drops the authorization — files are never touched.
/// Generic over the host tab's route type: the folder
/// row pushes a value route (built by the host) so the
/// stack stays homogeneous and restorable. The route
/// carries only the mount id — never the bookmark.
struct MountedFoldersSection<Route: Hashable>: View {
    @ObservedObject private var mounts = MountedFolderStore.shared
    @State private var removeTarget: MountedFolder?
    @State private var showRemoveConfirm = false
    @Binding var toast: PBToast?
    let mountedRoute: (MountedFolder) -> Route

    init(mountedRoute: @escaping (MountedFolder) -> Route,
         toast: Binding<PBToast?>) {
        self.mountedRoute = mountedRoute
        _toast = toast
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("挂载文件夹")
                    .font(.headline)
                    .accessibilityIdentifier("mounted-section")
                Spacer()
                Button {
                    PBHaptics.tap()
                    presentPicker(folderOnly: true) { result in
                        switch result {
                        case .cancelled:
                            // Also fires when 打开 was
                            // tapped but iOS refused the
                            // in-place grant (see
                            // FolderPickerPresenter).
                            toast = .warn("没挂载上：若点了「打开」还是这样，是系统没给原地授权。可先到设置→隐私与安全性→文件与文件夹确认 PlayBox+ 没被关掉，或改用下面「粘贴挂载」/从文件 App 拖进来/长按文件夹用 PlayBox+ 打开。")
                        case .failed(let message):
                            PBHaptics.warning()
                            toast = .warn(message)
                        case .picked(let url):
                            // mounts.folders is @Published:
                            // the row appears in the list
                            // as soon as add() returns.
                            if let error = mounts.add(url: url) {
                                PBHaptics.warning()
                                toast = .warn(error)
                            } else {
                                PBHaptics.success()
                                let count = mounts.folders
                                    .last.map {
                                        mounts.videos(in: $0).count
                                    } ?? 0
                                toast = .ok(
                                    "已挂载「\(url.lastPathComponent)」，\(count) 个视频")
                            }
                        }
                    }
                } label: {
                    Label("挂载文件夹", systemImage: "folder.badge.plus")
                        .font(.subheadline)
                }
                .buttonStyle(.pbPlain)
                .accessibilityIdentifier("mount-folder-add")
                // Same asCopy=false grant as the
                // folder pick (1.8.171 log: this one
                // closed without a pick too), so it
                // is not a workaround for a refused
                // grant — it only helps when the
                // folder itself is not selectable.
                // Pick any video inside the folder;
                // mount its parent folder, or the
                // file itself if the parent is not
                // readable under the file grant.
                Button {
                    PBHaptics.tap()
                    presentPicker(folderOnly: false) { result in
                        switch result {
                        case .cancelled:
                            toast = .warn("没挂载上：选视频和选文件夹走同一套原地授权，系统不给授权时两个都会这样。试试下面「粘贴挂载」，或在文件 App 里长按文件夹用 PlayBox+ 打开。")
                        case .failed(let message):
                            PBHaptics.warning()
                            toast = .warn(message)
                        case .picked(let url):
                            let parent = url
                                .deletingLastPathComponent()
                            AppLog.log(
                                "mount via video pick: "
                                + url.lastPathComponent
                                + " parent="
                                + parent.lastPathComponent,
                                category: "files")
                            if mounts.add(url: parent) == nil {
                                PBHaptics.success()
                                toast = .ok("已挂载文件夹「\(parent.lastPathComponent)」")
                            } else if mounts.add(url: url) == nil {
                                PBHaptics.success()
                                toast = .ok("已挂载「\(url.lastPathComponent)」")
                            } else {
                                PBHaptics.warning()
                                toast = .warn("挂载失败：选中的视频读不到，请换一个再试。")
                            }
                        }
                    }
                } label: {
                    Label("选视频挂载", systemImage: "film")
                        .font(.subheadline)
                }
                .buttonStyle(.pbPlain)
                .accessibilityIdentifier("mount-via-video")
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 6)

            // Grant channels that bypass the
            // document picker (see presenter doc):
            // copy a folder in Files, come back and
            // paste-mount it; or drag it in from
            // Files in split view (drop target is
            // the whole LocalFilesView page). Both take
            // only an in-place representation — a
            // system copy is refused, never mounted
            // as if it were the original folder.
            HStack(spacing: 16) {
                Button {
                    PBHaptics.tap()
                    pasteMount()
                } label: {
                    Label("粘贴挂载",
                          systemImage: "doc.on.clipboard")
                        .font(.subheadline)
                }
                .buttonStyle(.pbPlain)
                .accessibilityIdentifier("mount-via-paste")
                Text("或从文件 App 把文件夹拖到这里")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 6)

            if mounts.folders.isEmpty {
                Text("选设备里的文件夹原地播放，不用拷贝：点进要挂载的文件夹，再点右上角「打开」完成授权；也可以在文件 App 长按文件夹拷贝后回来点「粘贴挂载」，或长按文件夹用 PlayBox+ 打开。授权会记住，重启 App 还在。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
            } else {
                ForEach(mounts.folders) { folder in
                    mountRow(folder)
                    Divider()
                        .overlay(Color.white.opacity(0.12))
                        .padding(.leading, 20)
                }
            }
        }
        .confirmationDialog(
            "移除挂载？",
            isPresented: $showRemoveConfirm,
            titleVisibility: .visible
        ) {
            Button("移除挂载", role: .destructive) {
                if let removeTarget {
                    mounts.remove(removeTarget)
                    PBHaptics.success()
                    toast = .ok("已移除挂载，文件夹和文件不受影响")
                }
                removeTarget = nil
            }
            .accessibilityIdentifier("mount-remove-confirm")
            Button("取消", role: .cancel) { removeTarget = nil }
        } message: {
            Text("将移除「\(removeTarget?.name ?? "")」的挂载授权，文件夹和里面的文件不会被删除，之后可重新挂载。")
        }
    }

    private func presentPicker(
        folderOnly: Bool,
        completion: ((FolderPickerPresenter.Result)
            -> Void)? = nil) {
        FolderPickerPresenter.present(
            folderOnly: folderOnly) { result in
            if let completion {
                completion(result)
                return
            }
            switch result {
            case .cancelled:
                break
            case .failed(let message):
                PBHaptics.warning()
                toast = .warn(message)
            case .picked(let url):
                if let error = mounts.add(url: url) {
                    PBHaptics.warning()
                    toast = .warn(error)
                } else {
                    PBHaptics.success()
                    let count = mounts.folders.last.map {
                        mounts.videos(in: $0).count
                    } ?? 0
                    toast = .ok(
                        "已挂载「\(url.lastPathComponent)」，\(count) 个视频")
                }
            }
        }
    }

    /// Paste-mount: the user copies a folder (or
    /// video) in Files, then taps 粘贴挂载 here.
    /// Reading the pasteboard shows the system
    /// paste prompt on iOS 16 — expected, it is
    /// the user's own tap that asked for it.
    private func pasteMount() {
        let providers = UIPasteboard.general
            .itemProviders
        // Files copy often vends only public.file-url
        // for a folder (no public.folder), which the
        // old candidate filter rejected outright —
        // paste-mount then claimed the clipboard was
        // empty. Accept fileURL as a candidate; the
        // loader still prefers folder/movie types and
        // only falls back to file-url, in place only.
        guard let provider = MountInPlaceLoader
            .candidate(from: providers) else {
            AppLog.log(
                "mount via paste: clipboard has no "
                + "folder/video/file-url provider ("
                + "\(providers.count) item(s), types="
                + providers.flatMap(
                    \.registeredTypeIdentifiers)
                    .joined(separator: ",")
                + ")",
                category: "files", level: .warning)
            toast = .warn("剪贴板里没有文件夹或视频：先在文件 App 长按要挂载的文件夹点「拷贝」，再回来点「粘贴挂载」。")
            return
        }
        MountInPlaceLoader.mount(
            provider: provider, source: "paste") {
            toast = $0
        }
    }

    private func mountRow(_ folder: MountedFolder) -> some View {
        let available = mounts.isAvailable(folder)
        let count = available ? mounts.videos(in: folder).count : 0
        return HStack(spacing: 12) {
            NavigationLink(value: mountedRoute(folder)) {
                HStack(spacing: 12) {
                    Image(systemName: available
                          ? "folder.fill" : "folder.badge.questionmark")
                        .foregroundStyle(available
                                         ? PBTheme.accent : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(folder.name).lineLimit(1)
                        Text(available
                             ? "\(count) 个视频"
                             : "授权失效，移除后重新挂载")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.pbPlain)
            .disabled(!available)
            .accessibilityIdentifier("mount-row-\(folder.name)")

            Button {
                PBHaptics.tap()
                removeTarget = folder
                showRemoveConfirm = true
            } label: {
                Image(systemName: "minus.circle")
                    .foregroundStyle(.red.opacity(0.85))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pbPlain)
            .accessibilityLabel("移除挂载")
            .accessibilityIdentifier("mount-remove-\(folder.name)")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 11)
    }
}

/// Shared drag/paste in-place mount loader, used by
/// the mounted section's paste button and by
/// LocalFilesView's whole-page drop target.
/// In place only: the bookmark is minted
/// synchronously inside the load handler, while the
/// provider's security scope is still valid.
/// isInPlace=false means the system vended a sandbox
/// copy — refused outright, a copy is not a mount.
enum MountInPlaceLoader {
    /// Types a drop/paste candidate may register.
    /// public.file-url is included because Files
    /// copy/drag of a folder frequently registers
    /// only that (no public.folder), and rejecting
    /// it made paste/drop silently do nothing.
    static let acceptedTypes: [UTType] = [
        .folder, .movie, .video, .audiovisualContent,
        .audio, .fileURL,
    ]

    /// loadInPlace preference: the concrete
    /// folder/movie representation first, the
    /// generic file-url only as fallback.
    static let loadPriority: [UTType] = [
        .folder, .movie, .video, .audiovisualContent,
        .audio, .fileURL,
    ]

    static func candidate(
        from providers: [NSItemProvider])
        -> NSItemProvider? {
        providers.first { provider in
            acceptedTypes.contains {
                provider.hasItemConformingToTypeIdentifier(
                    $0.identifier)
            }
        }
    }

    static func mount(
        provider: NSItemProvider, source: String,
        report: @escaping (PBToast) -> Void) {
        let registered = provider
            .registeredTypeIdentifiers
        guard let type = loadPriority.first(where: {
            provider.hasItemConformingToTypeIdentifier(
                $0.identifier)
        }) else {
            AppLog.log(
                "mount via \(source): no mountable type "
                + "registered="
                + registered.joined(separator: ","),
                category: "files", level: .warning)
            report(.warn("拖进来的不是文件夹或视频，没挂载。"))
            return
        }
        AppLog.log(
            "mount via \(source): loading in-place "
            + type.identifier
            + " registered="
            + registered.joined(separator: ","),
            category: "files")
        _ = provider.loadInPlaceFileRepresentation(
            forTypeIdentifier: type.identifier
        ) { url, isInPlace, error in
            func fail(_ message: String) {
                AppLog.log(
                    "mount via \(source) failed: "
                    + message,
                    category: "files", level: .warning)
                DispatchQueue.main.async {
                    PBHaptics.warning()
                    report(.warn(message))
                }
            }
            AppLog.log(
                "mount via \(source): loaded type="
                + type.identifier
                + " isInPlace=\(isInPlace) name="
                + (url?.lastPathComponent ?? "none")
                + " error="
                + (error?.localizedDescription
                   ?? "none"),
                category: "files")
            guard let url, error == nil else {
                fail("没挂载上：系统没把文件夹交过来（\(error?.localizedDescription ?? "无地址")）。")
                return
            }
            guard isInPlace else {
                fail("没挂载上：系统只给了拷贝、没给原地授权，拷贝不算挂载。换在文件 App 里长按文件夹用 PlayBox+ 打开试试。")
                return
            }
            let scoped = url
                .startAccessingSecurityScopedResource()
            let isDirectory = (try? url.resourceValues(
                forKeys: [.isDirectoryKey]))?
                .isDirectory == true
            // file-url fallback can carry any file;
            // only folders and media mount.
            guard isDirectory
                || MountedFolderStore.mediaExtensions
                    .contains(
                        url.pathExtension.lowercased())
            else {
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
                fail("没挂载上：「\(url.lastPathComponent)」不是文件夹或视频。")
                return
            }
            let bookmark = try? url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil)
            let name = url.lastPathComponent
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
            guard let bookmark else {
                fail("没挂载上：「\(name)」的原地授权书签生成失败。")
                return
            }
            DispatchQueue.main.async {
                if let mountError = MountedFolderStore
                    .shared.add(
                        bookmarkData: bookmark,
                        name: name) {
                    PBHaptics.warning()
                    report(.warn(mountError))
                } else {
                    PBHaptics.success()
                    report(.ok("已挂载「\(name)」"))
                }
            }
        }
    }
}

/// Videos inside one mounted folder (recursive). Tap plays
/// in place; the mount's security scope stays open in the
/// store, so playback keeps access.
struct MountedFolderDetailView: View {
    let folder: MountedFolder
    @ObservedObject private var mounts = MountedFolderStore.shared
    @EnvironmentObject private var store: TaskStore
    @State private var videos: [URL] = []
    @State private var playURL: URL?
    @State private var trimURL: URL?
    @State private var searchText = ""

    private var filtered: [URL] {
        guard !searchText.isEmpty else { return videos }
        return videos.filter {
            $0.lastPathComponent.localizedCaseInsensitiveContains(
                searchText)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if videos.isEmpty {
                    Text("这个文件夹里没有可播放的视频。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 16)
                } else {
                    ForEach(filtered, id: \.self) { url in
                        videoRow(url)
                        Divider()
                            .overlay(Color.white.opacity(0.12))
                            .padding(.leading, 20)
                    }
                }
            }
            .padding(.bottom, 6 + PBLayout.tabClearance)
        }
        .navigationTitle(folder.name)
        .pbGlassBar(.navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索视频")
        .pbGlassBackground()
        .refreshable { reload() }
        .onAppear { reload() }
        .fullScreenCover(item: playItemBinding) { item in
            PlayerView(url: item.url,
                       title: item.url.lastPathComponent)
        }
        .sheet(item: trimItemBinding) { item in
            VideoTrimView(
                sourceURL: item.url,
                folder: folder,
                downloadsDirectory: store.downloadsDirectory)
        }
    }

    private struct PlayItem: Identifiable {
        let url: URL
        var id: String { url.absoluteString }
    }

    private var playItemBinding: Binding<PlayItem?> {
        Binding(get: { playURL.map(PlayItem.init) },
                set: { playURL = $0?.url })
    }

    private var trimItemBinding: Binding<PlayItem?> {
        Binding(get: { trimURL.map(PlayItem.init) },
                set: { trimURL = $0?.url })
    }

    private func videoRow(_ url: URL) -> some View {
        HStack(spacing: 4) {
            Button {
                PBHaptics.tap()
                playURL = url
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "film")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(url.lastPathComponent).lineLimit(2)
                        Text(subtitle(url))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "play.circle")
                        .foregroundStyle(PBTheme.accent)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.pbPlain)
            .accessibilityIdentifier(
                "mount-video-\(url.lastPathComponent)")

            // Simple trim entry, mp4/mov/m4v only: those are
            // the containers AVAssetExportSession can write;
            // mkv/avi/audio rows get no scissors rather than
            // an export that can only fail.
            if VideoTrimLogic.isTrimmable(
                fileExtension: url.pathExtension) {
                Button {
                    PBHaptics.tap()
                    trimURL = url
                } label: {
                    Image(systemName: "scissors")
                        .foregroundStyle(PBTheme.accent)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pbPlain)
                .accessibilityLabel("剪辑视频")
                .accessibilityIdentifier(
                    "mount-trim-\(url.lastPathComponent)")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 11)
    }

    private func subtitle(_ url: URL) -> String {
        let size = Int64((try? url.resourceValues(
            forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        let sizeText = ByteCountFormatter.string(
            fromByteCount: size, countStyle: .file)
        let relative = mounts.relativePath(of: url, in: folder)
        let dir = (relative as NSString).deletingLastPathComponent
        return dir.isEmpty ? sizeText : "\(dir) · \(sizeText)"
    }

    private func reload() {
        // Re-resolve by id: the store's copy may carry a
        // refreshed bookmark.
        let current = mounts.folders.first { $0.id == folder.id }
            ?? folder
        videos = mounts.videos(in: current)
    }
}

