import Foundation

/// 115 网盘 client: cookie / QR login + offline download (server cache)
/// + file list + direct URL, against the user's own account.
///
/// Implemented from public documentation of the 115 web API shapes
/// (offline add_task_url with sign/time, task_lists, webapi files,
/// pickcode download, qrcode login flow as described by public
/// 115driver / py115 / OpenList docs); no third-party code copied.
/// The plaintext routes are used; the encrypted m115 downurl route is
/// deliberately not reimplemented, so direct-link fetching may fail
/// for some accounts/files — errors say so plainly. See docs/CLOUD.md.
///
/// Privacy: UID/CID/SEID/KID live only in the Keychain, are never
/// logged and never shown back in the UI.
@MainActor
final class Pan115Client: ObservableObject {
    static let shared = Pan115Client()

    @Published private(set) var isLoggedIn: Bool
    @Published private(set) var accountLabel: String?

    /// One fixed UA for every request: 115 direct links are bound to
    /// the User-Agent used to request them, so playback/download must
    /// send exactly this UA too.
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
        + "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36 115Browser/27.0.5.7"

    private let session = URLSession.shared

    private init() {
        isLoggedIn = KeychainStore.get("pan115.uid") != nil
            && KeychainStore.get("pan115.cid") != nil
            && KeychainStore.get("pan115.seid") != nil
        accountLabel = UserDefaults.standard.string(forKey: "pan115.accountLabel")
    }

    enum Pan115Error: LocalizedError {
        case notLoggedIn
        case server(String)
        case captchaRequired(String)
        case reloginRequired(String)
        case emptyResponse(String)

        var errorDescription: String? {
            switch self {
            case .notLoggedIn:
                return "尚未登录 115，请先登录 115 账号"
            case .server(let message):
                return message
            case .captchaRequired(let message):
                return "115 要求验证码验证：\(message)。请先到 115 官方网页/App 完成验证，再回来重试（不要连续点提交）"
            case .reloginRequired(let message):
                return "115 登录已失效（\(message)），请重新登录（Cookie 的签发端需与网页端一致）"
            case .emptyResponse(let what):
                return "115 返回为空（\(what)），可能配额已满、链接被拒绝，或私有接口已变化"
            }
        }
    }

    // MARK: - Login (cookie paste)

    /// Accepts a whole pasted cookie string and extracts UID/CID/SEID/KID.
    func login(cookieText: String) async throws {
        let fields = Self.extractCookieFields(cookieText)
        try await login(uid: fields["UID"] ?? "", cid: fields["CID"] ?? "",
                        seid: fields["SEID"] ?? "", kid: fields["KID"] ?? "")
    }

    func login(uid: String, cid: String, seid: String, kid: String = "") async throws {
        let uid = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        let cid = cid.trimmingCharacters(in: .whitespacesAndNewlines)
        let seid = seid.trimmingCharacters(in: .whitespacesAndNewlines)
        let kid = kid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uid.isEmpty, !cid.isEmpty, !seid.isEmpty else {
            throw Pan115Error.server("Cookie 不完整：需要 UID、CID、SEID 三项（KID 有则一并粘贴）")
        }
        KeychainStore.set(uid, forKey: "pan115.uid")
        KeychainStore.set(cid, forKey: "pan115.cid")
        KeychainStore.set(seid, forKey: "pan115.seid")
        KeychainStore.set(kid.isEmpty ? nil : kid, forKey: "pan115.kid")
        do {
            try await validateLogin()
        } catch {
            logout()
            throw error
        }
        isLoggedIn = true
        setAccountLabel(uid: uid)
    }

    func logout() {
        for key in ["pan115.uid", "pan115.cid", "pan115.seid", "pan115.kid"] {
            KeychainStore.set(nil, forKey: key)
        }
        UserDefaults.standard.removeObject(forKey: "pan115.accountLabel")
        accountLabel = nil
        isLoggedIn = false
    }

    nonisolated static func extractCookieFields(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for part in text.split(whereSeparator: { $0 == ";" || $0 == "\n" }) {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespaces).uppercased()
            let value = pair[1].trimmingCharacters(in: .whitespaces)
            if ["UID", "CID", "SEID", "KID"].contains(key), !value.isEmpty {
                result[key] = value
            }
        }
        return result
    }

    // MARK: - Login (QR code, web app)

    struct QRSession {
        let uid: String
        let time: String
        let sign: String
        let qrContent: String
    }

    func startQRLogin() async throws -> QRSession {
        let json = try await getJSON(
            "https://qrcodeapi.115.com/api/1.0/web/1.0/token", authenticated: false)
        let data = json["data"] as? [String: Any] ?? [:]
        guard let uid = Self.stringValue(data["uid"]), !uid.isEmpty,
              let sign = Self.stringValue(data["sign"]), !sign.isEmpty else {
            throw Pan115Error.emptyResponse("获取扫码凭证")
        }
        return QRSession(
            uid: uid,
            time: Self.stringValue(data["time"]) ?? "",
            sign: sign,
            qrContent: Self.stringValue(data["qrcode"]) ?? uid)
    }

    /// Returns 2 when confirmed, negative when cancelled/expired,
    /// anything else means keep waiting.
    func qrLoginStatus(_ qr: QRSession) async throws -> Int {
        let encodedSign = qr.sign.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? qr.sign
        let json = try await getJSON(
            "https://qrcodeapi.115.com/get/status/?uid=\(qr.uid)&time=\(qr.time)&sign=\(encodedSign)",
            authenticated: false)
        let data = json["data"] as? [String: Any] ?? [:]
        return Self.intValue(data["status"]) ?? 0
    }

    func finishQRLogin(_ qr: QRSession) async throws {
        let json = try await postForm(
            "https://passportapi.115.com/app/1.0/web/1.0/login/qrcode",
            fields: ["account": qr.uid, "app": "web"], authenticated: false)
        let data = json["data"] as? [String: Any] ?? [:]
        let cookie = data["cookie"] as? [String: Any] ?? [:]
        guard let uid = Self.stringValue(cookie["UID"]),
              let cid = Self.stringValue(cookie["CID"]),
              let seid = Self.stringValue(cookie["SEID"]) else {
            throw Pan115Error.server(Self.errorMessage(json, fallback: "扫码登录换取凭证失败"))
        }
        KeychainStore.set(uid, forKey: "pan115.uid")
        KeychainStore.set(cid, forKey: "pan115.cid")
        KeychainStore.set(seid, forKey: "pan115.seid")
        KeychainStore.set(Self.stringValue(cookie["KID"]), forKey: "pan115.kid")
        isLoggedIn = true
        if let name = Self.stringValue(data["user_name"]), !name.isEmpty {
            accountLabel = name
            UserDefaults.standard.set(name, forKey: "pan115.accountLabel")
        } else {
            setAccountLabel(uid: uid)
        }
    }

    // MARK: - Offline download

    /// Adds one magnet/ed2k/http link to 115 offline download.
    /// Returns the cloud task id (info_hash when known, otherwise the
    /// link itself, which task-list polling matches on) and name.
    func submitOffline(url: String, preferredName: String) async throws -> (taskID: String, name: String) {
        let link = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !link.isEmpty else { throw Pan115Error.server("链接为空") }
        let space = try await offlineSpace()
        var fields: [String: String] = [
            "url": link,
            "sign": space.sign,
            "time": space.time,
            "wp_path_id": "0",
            "savepath": "",
        ]
        if let uid = space.uid { fields["uid"] = uid }
        let json = try await postForm(
            "https://115.com/web/lixian/?ct=lixian&ac=add_task_url", fields: fields)
        try Self.checkState(json, what: "添加 115 离线任务")
        let name = preferredName.isEmpty ? link : preferredName
        if let hash = Self.stringValue(json["info_hash"]), !hash.isEmpty {
            return (hash, name)
        }
        // Reconcile against the task list by url.
        if let snapshot = try? await offlineTask(taskID: link) {
            return (snapshot.cloudTaskID, snapshot.name.isEmpty ? name : snapshot.name)
        }
        return (link, name)
    }

    func offlineTask(taskID: String) async throws -> CloudTaskSnapshot? {
        for page in 1...3 {
            let json = try await getJSON(
                "https://lixian.115.com/lixian/?ct=lixian&ac=task_lists&page=\(page)")
            try Self.checkState(json, what: "查询 115 离线任务")
            let tasks = json["tasks"] as? [[String: Any]] ?? []
            if let item = tasks.first(where: {
                Self.stringValue($0["info_hash"]) == taskID
                    || Self.stringValue($0["url"]) == taskID
            }) {
                return Self.parseTask(item)
            }
            if tasks.isEmpty { break }
        }
        return nil
    }

    // MARK: - Result files / direct URL

    func resultFiles(for task: DownloadTask) async throws -> [CloudFileItem] {
        if let resultID = task.cloudResultFileID, !resultID.isEmpty, resultID != "0" {
            let listed = try await flattenFiles(cid: resultID, depth: 0)
            if !listed.isEmpty { return listed }
        }
        // Single-file results: find the file (and its pickcode) by
        // matching name in the root listing.
        let root = try await listFiles(cid: "0")
        return root.filter { !$0.isDir && $0.name == task.title }
    }

    private func flattenFiles(cid: String, depth: Int) async throws -> [CloudFileItem] {
        let items = try await listFiles(cid: cid)
        var result: [CloudFileItem] = []
        for item in items {
            if item.isDir, depth < 3 {
                result += try await flattenFiles(cid: item.fileID, depth: depth + 1)
            } else if !item.isDir {
                result.append(item)
            }
        }
        return result
    }

    /// Lists one folder. fileID carries the pickcode for files (needed
    /// for the direct URL) and the cid for folders.
    func listFiles(cid: String) async throws -> [CloudFileItem] {
        let encoded = cid.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? cid
        let json = try await getJSON(
            "https://webapi.115.com/files?aid=1&cid=\(encoded)&offset=0&limit=1000&show_dir=1&format=json")
        let data = json["data"] as? [[String: Any]] ?? []
        return data.compactMap { item in
            let name = Self.stringValue(item["n"]) ?? ""
            let pickcode = Self.stringValue(item["pc"]) ?? ""
            let fid = Self.stringValue(item["fid"]) ?? ""
            let dirID = Self.stringValue(item["cid"]) ?? ""
            let sha = Self.stringValue(item["sha"]) ?? ""
            // Folder vs file discrimination is fuzzy in public docs:
            // a real file has fid + pickcode/sha; folders have a cid
            // and no pickcode.
            let isDir = pickcode.isEmpty && sha.isEmpty && !dirID.isEmpty && dirID != cid
            if isDir {
                return CloudFileItem(fileID: dirID, name: name, size: 0, isDir: true)
            }
            guard !pickcode.isEmpty else { return nil }
            _ = fid
            return CloudFileItem(
                fileID: pickcode, name: name,
                size: Self.int64Value(item["s"]) ?? 0, isDir: false)
        }
    }

    /// Direct URL via the plaintext pickcode endpoint, plus the UA
    /// header playback/download must reuse (links are UA-bound).
    func downloadURL(file: CloudFileItem) async throws -> (url: URL, headers: [String: String]) {
        let encoded = file.fileID.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? file.fileID
        let json = try await getJSON(
            "https://webapi.115.com/files/download?pickcode=\(encoded)",
            timeout: 10)
        let raw = Self.stringValue(json["file_url"])
            ?? Self.stringValue((json["data"] as? [String: Any])?["file_url"])
            ?? Self.stringValue(json["url"])
            ?? ""
        guard let url = URL(string: raw), url.scheme?.hasPrefix("http") == true else {
            let message = Self.errorMessage(json, fallback: "")
            throw Pan115Error.server(message.isEmpty
                ? "115 直链获取失败：明文接口可能已失效或文件受限，请到 115 官方 App 播放/下载这个文件"
                : "115 直链获取失败：\(message)")
        }
        return (url, ["User-Agent": Self.userAgent])
    }

    func downloadToLocal(
        file: CloudFileItem, downloadsDirectory: URL,
        control: DownloadControl? = nil,
        progress: @escaping @Sendable (DownloadProgressInfo) -> Void = { _ in }
    ) async throws -> URL {
        let (url, headers) = try await downloadURL(file: file)
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        try FileManager.default.createDirectory(at: downloadsDirectory,
                                                withIntermediateDirectories: true)
        let safeName = file.name.replacingOccurrences(of: "/", with: "_")
        var destination = downloadsDirectory.appendingPathComponent(safeName)
        if FileManager.default.fileExists(atPath: destination.path) {
            let base = (safeName as NSString).deletingPathExtension
            let ext = (safeName as NSString).pathExtension
            destination = downloadsDirectory.appendingPathComponent(
                ext.isEmpty ? "\(base)-115" : "\(base)-115.\(ext)")
        }
        try await CloudFileDownloader.download(
            request: request, to: destination,
            expectedSize: file.size, control: control,
            progress: progress)
        return destination
    }

    // MARK: - HTTP plumbing

    private var cookieHeader: String? {
        guard let uid = KeychainStore.get("pan115.uid"),
              let cid = KeychainStore.get("pan115.cid"),
              let seid = KeychainStore.get("pan115.seid") else { return nil }
        var parts = ["UID=\(uid)", "CID=\(cid)", "SEID=\(seid)"]
        if let kid = KeychainStore.get("pan115.kid") {
            parts.append("KID=\(kid)")
        }
        return parts.joined(separator: "; ")
    }

    private func makeRequest(_ urlString: String, authenticated: Bool) throws -> URLRequest {
        guard let url = URL(string: urlString) else {
            throw Pan115Error.server("接口地址无效")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://115.com/?cid=0&offset=0&mode=wangpan",
                         forHTTPHeaderField: "Referer")
        if authenticated {
            guard let cookie = cookieHeader else { throw Pan115Error.notLoggedIn }
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        return request
    }

    private func getJSON(_ urlString: String,
                         authenticated: Bool = true,
                         timeout: TimeInterval = 30) async throws -> [String: Any] {
        var request = try makeRequest(urlString, authenticated: authenticated)
        request.timeoutInterval = timeout
        request.httpMethod = "GET"
        return try await send(request)
    }

    private func postForm(_ urlString: String, fields: [String: String],
                          authenticated: Bool = true) async throws -> [String: Any] {
        var request = try makeRequest(urlString, authenticated: authenticated)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded",
                         forHTTPHeaderField: "Content-Type")
        request.httpBody = fields.map { key, value in
            "\(Self.formEncode(key))=\(Self.formEncode(value))"
        }.joined(separator: "&").data(using: .utf8)
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if status >= 400 {
            let message = Self.errorMessage(json, fallback: "")
            throw Self.classify(message: message.isEmpty ? "HTTP \(status)" : message)
        }
        return json
    }

    private func offlineSpace() async throws -> (sign: String, time: String, uid: String?) {
        let json = try await getJSON("https://115.com/?ct=offline&ac=space")
        try Self.checkState(json, what: "获取 115 离线参数")
        guard let sign = Self.stringValue(json["sign"]), !sign.isEmpty,
              let time = Self.stringValue(json["time"]), !time.isEmpty else {
            throw Pan115Error.emptyResponse("获取 115 离线参数 sign/time")
        }
        return (sign, time, Self.stringValue(json["uid"]))
    }

    private func validateLogin() async throws {
        _ = try await offlineSpace()
    }

    private func setAccountLabel(uid: String) {
        let masked = uid.count > 6
            ? "115 账号 \(uid.prefix(3))****\(uid.suffix(3))" : "115 账号"
        accountLabel = masked
        UserDefaults.standard.set(masked, forKey: "pan115.accountLabel")
    }

    // MARK: - Parsing helpers (flexible string/number fields)

    private static func parseTask(_ item: [String: Any]) -> CloudTaskSnapshot {
        let statusCode = intValue(item["status"]) ?? 1
        let percent = doubleValue(item["percentDone"]) ?? 0
        let status: TaskStatus
        let statusText: String
        switch statusCode {
        case 2:
            status = .completed; statusText = "115 云端已完成"
        case -1:
            status = .failed; statusText = "115 云端下载失败"
        case 0:
            status = .downloading; statusText = "115 云端分配中"
        default:
            status = .downloading
            statusText = percent > 0
                ? "115 云端下载中 \(Int(percent))%" : "115 云端下载中"
        }
        let fileID = stringValue(item["file_id"])
        return CloudTaskSnapshot(
            cloudTaskID: stringValue(item["info_hash"]) ?? stringValue(item["url"]) ?? "",
            name: stringValue(item["name"]) ?? "",
            totalSize: int64Value(item["size"]) ?? 0,
            progress: statusCode == 2 ? 1 : min(max(percent / 100, 0), 1),
            status: status,
            statusText: statusText,
            resultFileID: (fileID?.isEmpty == false && fileID != "0") ? fileID : nil,
            resultIsDir: true)
    }

    private static func checkState(_ json: [String: Any], what: String) throws {
        if let state = json["state"] as? Bool, !state {
            throw classify(message: errorMessage(json, fallback: "\(what)失败"))
        }
        if let errno = intValue(json["errno"]), errno != 0 {
            throw classify(message: errorMessage(
                json, fallback: "\(what)失败（errno \(errno)）"))
        }
    }

    private static func classify(message: String) -> Pan115Error {
        let lower = message.lowercased()
        if lower.contains("captcha") || message.contains("验证码")
            || message.contains("人机") || message.contains("滑块") {
            return .captchaRequired(message)
        }
        if message.contains("重新登录") || message.contains("登录超时")
            || lower.contains("errno 99") || lower.contains("990001") {
            return .reloginRequired(message)
        }
        return .server(message)
    }

    private static func errorMessage(_ json: [String: Any], fallback: String) -> String {
        for key in ["error_msg", "error", "msg", "message"] {
            if let value = json[key] as? String,
               !value.trimmingCharacters(in: .whitespaces).isEmpty {
                return value
            }
        }
        return fallback
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private static func int64Value(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return number.int64Value }
        if let string = value as? String { return Int64(string) }
        return nil
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }

    private static func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
