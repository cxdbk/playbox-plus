import PhotosUI
import SwiftUI
import UIKit

/// 反馈入口:文字 + 一张图片。
///
/// 发送通道是用户自己的 Telegram 机器人。Bot Token 与 Chat ID
/// 由用户在 App 内填写,只存 Keychain(`feedback.telegramToken`
/// / `feedback.telegramChatID`),绝不硬编码、不进仓库、不回显、
/// 不写日志(请求 URL 里含 token,所以任何日志都不能带 URL)。
/// 未填写时仍可用系统分享 / 复制把文字和图片发出去。
enum TelegramFeedback {
    static let tokenKey = "feedback.telegramToken"
    static let chatIDKey = "feedback.telegramChatID"

    static var isConfigured: Bool {
        KeychainStore.get(tokenKey) != nil
            && KeychainStore.get(chatIDKey) != nil
    }

    /// Token 形如 `123456:ABC-DEF...`;Chat ID 是数字(群为负数)
    /// 或 `@频道名`。只做形状校验,不联网验证。
    static func isPlausibleToken(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = value.split(separator: ":", maxSplits: 1)
        guard parts.count == 2,
              parts[0].allSatisfy(\.isNumber),
              parts[1].count >= 20 else { return false }
        return true
    }

    static func isPlausibleChatID(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("@") { return value.count > 1 }
        let digits = value.hasPrefix("-") ? value.dropFirst() : value[...]
        return !digits.isEmpty && digits.allSatisfy(\.isNumber)
    }

    /// Telegram sendMessage 上限 4096 字,按 4000 切块顺序发送。
    static func chunks(_ text: String, limit: Int = 4000) -> [String] {
        guard text.count > limit else { return [text] }
        var result: [String] = []
        var rest = text[...]
        while rest.count > limit {
            let cut = rest.index(rest.startIndex, offsetBy: limit)
            result.append(String(rest[..<cut]))
            rest = rest[cut...]
        }
        if !rest.isEmpty { result.append(String(rest)) }
        return result
    }

    /// sendPhoto 的 caption 上限 1024 字;超了就先发文字再发图。
    static func captionFits(_ text: String) -> Bool { text.count <= 1024 }

    static func multipartBody(boundary: String,
                              fields: [(String, String)],
                              photo: Data?) -> Data {
        var body = Data()
        func append(_ string: String) { body.append(Data(string.utf8)) }
        for (name, value) in fields {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; "
                   + "name=\"\(name)\"\r\n\r\n")
            append("\(value)\r\n")
        }
        if let photo {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; "
                   + "name=\"photo\"; filename=\"feedback.jpg\"\r\n")
            append("Content-Type: image/jpeg\r\n\r\n")
            body.append(photo)
            append("\r\n")
        }
        append("--\(boundary)--\r\n")
        return body
    }

    enum FeedbackError: LocalizedError {
        case notConfigured
        case telegram(String)
        case network(String)

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                return "还没填机器人 Token 和 Chat ID"
            case .telegram(let message):
                return "Telegram 返回:\(message)"
            case .network(let message):
                return "发送失败:\(message)"
            }
        }
    }

    /// 发送反馈。凭据只从 Keychain 读;失败信息不含 token。
    static func send(text: String, photoJPEG: Data?) async throws {
        guard let token = KeychainStore.get(tokenKey),
              let chatID = KeychainStore.get(chatIDKey) else {
            throw FeedbackError.notConfigured
        }
        if let photoJPEG, captionFits(text) {
            try await post(token: token, method: "sendPhoto",
                           fields: [("chat_id", chatID),
                                    ("caption", text)],
                           photo: photoJPEG)
            return
        }
        for chunk in chunks(text) {
            try await post(token: token, method: "sendMessage",
                           fields: [("chat_id", chatID),
                                    ("text", chunk)],
                           photo: nil)
        }
        if let photoJPEG {
            try await post(token: token, method: "sendPhoto",
                           fields: [("chat_id", chatID)],
                           photo: photoJPEG)
        }
    }

    private static func post(token: String, method: String,
                             fields: [(String, String)],
                             photo: Data?) async throws {
        // URL 含 token:禁止把 url/request 写进日志或错误信息。
        guard let url = URL(
            string: "https://api.telegram.org/bot\(token)/\(method)")
        else { throw FeedbackError.network("地址无效") }
        let boundary = "PlayBoxFeedback-\(UUID().uuidString)"
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)",
                         forHTTPHeaderField: "Content-Type")
        request.httpBody = multipartBody(boundary: boundary,
                                         fields: fields, photo: photo)
        let data: Data
        do {
            (data, _) = try await URLSession.shared.data(for: request)
        } catch {
            throw FeedbackError.network(error.localizedDescription)
        }
        struct Reply: Decodable {
            let ok: Bool
            let description: String?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self,
                                                    from: data) else {
            throw FeedbackError.network("响应无法解析")
        }
        if !reply.ok {
            throw FeedbackError.telegram(reply.description ?? "未知错误")
        }
    }
}

struct FeedbackView: View {
    @State private var text = ""
    @State private var pickerItem: PhotosPickerItem?
    @State private var image: UIImage?
    @State private var tokenInput = ""
    @State private var chatIDInput = ""
    @State private var configured = TelegramFeedback.isConfigured
    @State private var sending = false
    @State private var status: String?
    @State private var statusIsError = false
    @State private var showShare = false
    @State private var showClearConfirm = false

    private var hasContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || image != nil
    }

    private var composedText: String {
        let version = Bundle.main.infoDictionary?[
            "CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?[
            "CFBundleVersion"] as? String ?? "?"
        let header = "【PlayBox+ 反馈】v\(version) (\(build)) · "
            + "\(UIDevice.current.model) · "
            + "iOS \(UIDevice.current.systemVersion)"
        let body = text.trimmingCharacters(
            in: .whitespacesAndNewlines)
        return body.isEmpty ? header : header + "\n" + body
    }

    var body: some View {
        List {
            contentSection
            sendSection
            credentialsSection
        }
        .navigationTitle("反馈")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: pickerItem) { item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(
                    type: Data.self),
                   let picked = UIImage(data: data) {
                    image = Self.downscaled(picked)
                } else {
                    setStatus("图片读取失败,换一张试试", isError: true)
                }
            }
        }
        .sheet(isPresented: $showShare) {
            FeedbackShareSheet(items: shareItems)
        }
        .confirmationDialog("清除机器人凭据?",
                            isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                KeychainStore.set(nil, forKey: TelegramFeedback.tokenKey)
                KeychainStore.set(nil, forKey: TelegramFeedback.chatIDKey)
                configured = false
                setStatus("已清除", isError: false)
            }
            Button("取消", role: .cancel) {}
        }
    }

    @ViewBuilder
    private var contentSection: some View {
            Section("反馈内容") {
                TextEditor(text: $text)
                    .frame(minHeight: 120)
                    .accessibilityIdentifier("feedback-text")
                PhotosPicker(selection: $pickerItem,
                             matching: .images) {
                    Label(image == nil ? "选一张图片" : "换一张图片",
                          systemImage: "photo.on.rectangle")
                }
                .accessibilityIdentifier("feedback-pick-photo")
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .accessibilityIdentifier("feedback-photo-preview")
                    Button(role: .destructive) {
                        self.image = nil
                        pickerItem = nil
                    } label: {
                        Label("移除图片", systemImage: "trash")
                    }
                    .accessibilityIdentifier("feedback-remove-photo")
                }
            }
    }

    @ViewBuilder
    private var sendSection: some View {
            Section {
                Button {
                    send()
                } label: {
                    if sending {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("发送中…")
                        }
                    } else {
                        Label("发送到我的 Telegram 机器人",
                              systemImage: "paperplane.fill")
                    }
                }
                .disabled(sending || !hasContent || !configured)
                .accessibilityIdentifier("feedback-send")
                Button {
                    showShare = true
                } label: {
                    Label("分享反馈(文字+图片)",
                          systemImage: "square.and.arrow.up")
                }
                .disabled(!hasContent)
                .accessibilityIdentifier("feedback-share")
                Button {
                    UIPasteboard.general.string = composedText
                    if let image { UIPasteboard.general.image = image }
                    setStatus("已复制,粘贴发给我就行", isError: false)
                } label: {
                    Label("复制反馈", systemImage: "doc.on.doc")
                }
                .disabled(!hasContent)
                .accessibilityIdentifier("feedback-copy")
                if let status {
                    Label(status,
                          systemImage: statusIsError
                              ? "exclamationmark.triangle.fill"
                              : "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(statusIsError ? .red : .green)
                        .accessibilityIdentifier("feedback-status")
                }
            } footer: {
                Text(configured
                     ? "已配置机器人,发送后到 Telegram 查收。"
                     : "还没配置机器人:填好下面两项就能直发;"
                       + "不填也能分享或复制发给我。")
            }
    }

    @ViewBuilder
    private var credentialsSection: some View {
            Section {
                SecureField(
                    KeychainStore.get(TelegramFeedback.tokenKey) != nil
                        ? "Bot Token(已保存,不显示)"
                        : "Bot Token",
                    text: $tokenInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("feedback-token")
                TextField(
                    KeychainStore.get(TelegramFeedback.chatIDKey) != nil
                        ? "Chat ID(已保存,不显示)"
                        : "Chat ID(数字或 @频道名)",
                    text: $chatIDInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.numbersAndPunctuation)
                    .accessibilityIdentifier("feedback-chat-id")
                Button {
                    saveCredentials()
                } label: {
                    Label("保存到钥匙串", systemImage: "key.fill")
                }
                .disabled(tokenInput.isEmpty && chatIDInput.isEmpty)
                .accessibilityIdentifier("feedback-save-credentials")
                if configured {
                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("清除已保存的机器人凭据",
                              systemImage: "trash")
                    }
                    .accessibilityIdentifier("feedback-clear-credentials")
                }
            } header: {
                Text("Telegram 机器人(自己填)")
            } footer: {
                Text("Token 和 Chat ID 只存在本机钥匙串,"
                     + "不进安装包、不上传到别处。先在 Telegram "
                     + "里给机器人发一句话,它才能给你发消息。")
            }
    }


    private var shareItems: [Any] {
        var items: [Any] = [composedText]
        if let image { items.append(image) }
        return items
    }

    private func setStatus(_ message: String, isError: Bool) {
        status = message
        statusIsError = isError
    }

    private func saveCredentials() {
        let token = tokenInput.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let chatID = chatIDInput.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !token.isEmpty {
            guard TelegramFeedback.isPlausibleToken(token) else {
                setStatus("Token 格式不对,应为 数字:一串字符",
                          isError: true)
                return
            }
            KeychainStore.set(token, forKey: TelegramFeedback.tokenKey)
        }
        if !chatID.isEmpty {
            guard TelegramFeedback.isPlausibleChatID(chatID) else {
                setStatus("Chat ID 格式不对,应为数字或 @频道名",
                          isError: true)
                return
            }
            KeychainStore.set(chatID, forKey: TelegramFeedback.chatIDKey)
        }
        // 输入框立即清空,凭据不留在界面上回显。
        tokenInput = ""
        chatIDInput = ""
        configured = TelegramFeedback.isConfigured
        setStatus(configured ? "已保存,可以发送了"
                             : "已保存一项,还差一项",
                  isError: false)
    }

    private func send() {
        guard !sending else { return }
        sending = true
        status = nil
        let payload = composedText
        let jpeg = image?.jpegData(compressionQuality: 0.8)
        Task {
            do {
                try await TelegramFeedback.send(text: payload,
                                                photoJPEG: jpeg)
                AppLog.log("feedback sent via telegram",
                           category: "feedback")
                setStatus("已发送,到 Telegram 查收", isError: false)
                text = ""
                image = nil
                pickerItem = nil
            } catch {
                AppLog.log("feedback send failed", category: "feedback",
                           level: .warning)
                setStatus(error.localizedDescription, isError: true)
            }
            sending = false
        }
    }

    /// 长边压到 2048,避免原图几十 MB 发不出去。
    private static func downscaled(_ image: UIImage) -> UIImage {
        let maxSide: CGFloat = 2048
        let size = image.size
        guard max(size.width, size.height) > maxSide else { return image }
        let scale = maxSide / max(size.width, size.height)
        let target = CGSize(width: size.width * scale,
                            height: size.height * scale)
        return UIGraphicsImageRenderer(size: target).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

private struct FeedbackShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(
        context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items,
                                 applicationActivities: nil)
    }

    func updateUIViewController(
        _ controller: UIActivityViewController, context: Context) {}
}
