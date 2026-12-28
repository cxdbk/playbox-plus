import Foundation

/// GuangYaPan （光鸭云盘） client: SMS login + offline download (server cache)
/// + file list + direct download URL, against the user's own account.
///
/// Protocol facts (endpoints, payload keys, headers) were implemented from
/// public documentation of the GuangYaPan web API as described by the
/// OpenList GuangYaPan driver docs and the `guangyapan` Python package;
/// no third-party code was copied. See docs/CLOUD.md.
///
/// Privacy: access/refresh tokens live only in the Keychain and are never
/// logged. The phone number and SMS code are entered in-app by the user
/// and sent only to account.guangyapan.com.
@MainActor
final class GuangYaClient: ObservableObject {
    static let shared = GuangYaClient()

    @Published private(set) var isLoggedIn: Bool
    @Published private(set) var accountLabel: String?

    private let accountBase = URL(string: "https://account.guangyapan.com")!
    private let apiBase = URL(string: "https://api.guangyapan.com")!
    private let session = URLSession.shared

    /// Public web client id used by GuangYa's own web login. Editable in
    /// the login page in case GuangYa rotates it.
    var clientID: String {
        get {
            let stored = UserDefaults.standard.string(forKey: "guangya.clientID")?
                .trimmingCharacters(in: .whitespaces) ?? ""
            return stored.isEmpty ? "aMe-8VSlkrbQXpUR" : stored
        }
        set {
            UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespaces),
                                      forKey: "guangya.clientID")
        }
    }

    /// 32-hex device id, generated once and persisted (not a secret).
    private var deviceID: String {
        if let stored = UserDefaults.standard.string(forKey: "guangya.deviceID"),
           stored.count == 32 {
            return stored
        }
        let generated = (0..<16).map { _ in
            String(format: "%02x", UInt8.random(in: 0...255))
        }.joined()
        UserDefaults.standard.set(generated, forKey: "guangya.deviceID")
        return generated
    }

    private var accessToken: String? { KeychainStore.get("guangya.accessToken") }
    private var refreshToken: String? { KeychainStore.get("guangya.refreshToken") }
    private var captchaToken: String?
    private var verificationID: String?
    /// In-flight token refresh, shared by concurrent callers so a
    /// burst of requests after expiry refreshes once instead of
    /// stampeding /v1/auth/token (v1.8 intermittent-error fix).
    private var refreshTask: Task<Void, Error>?
    /// Signed play/download URLs cached per file for 10 minutes:
    /// re-tapping a video (or play after download) must not pay
    /// the signed-URL round trip again (v1.8 slow-start fix).
    private var signedURLCache: [String: (url: URL, at: Date)] = [:]

    private init() {
        isLoggedIn = KeychainStore.get("guangya.accessToken") != nil
            || KeychainStore.get("guangya.refreshToken") != nil
        accountLabel = UserDefaults.standard.string(forKey: "guangya.accountLabel")
    }

    enum GuangYaError: LocalizedError {
        case notLoggedIn
        case server(String)
        case captchaRequired(String)
        case emptyResponse(String)

        var errorDescription: String? {
            switch self {
            case .notLoggedIn:
                return "尚未登录光鸭云盘，请先登录光鸭账号"
            case .server(let message):
                return message
            case .captchaRequired(let message):
                return "光鸭要求人机验证：\(message)。可稍后重试，或改用粘贴 Token 登录"
            case .emptyResponse(let what):
                return "光鸭返回为空（\(what)），可能配额已满或链接被拒绝"
            }
        }
    }

    struct OfflineTaskInfo: Identifiable {
        var id: String { taskID }
        let taskID: String
        let fileName: String
        let totalSize: Int64
        /// 0 等待中 / 1 进行中 / 2 已完成 / 3 重试中 / 4 进行中 / 5 部分完成或添加失败
        let status: Int
        let progress: Int
        let fileID: String
        let isDir: Bool

        var statusLabel: String {
            switch status {
            case 0: return "云端排队中"
            case 1, 4: return progress > 0 ? "云端下载中 \(progress)%" : "云端下载中"
            case 2: return "云端已完成"
            case 3: return "云端重试中"
            case 5: return "部分完成或添加失败"
            default: return "云端状态 \(status)"
            }
        }

        var isFinished: Bool { status == 2 || status == 5 }
    }

    struct CloudFile: Identifiable {
        var id: String { fileID }
        let fileID: String
        let name: String
        let size: Int64
        let isDir: Bool
        /// Optional metadata when the list payload carries it
        /// (key names vary; parsed defensively, may be nil).
        var modifiedAt: Date? = nil
        var coverURL: URL? = nil
        var durationSeconds: Int? = nil

        var isAVPlayerPlayable: Bool {
            ["mp4", "m4v", "mov", "mp3", "m4a", "aac", "wav"]
                .contains((name as NSString).pathExtension.lowercased())
        }
        var isMedia: Bool {
            ["mp4", "m4v", "mov", "mkv", "avi", "rmvb", "rm", "flv", "wmv", "ts", "m2ts", "webm", "mpg", "mpeg", "vob", "asf", "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus"]
                .contains((name as NSString).pathExtension.lowercased())
        }
    }

    // MARK: - Login

    /// Step 1: initialise captcha token, then request the SMS code.
    func sendSMSCode(phone: String) async throws {
        let normalized = Self.normalizePhone(phone)
        guard normalized.contains(" ") || normalized.hasPrefix("+") else {
            throw GuangYaError.server("手机号格式不正确")
        }
        try await initCaptchaToken(phone: normalized, force: false)
        do {
            verificationID = try await requestVerificationID(phone: normalized)
        } catch let error as GuangYaError {
            // Captcha token may have expired; refresh once and retry.
            if case .captchaRequired = error {
                try await initCaptchaToken(phone: normalized, force: true)
                verificationID = try await requestVerificationID(phone: normalized)
            } else {
                throw error
            }
        }
    }

    /// Steps 2+3: verify the SMS code, then sign in and store tokens.
    func login(phone: String, code: String) async throws {
        let normalized = Self.normalizePhone(phone)
        let trimmedCode = code.trimmingCharacters(in: .whitespaces)
        guard !trimmedCode.isEmpty else {
            throw GuangYaError.server("请输入短信验证码")
        }
        if verificationID == nil {
            // App may have been restarted between send and login.
            try await sendSMSCode(phone: phone)
            throw GuangYaError.server("验证码已重新发送，请填新收到的验证码再登录")
        }
        let verify = try await accountPost("/v1/auth/verification/verify", body: [
            "verification_id": verificationID ?? "",
            "verification_code": trimmedCode,
            "client_id": clientID,
        ])
        guard let verificationToken = verify["verification_token"] as? String,
              !verificationToken.isEmpty else {
            throw GuangYaError.server(Self.accountErrorMessage(verify, fallback: "验证码校验失败"))
        }
        let signin = try await accountPost("/v1/auth/signin", body: [
            "verification_code": trimmedCode,
            "verification_token": verificationToken,
            "username": normalized,
            "client_id": clientID,
        ])
        try storeTokens(from: signin)
        verificationID = nil
        captchaToken = nil
        setAccountLabel(phone: normalized)
        try await validateToken()
    }

    /// Fallback: paste tokens obtained elsewhere (e.g. web session).
    func loginWithTokens(accessToken: String, refreshToken: String) async throws {
        let access = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let refresh = refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !access.isEmpty || !refresh.isEmpty else {
            throw GuangYaError.server("请至少粘贴 access_token 或 refresh_token")
        }
        KeychainStore.set(access.isEmpty ? nil : access, forKey: "guangya.accessToken")
        KeychainStore.set(refresh.isEmpty ? nil : refresh, forKey: "guangya.refreshToken")
        do {
            if access.isEmpty {
                try await refreshAccessToken()
            }
            try await validateToken()
        } catch {
            logout()
            throw error
        }
        isLoggedIn = true
        setAccountLabel(phone: nil)
    }

    func logout() {
        KeychainStore.set(nil, forKey: "guangya.accessToken")
        KeychainStore.set(nil, forKey: "guangya.refreshToken")
        UserDefaults.standard.removeObject(forKey: "guangya.accountLabel")
        accountLabel = nil
        isLoggedIn = false
        verificationID = nil
        captchaToken = nil
        signedURLCache.removeAll()
    }

    // MARK: - Offline download (server cache)

    /// Resolve a magnet/ed2k/http link and create a cloud offline task.
    /// Returns the cloud task id and the resolved display name.
    func submitOffline(url: String, preferredName: String) async throws -> (taskID: String, name: String) {
        let link = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !link.isEmpty else { throw GuangYaError.server("链接为空") }

        let resolve = try await apiPost("/cloudcollection/v1/resolve_res", body: ["url": link])
        try Self.checkSuccess(resolve, what: "解析链接")
        let data = resolve["data"] as? [String: Any] ?? [:]
        let btInfo = data["btResInfo"] as? [String: Any]
        let taskURL = (data["url"] as? String)?.trimmingCharacters(in: .whitespaces)
        let resolvedName = (btInfo?["fileName"] as? String)?.trimmingCharacters(in: .whitespaces)
        let name = [preferredName, resolvedName ?? ""]
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? "offline_download"

        var body: [String: Any] = [
            "url": (taskURL?.isEmpty == false ? taskURL! : link),
            "parentId": "",
            "newName": name,
        ]
        if let subfiles = btInfo?["subfiles"] as? [[String: Any]], !subfiles.isEmpty {
            body["fileIndexes"] = subfiles.enumerated().map { index, file in
                Self.intValue(file["fileIndex"]) ?? index
            }
        }
        let create = try await apiPost("/cloudcollection/v1/create_task", body: body)
        try Self.checkSuccess(create, what: "创建云端任务")
        let createData = create["data"] as? [String: Any] ?? [:]
        guard let taskID = createData["taskId"] as? String, !taskID.isEmpty else {
            throw GuangYaError.emptyResponse("创建云端任务")
        }
        return (taskID, name)
    }

    func offlineTask(taskID: String) async throws -> OfflineTaskInfo? {
        let resp = try await apiPost("/cloudcollection/v1/list_task", body: [
            "taskIds": [taskID],
            "pageSize": 10,
        ])
        try Self.checkSuccess(resp, what: "查询云端任务")
        let data = resp["data"] as? [String: Any] ?? [:]
        let list = data["list"] as? [[String: Any]] ?? []
        guard let item = list.first(where: { ($0["taskId"] as? String) == taskID })
                ?? list.first else {
            return nil
        }
        return Self.parseOfflineTask(item)
    }

    func recentOfflineTasks() async throws -> [OfflineTaskInfo] {
        let resp = try await apiPost("/cloudcollection/v1/list_task", body: ["pageSize": 50])
        try Self.checkSuccess(resp, what: "查询云端任务")
        let data = resp["data"] as? [String: Any] ?? [:]
        let list = data["list"] as? [[String: Any]] ?? []
        return list.map(Self.parseOfflineTask)
    }

    // MARK: - Files

    func listFiles(parentID: String) async throws -> [CloudFile] {
        var files: [CloudFile] = []
        for page in 0..<20 {
            let resp = try await apiPost("/userres/v1/file/get_file_list", body: [
                "parentId": parentID,
                "page": page,
                "pageSize": 100,
                "orderBy": 3,
                "sortType": 1,
            ], timeout: 15, retryTransient: true)
            try Self.checkSuccess(resp, what: "列出云端文件")
            let data = resp["data"] as? [String: Any] ?? [:]
            let list = data["list"] as? [[String: Any]] ?? []
            files += list.compactMap { item in
                guard let fileID = item["fileId"] as? String, !fileID.isEmpty else { return nil }
                return CloudFile(
                    fileID: fileID,
                    name: item["fileName"] as? String ?? fileID,
                    size: Self.int64Value(item["fileSize"]) ?? 0,
                    isDir: (Self.intValue(item["resType"]) ?? 0) == 2,
                    modifiedAt: Self.dateValue(item),
                    coverURL: Self.coverValue(item),
                    durationSeconds: Self.intValue(item["duration"])
                        ?? Self.intValue(item["videoDuration"])
                )
            }
            if list.count < 100 { break }
            if let total = Self.intValue(data["total"]), files.count >= total { break }
        }
        return files
    }

    /// Direct (signed) download/play URL for a cloud file.
    /// v1.8 slow-start fix: the two documented path spellings used
    /// to be tried *sequentially* (8s timeout each), so a slow 404
    /// on the first spelling delayed playback by seconds. They now
    /// race in parallel and the first success wins; results are
    /// cached for 10 minutes so re-tapping the same video starts
    /// immediately.
    func downloadURL(fileID: String) async throws -> URL {
        if let cached = signedURLCache[fileID],
           Date().timeIntervalSince(cached.at) < 600 {
            return cached.url
        }
        let paths = ["/userres/v1/get_res_download_url",
                     "/nd.bizuserres.s/v1/get_res_download_url"]
        let url = try await withThrowingTaskGroup(of: URL.self) { group in
            for path in paths {
                group.addTask { @MainActor in
                    let resp = try await self.apiPost(
                        path, body: ["fileId": fileID],
                        timeout: 8, retryTransient: true)
                    let data = resp["data"] as? [String: Any] ?? [:]
                    let raw = (data["signedURL"] as? String)
                        ?? (data["downloadUrl"] as? String) ?? ""
                    guard let url = URL(string: raw),
                          url.scheme?.hasPrefix("http") == true else {
                        throw GuangYaError.emptyResponse("获取直链")
                    }
                    return url
                }
            }
            var lastError: Error?
            while let result = await group.nextResult() {
                switch result {
                case .success(let url):
                    group.cancelAll()
                    return url
                case .failure(let error):
                    lastError = error
                }
            }
            throw lastError ?? GuangYaError.emptyResponse("获取直链")
        }
        signedURLCache[fileID] = (url, Date())
        return url
    }

    /// Download a cloud file into Documents/Downloads via its direct URL.
    func downloadToLocal(
        file: CloudFile, downloadsDirectory: URL,
        control: DownloadControl? = nil,
        progress: @escaping @Sendable (DownloadProgressInfo) -> Void = { _ in }
    ) async throws -> URL {
        let url = try await downloadURL(fileID: file.fileID)
        try FileManager.default.createDirectory(at: downloadsDirectory,
                                                withIntermediateDirectories: true)
        let safeName = CloudFileDownloader.safeFileName(file.name)
        var destination = downloadsDirectory.appendingPathComponent(safeName)
        if FileManager.default.fileExists(atPath: destination.path) {
            let base = (safeName as NSString).deletingPathExtension
            let ext = (safeName as NSString).pathExtension
            destination = downloadsDirectory.appendingPathComponent(
                ext.isEmpty ? "\(base)-guangya" : "\(base)-guangya.\(ext)")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        // Landing may uniquify/relocate: return the
        // actual path, not the intended destination.
        return try await CloudFileDownloader.download(
            request: request, to: destination,
            expectedSize: file.size, control: control,
            progress: progress)
    }

    // MARK: - File management (v1.7 drive grid)
    //
    // Endpoint shapes from public documentation of the GuangYaPan
    // web API (OpenList/AList GuangYaPan driver docs and the
    // `guangyapan` package docs): rename/delete/move live under
    // /nd.bizuserres.s/v1/file/, create_dir under /userres/v1/file/.
    // NOT yet verified against a real account in this app: payload
    // key spellings follow the documented convention (fileId /
    // fileIds / parentId / newName / dirName), both path spellings
    // are tried, and any non-success msg is surfaced as an error —
    // never reported as success. Delete/move may run as async
    // server tasks (taskId in data); callers refresh the listing
    // afterwards to confirm the result.

    func renameFile(fileID: String, newName: String) async throws {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw GuangYaError.server("新名称不能为空")
        }
        try await fileOp(paths: ["/nd.bizuserres.s/v1/file/rename",
                                 "/userres/v1/file/rename"],
                         body: ["fileId": fileID, "newName": name],
                         what: "重命名")
    }

    func deleteFiles(fileIDs: [String]) async throws {
        guard !fileIDs.isEmpty else { return }
        try await fileOp(paths: ["/nd.bizuserres.s/v1/file/delete_file",
                                 "/userres/v1/file/delete_file"],
                         body: ["fileIds": fileIDs],
                         what: "删除")
    }

    func moveFiles(fileIDs: [String], toParentID: String) async throws {
        guard !fileIDs.isEmpty else { return }
        try await fileOp(paths: ["/nd.bizuserres.s/v1/file/move_file",
                                 "/userres/v1/file/move_file"],
                         body: ["fileIds": fileIDs,
                                "parentId": toParentID],
                         what: "移动")
    }

    func createDirectory(name: String, parentID: String) async throws {
        let dirName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dirName.isEmpty else {
            throw GuangYaError.server("文件夹名称不能为空")
        }
        try await fileOp(paths: ["/userres/v1/file/create_dir",
                                 "/nd.bizuserres.s/v1/file/create_dir"],
                         body: ["dirName": dirName,
                                "parentId": parentID,
                                "failIfNameExist": true],
                         what: "新建文件夹")
    }

    /// Try each documented path spelling; succeed only on an
    /// explicit success envelope, otherwise throw the server msg.
    private func fileOp(paths: [String], body: [String: Any],
                        what: String) async throws {
        var lastError: Error?
        for path in paths {
            do {
                let resp = try await apiPost(path, body: body, timeout: 20)
                try Self.checkSuccess(resp, what: what)
                return
            } catch {
                lastError = error
            }
        }
        throw lastError ?? GuangYaError.emptyResponse(what)
    }

    // MARK: - HTTP plumbing

    private func accountHeaders() -> [String: String] {
        [
            "Accept": "application/json, text/plain, */*",
            "Content-Type": "application/json",
            "X-Device-Model": "chrome%2F147.0.0.0",
            "X-Device-Name": "PC-Chrome",
            "X-Device-Sign": "wdi10.\(deviceID)",
            "X-Net-Work-Type": "NONE",
            "X-OS-Version": "MacIntel",
            "X-Platform-Version": "1",
            "X-Protocol-Version": "301",
            "X-Provider-Name": "NONE",
            "X-SDK-Version": "9.0.2",
            "X-Client-Id": clientID,
            "X-Client-Version": "0.0.1",
            "X-Device-Id": deviceID,
        ]
    }

    private func accountPost(_ path: String, body: [String: Any],
                             extraHeaders: [String: String] = [:]) async throws -> [String: Any] {
        var headers = accountHeaders()
        for (key, value) in extraHeaders { headers[key] = value }
        return try await postJSON(base: accountBase, path: path, body: body, headers: headers)
    }

    /// Authenticated API call with the two recoveries that were
    /// missing when entering the drive "sometimes errored" (v1.8):
    /// 1. GuangYa reports an expired access token as HTTP 200 with
    ///    a non-success `msg` envelope, not HTTP 401 — the old code
    ///    only refreshed on 401/403, so the first drive entry after
    ///    token expiry failed until some other call refreshed it.
    ///    Envelope auth errors now refresh once and retry.
    /// 2. Read-only calls (`retryTransient`) retry once after a
    ///    short backoff on network-level failures (timeout / lost
    ///    connection), instead of surfacing a dead error page.
    private func apiPost(_ path: String, body: [String: Any],
                         timeout: TimeInterval = 30,
                         retryTransient: Bool = false) async throws -> [String: Any] {
        if accessToken == nil {
            guard refreshToken != nil else { throw GuangYaError.notLoggedIn }
            try await refreshAccessToken()
        }
        do {
            let resp = try await apiPostOnce(path, body: body, timeout: timeout)
            if Self.isAuthExpiredEnvelope(resp), refreshToken != nil {
                try await refreshAccessToken()
                return try await apiPostOnce(path, body: body, timeout: timeout)
            }
            return resp
        } catch let error as GuangYaError {
            if case .server(let message) = error,
               message.hasPrefix("HTTP 401") || message.hasPrefix("HTTP 403"),
               refreshToken != nil {
                try await refreshAccessToken()
                return try await apiPostOnce(path, body: body, timeout: timeout)
            }
            throw error
        } catch let error as URLError where retryTransient
            && Self.isTransient(error) {
            try? await Task.sleep(nanoseconds: 800_000_000)
            return try await apiPostOnce(path, body: body, timeout: timeout)
        }
    }

    private static func isTransient(_ error: URLError) -> Bool {
        [.timedOut, .networkConnectionLost, .cannotConnectToHost,
         .dnsLookupFailed, .notConnectedToInternet].contains(error.code)
    }

    /// True when the JSON envelope says the access token is no
    /// longer accepted (msg/code spellings vary by endpoint).
    private static func isAuthExpiredEnvelope(_ resp: [String: Any]) -> Bool {
        let msg = ((resp["msg"] as? String) ?? "").lowercased()
        if msg.isEmpty || msg == "success" { return false }
        let markers = ["token", "unauthorized", "未登录", "登录过期",
                       "登陆过期", "请重新登录", "401"]
        return markers.contains { msg.contains($0) }
    }

    private func apiPostOnce(_ path: String, body: [String: Any],
                             timeout: TimeInterval = 30) async throws -> [String: Any] {
        guard let token = accessToken else { throw GuangYaError.notLoggedIn }
        return try await postJSON(base: apiBase, path: path, body: body,
                                  timeout: timeout, headers: [
            "Accept": "application/json, text/plain, */*",
            "Content-Type": "application/json",
            "Authorization": "Bearer \(token)",
            "Did": deviceID,
            "Dt": "4",
        ])
    }

    private func postJSON(base: URL, path: String, body: [String: Any],
                          timeout: TimeInterval = 30,
                          headers: [String: String]) async throws -> [String: Any] {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if status >= 400 {
            let message = Self.accountErrorMessage(json, fallback: "")
            throw GuangYaError.server(message.isEmpty
                ? "HTTP \(status)" : "HTTP \(status)：\(message)")
        }
        return json
    }

    // MARK: - Auth internals

    private func initCaptchaToken(phone: String, force: Bool) async throws {
        if !force, captchaToken != nil { return }
        var extra: [String: String] = [:]
        if let captchaToken { extra["X-Captcha-Token"] = captchaToken }
        let resp = try await accountPost("/v1/shield/captcha/init", body: [
            "client_id": clientID,
            "action": "POST:/v1/auth/verification",
            "device_id": deviceID,
            "meta": [
                "username": phone,
                "phone_number": phone,
                "VERIFICATION_PHONE": phone,
            ],
        ], extraHeaders: extra)
        guard let token = resp["captcha_token"] as? String, !token.isEmpty else {
            throw GuangYaError.captchaRequired(
                Self.accountErrorMessage(resp, fallback: "初始化验证码失败"))
        }
        captchaToken = token
    }

    private func requestVerificationID(phone: String) async throws -> String {
        var extra: [String: String] = [:]
        if let captchaToken { extra["X-Captcha-Token"] = captchaToken }
        let resp: [String: Any]
        do {
            resp = try await accountPost("/v1/auth/verification", body: [
                "phone_number": phone,
                "target": "ANY",
                "client_id": clientID,
            ], extraHeaders: extra)
        } catch let error as GuangYaError {
            if case .server(let message) = error,
               message.lowercased().contains("captcha") {
                throw GuangYaError.captchaRequired(message)
            }
            throw error
        }
        guard let id = resp["verification_id"] as? String, !id.isEmpty else {
            let message = Self.accountErrorMessage(resp, fallback: "发送短信验证码失败")
            if message.lowercased().contains("captcha") {
                throw GuangYaError.captchaRequired(message)
            }
            throw GuangYaError.server(message)
        }
        return id
    }

    private func refreshAccessToken() async throws {
        if let refreshTask { return try await refreshTask.value }
        let task = Task { @MainActor in
            guard let refresh = self.refreshToken else {
                throw GuangYaError.notLoggedIn
            }
            let resp = try await self.accountPost("/v1/auth/token", body: [
                "client_id": self.clientID,
                "grant_type": "refresh_token",
                "refresh_token": refresh,
            ])
            try self.storeTokens(from: resp, keepExistingRefresh: true)
            self.isLoggedIn = true
        }
        refreshTask = task
        defer { refreshTask = nil }
        try await task.value
    }

    private func validateToken() async throws {
        guard let token = accessToken else { throw GuangYaError.notLoggedIn }
        var request = URLRequest(url: accountBase.appendingPathComponent("/v1/user/me"))
        request.timeoutInterval = 30
        for (key, value) in accountHeaders() {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard status < 400, let sub = json["sub"] as? String, !sub.isEmpty else {
            throw GuangYaError.server("登录校验失败（HTTP \(status)），请重新登录")
        }
        isLoggedIn = true
    }

    private func storeTokens(from resp: [String: Any],
                             keepExistingRefresh: Bool = false) throws {
        guard let access = resp["access_token"] as? String, !access.isEmpty else {
            throw GuangYaError.server(Self.accountErrorMessage(resp, fallback: "登录失败，未返回令牌"))
        }
        KeychainStore.set(access, forKey: "guangya.accessToken")
        if let refresh = resp["refresh_token"] as? String, !refresh.isEmpty {
            KeychainStore.set(refresh, forKey: "guangya.refreshToken")
        } else if !keepExistingRefresh {
            KeychainStore.set(nil, forKey: "guangya.refreshToken")
        }
        isLoggedIn = true
    }

    private func setAccountLabel(phone: String?) {
        if let phone {
            let digits = phone.filter(\.isNumber)
            let masked = digits.count >= 7
                ? "\(digits.prefix(3))****\(digits.suffix(4))" : "光鸭账号"
            accountLabel = masked
            UserDefaults.standard.set(masked, forKey: "guangya.accountLabel")
        } else if accountLabel == nil {
            accountLabel = "光鸭账号（Token 登录）"
            UserDefaults.standard.set(accountLabel, forKey: "guangya.accountLabel")
        }
    }

    // MARK: - Parsing helpers

    private static func parseOfflineTask(_ item: [String: Any]) -> OfflineTaskInfo {
        OfflineTaskInfo(
            taskID: item["taskId"] as? String ?? "",
            fileName: item["fileName"] as? String ?? "",
            totalSize: int64Value(item["totalSize"]) ?? 0,
            status: intValue(item["status"]) ?? -1,
            progress: intValue(item["progress"]) ?? 0,
            fileID: item["fileId"] as? String ?? "",
            isDir: (item["isDir"] as? Bool) ?? false
        )
    }

    private static func checkSuccess(_ resp: [String: Any], what: String) throws {
        let msg = (resp["msg"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        guard msg.isEmpty || msg.lowercased() == "success" else {
            throw GuangYaError.server("\(what)失败：\(msg)")
        }
    }

    private static func accountErrorMessage(_ resp: [String: Any], fallback: String) -> String {
        for key in ["error_description", "error", "msg", "message"] {
            if let value = resp[key] as? String,
               !value.trimmingCharacters(in: .whitespaces).isEmpty {
                return value
            }
        }
        return fallback
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    /// List payloads carry timestamps under varying keys/units;
    /// accept seconds or milliseconds since epoch, or ISO strings.
    private static func dateValue(_ item: [String: Any]) -> Date? {
        for key in ["updateTime", "modifyTime", "modifiedTime",
                    "createTime", "createdTime", "ctime", "mtime"] {
            if let raw = int64Value(item[key]), raw > 0 {
                let seconds = raw > 10_000_000_000
                    ? Double(raw) / 1000 : Double(raw)
                return Date(timeIntervalSince1970: seconds)
            }
            if let string = item[key] as? String, !string.isEmpty {
                let formatter = ISO8601DateFormatter()
                if let date = formatter.date(from: string) { return date }
            }
        }
        return nil
    }

    private static func coverValue(_ item: [String: Any]) -> URL? {
        for key in ["coverUrl", "cover", "thumbnail", "thumbUrl",
                    "picUrl", "poster", "snapshotUrl"] {
            if let raw = item[key] as? String,
               let url = URL(string: raw),
               url.scheme?.hasPrefix("http") == true {
                return url
            }
        }
        return nil
    }

    private static func int64Value(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return number.int64Value }
        if let string = value as? String { return Int64(string) }
        return nil
    }

    /// "+86 13800000000" form expected by the account API.
    static func normalizePhone(_ phone: String) -> String {
        let trimmed = phone.replacingOccurrences(of: " ", with: "")
        if trimmed.hasPrefix("+86"), trimmed.count > 3 {
            return "+86 \(trimmed.dropFirst(3))"
        }
        if trimmed.hasPrefix("+") { return trimmed }
        let digits = trimmed.filter(\.isNumber)
        if digits.count == 11 { return "+86 \(digits)" }
        if digits.hasPrefix("86"), digits.count == 13 {
            return "+86 \(digits.dropFirst(2))"
        }
        return trimmed
    }
}
