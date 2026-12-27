import SwiftUI
import CoreImage.CIFilterBuiltins

/// 光鸭 login: SMS code (primary) + token paste (fallback).
/// Credentials go straight to the Keychain and are never echoed back.
struct GuangYaLoginView: View {
    var onLoggedIn: (() -> Void)? = nil
    @ObservedObject private var client = GuangYaClient.shared
    // Theme-dependent row fill: observe the store so a
    // switch restyles in place (see Theme.swift).
    @ObservedObject private var themeStore = PBThemeStore.shared
    @State private var phone = ""
    @State private var code = ""
    @State private var accessTokenInput = ""
    @State private var refreshTokenInput = ""
    @State private var clientIDInput = ""
    @State private var busyAction: String?
    private var busy: Bool { busyAction != nil }
    @State private var message: String?
    @State private var toast: PBToast?
    @State private var codeSent = false

    var body: some View {
        List {
            if client.isLoggedIn {
                Section("光鸭云盘") {
                    Label(client.accountLabel ?? "已登录",
                          systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("首页点「光鸭云下载」即可把磁力/ed2k/http 链接提交到光鸭云端，服务器缓存命中时秒完成。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("退出登录", role: .destructive) {
                        client.logout()
                        message = "已退出光鸭登录"
                        toast = .ok("已退出光鸭登录")
                    }
                    .accessibilityIdentifier("guangya-logout")
                }
            } else {
                Section("短信登录") {
                    TextField("手机号", text: $phone)
                        .keyboardType(.phonePad)
                        .textContentType(.telephoneNumber)
                    HStack {
                        TextField("短信验证码", text: $code)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                        Button { sendCode() } label: {
                            PBActionLabel(title: codeSent ? "重新发送" : "发送验证码",
                                          systemImage: "message",
                                          busyTitle: "发送中…",
                                          isBusy: busyAction == "code")
                        }
                        .disabled(busy || phone.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityIdentifier("guangya-send-code")
                    }
                    Button { login() } label: {
                        PBActionLabel(title: "登录", systemImage: "person.crop.circle.badge.checkmark",
                                      busyTitle: "登录中…",
                                      isBusy: busyAction == "login")
                    }
                    .disabled(busy || code.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("guangya-login")
                    Text("手机号和验证码只发给光鸭官方账号接口，登录令牌只存在本机钥匙串。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("粘贴 Token 登录（备用）") {
                    SecureField("access_token", text: $accessTokenInput)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("refresh_token", text: $refreshTokenInput)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button { loginWithTokens() } label: {
                        PBActionLabel(title: "用 Token 登录", systemImage: "key",
                                      busyTitle: "登录中…",
                                      isBusy: busyAction == "token")
                    }
                    .disabled(busy
                              || accessTokenInput.trimmingCharacters(in: .whitespaces).isEmpty
                              || refreshTokenInput.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("guangya-token-login")
                    Text("短信登录被要求人机验证时，可从光鸭网页版登录后复制令牌粘贴到这里。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Section("高级") {
                TextField("client_id（留空用默认）", text: $clientIDInput)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("保存 client_id") {
                    client.clientID = clientIDInput
                    message = "client_id 已保存"
                    toast = .ok("client_id 已保存")
                }
                .accessibilityIdentifier("guangya-save-client-id")
            }
            if busy {
                Section { HStack { ProgressView(); Text("处理中…") } }
            }
            if let message {
                Section { Text(message).font(.callout) }
            }
        }
        .pbToast($toast)
        .scrollContentBackground(.hidden)
            .listRowBackground(themeStore.rowFill)
            .listRowSeparatorTint(themeStore.isLight
                ? Color.black.opacity(0.12)
                : Color.white.opacity(0.12))
        .pbGlassBackground()
        .navigationTitle("光鸭云盘")
        .pbGlassBar(.navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { clientIDInput = client.clientID }
    }

    private func run(_ name: String,
                     _ action: @escaping () async throws -> String,
                     loggedIn: Bool = false) {
        guard busyAction == nil else { return }
        busyAction = name
        message = nil
        Task {
            do {
                let result = try await action()
                message = result
                toast = .ok(result)
                PBHaptics.success()
                if loggedIn { onLoggedIn?() }
            } catch {
                message = error.localizedDescription
                toast = .warn(error.localizedDescription)
                PBHaptics.warning()
            }
            busyAction = nil
        }
    }

    private func sendCode() {
        run("code") {
            try await client.sendSMSCode(phone: phone)
            codeSent = true
            return "验证码已发送，请查收短信"
        }
    }

    private func login() {
        run("login", {
            try await client.login(phone: phone, code: code)
            code = ""
            return "登录成功"
        }, loggedIn: true)
    }

    private func loginWithTokens() {
        run("token", {
            try await client.loginWithTokens(accessToken: accessTokenInput,
                                             refreshToken: refreshTokenInput)
            accessTokenInput = ""
            refreshTokenInput = ""
            return "登录成功"
        }, loggedIn: true)
    }
}

/// 115 login: QR code (web app) or paste cookies (whole string
/// auto-extracted, or the three fields separately).
struct Pan115LoginView: View {
    var onLoggedIn: (() -> Void)? = nil
    @ObservedObject private var client = Pan115Client.shared
    // Theme-dependent row fill: observe the store so a
    // switch restyles in place (see Theme.swift).
    @ObservedObject private var themeStore = PBThemeStore.shared
    @State private var cookieInput = ""
    @State private var uidInput = ""
    @State private var cidInput = ""
    @State private var seidInput = ""
    @State private var busyAction: String?
    private var busy: Bool { busyAction != nil }
    @State private var message: String?
    @State private var toast: PBToast?
    @State private var qrImage: UIImage?
    @State private var qrStatusText: String?
    @State private var qrPollTask: Task<Void, Never>?

    var body: some View {
        List {
            if client.isLoggedIn {
                Section("115 网盘") {
                    Label(client.accountLabel ?? "已登录",
                          systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("首页点「115 云下载」即可把磁力/ed2k/http 链接提交到 115 离线下载，服务器缓存命中时秒完成。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("退出登录", role: .destructive) {
                        client.logout()
                        message = "已退出 115 登录"
                        toast = .ok("已退出 115 登录")
                    }
                    .accessibilityIdentifier("pan115-logout")
                }
            } else {
                Section("扫码登录（推荐）") {
                    if let qrImage {
                        Image(uiImage: qrImage)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 200, height: 200)
                            .frame(maxWidth: .infinity)
                        Text(qrStatusText ?? "用 115 App 扫码并确认")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                    }
                    Button { startQRLogin() } label: {
                        PBActionLabel(title: qrImage == nil ? "生成二维码" : "重新生成二维码",
                                      systemImage: "qrcode",
                                      busyTitle: "生成中…",
                                      isBusy: busyAction == "qr")
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("pan115-qr")
                    Text("扫码走 115 网页端凭证，与离线下载接口匹配。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("粘贴 Cookie 登录") {
                    SecureField("整段 Cookie（自动提取 UID/CID/SEID）", text: $cookieInput)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button { loginWithCookieText() } label: {
                        PBActionLabel(title: "用 Cookie 登录", systemImage: "key",
                                      busyTitle: "登录中…",
                                      isBusy: busyAction == "cookie")
                    }
                    .disabled(busy || cookieInput.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("pan115-cookie-login")
                    Text("在电脑浏览器登录 115 网页版后，从开发者工具或 Cookie 插件复制整段 Cookie 粘贴到这里。Cookie 只存在本机钥匙串，不会显示或上传到别处。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("或分开填写") {
                    SecureField("UID", text: $uidInput)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("CID", text: $cidInput)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("SEID", text: $seidInput)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button { loginWithFields() } label: {
                        PBActionLabel(title: "登录", systemImage: "person.crop.circle.badge.checkmark",
                                      busyTitle: "登录中…",
                                      isBusy: busyAction == "fields")
                    }
                    .disabled(busy
                              || uidInput.trimmingCharacters(in: .whitespaces).isEmpty
                              || cidInput.trimmingCharacters(in: .whitespaces).isEmpty
                              || seidInput.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("pan115-fields-login")
                }
                Section {
                    Text("115 私有接口可能变化；添加离线任务偶尔会触发验证码，遇到时请到 115 官方 App/网页完成验证后再试。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if busy {
                Section { HStack { ProgressView(); Text("处理中…") } }
            }
            if let message {
                Section { Text(message).font(.callout) }
            }
        }
        .pbToast($toast)
        .scrollContentBackground(.hidden)
            .listRowBackground(themeStore.rowFill)
            .listRowSeparatorTint(themeStore.isLight
                ? Color.black.opacity(0.12)
                : Color.white.opacity(0.12))
        .pbGlassBackground()
        .navigationTitle("115 网盘")
        .pbGlassBar(.navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { qrPollTask?.cancel() }
    }

    private func run(_ name: String,
                     _ action: @escaping () async throws -> String) {
        guard busyAction == nil else { return }
        busyAction = name
        message = nil
        Task {
            do {
                let result = try await action()
                message = result
                toast = .ok(result)
                PBHaptics.success()
                onLoggedIn?()
            } catch {
                message = error.localizedDescription
                toast = .warn(error.localizedDescription)
                PBHaptics.warning()
            }
            busyAction = nil
        }
    }

    private func startQRLogin() {
        qrPollTask?.cancel()
        busyAction = "qr"
        message = nil
        qrStatusText = nil
        Task {
            do {
                let qr = try await client.startQRLogin()
                qrImage = Self.qrImage(content: qr.qrContent)
                qrStatusText = "用 115 App 扫码并确认"
                busyAction = nil
                qrPollTask = Task {
                    // Poll about every 2.5s; status 2 = confirmed,
                    // negative = cancelled/expired, else keep waiting.
                    for _ in 0..<120 {
                        if Task.isCancelled { return }
                        try? await Task.sleep(nanoseconds: 2_500_000_000)
                        guard let status = try? await client.qrLoginStatus(qr)
                        else { continue }
                        if status == 2 {
                            do {
                                try await client.finishQRLogin(qr)
                                message = "登录成功"
                                toast = .ok("115 登录成功")
                                PBHaptics.success()
                                qrImage = nil
                                onLoggedIn?()
                            } catch {
                                message = error.localizedDescription
                            }
                            return
                        }
                        if status < 0 {
                            qrStatusText = "二维码已失效，请重新生成"
                            qrImage = nil
                            return
                        }
                        if status == 1 {
                            qrStatusText = "已扫码，请在手机上确认"
                        }
                    }
                    qrStatusText = "二维码已超时，请重新生成"
                    qrImage = nil
                }
            } catch {
                message = error.localizedDescription
                toast = .warn(error.localizedDescription)
                busyAction = nil
            }
        }
    }

    private static func qrImage(content: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(content.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = CIContext().createCGImage(scaled, from: scaled.extent)
        else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private func loginWithCookieText() {
        run("cookie") {
            try await client.login(cookieText: cookieInput)
            cookieInput = ""
            return "登录成功"
        }
    }

    private func loginWithFields() {
        run("fields") {
            try await client.login(uid: uidInput, cid: cidInput, seid: seidInput)
            uidInput = ""; cidInput = ""; seidInput = ""
            return "登录成功"
        }
    }
}

/// Sheet wrapper used from the parse page / task detail: after a
/// successful login it dismisses itself so the pending submit resumes.
struct CloudLoginSheet: View {
    let provider: CloudProvider
    var onLoggedIn: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                switch provider {
                case .guangya:
                    GuangYaLoginView { finish() }
                case .pan115:
                    Pan115LoginView { finish() }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func finish() {
        dismiss()
        onLoggedIn()
    }
}
