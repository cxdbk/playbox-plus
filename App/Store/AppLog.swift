import Foundation
import SwiftUI
import UIKit

/// 应用日志:内存环形缓冲 + 落盘 `Documents/Logs`,供用户导出
/// 分享给开发者排查问题(「我的」页入口由调用方接入
/// `LogExportView`)。
///
/// 设计要点:
/// - 任意线程可调用 `AppLog.log(_:category:)`,内部用锁串行化,
///   同步写盘(打开/追加/关闭),App 崩溃也不丢已写日志。
/// - 写入前统一脱敏(`redact(_:)`):token/cookie/password/
///   authorization 等键值、Bearer/JWT、长十六进制与长 base64 串
///   全部打码;磁链只保留 infohash 前 8 位。导出时再脱敏一遍
///   做纵深防御。
/// - 内存只保留最近 `maxEntries` 条;磁盘单文件上限
///   `maxFileBytes`,轮转保留 `maxFiles` 个文件
///   (`playbox.log`、`playbox.1.log`、…),总占用有界。
/// - 启动时把磁盘已有日志尾部载回内存,导出包含跨启动历史。

enum AppLogLevel: String, CaseIterable, Sendable {
    case debug
    case info
    case warning
    case error

    var label: String {
        switch self {
        case .debug: return "DEBUG"
        case .info: return "INFO"
        case .warning: return "WARN"
        case .error: return "ERROR"
        }
    }

    init(label: String) {
        switch label.uppercased() {
        case "DEBUG": self = .debug
        case "WARN", "WARNING": self = .warning
        case "ERROR": self = .error
        default: self = .info
        }
    }
}

struct AppLogEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let timestamp: Date
    let level: AppLogLevel
    let category: String
    /// 已脱敏、已压成单行的消息文本。
    let message: String

    static func == (lhs: AppLogEntry, rhs: AppLogEntry) -> Bool {
        lhs.timestamp == rhs.timestamp
            && lhs.level == rhs.level
            && lhs.category == rhs.category
            && lhs.message == rhs.message
    }
}

final class AppLog: ObservableObject, @unchecked Sendable {
    static let shared = AppLog()

    static let defaultMaxEntries = 2_000
    static let defaultMaxFileBytes = 512 * 1024
    static let defaultMaxFiles = 3
    /// 单条消息上限,防止一条巨型日志撑爆轮转。
    static let maxMessageCharacters = 4_000

    /// 日志目录(默认 `Documents/Logs`)。
    let logDirectory: URL
    let maxEntries: Int
    let maxFileBytes: Int
    let maxFiles: Int

    /// 日志有变化时在主线程递增,供 `LogExportView` 刷新。
    /// 内容本身用 `recentEntries(limit:)` 同步读取。
    @Published private(set) var revision: Int = 0

    private let lock = NSLock()
    private var entries: [AppLogEntry] = []
    private var currentFileBytes: Int = 0
    private var revisionUpdatePending = false

    private static let baseFileName = "playbox"
    private static let fileExtension = "log"

    /// - Parameter directory: 日志目录本身(不是父目录);
    ///   nil 时用 `Documents/Logs`,取不到 Documents 时退到
    ///   临时目录。测试可传临时目录隔离。
    init(directory: URL? = nil,
         maxEntries: Int = AppLog.defaultMaxEntries,
         maxFileBytes: Int = AppLog.defaultMaxFileBytes,
         maxFiles: Int = AppLog.defaultMaxFiles) {
        if let directory {
            logDirectory = directory
        } else if let documents = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask).first {
            logDirectory = documents.appendingPathComponent(
                "Logs", isDirectory: true)
        } else {
            logDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("Logs", isDirectory: true)
        }
        self.maxEntries = max(1, maxEntries)
        self.maxFileBytes = max(1, maxFileBytes)
        self.maxFiles = max(1, maxFiles)
        loadExistingEntries()
    }

    // MARK: - 写入

    /// 记录一条日志。任意线程调用;消息先脱敏再进缓冲与落盘。
    func log(_ message: String,
             category: String = "app",
             level: AppLogLevel = .info) {
        let entry = AppLogEntry(
            timestamp: Date(),
            level: level,
            category: Self.sanitizeCategory(category),
            message: Self.sanitizeMessage(Self.redact(message)))
        lock.lock()
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        appendToFile(line: Self.format(entry))
        lock.unlock()
        scheduleRevisionUpdate()
    }

    /// 便捷入口:`AppLog.log("…", category: "cloud")`。
    static func log(_ message: String,
                    category: String = "app",
                    level: AppLogLevel = .info) {
        shared.log(message, category: category, level: level)
    }

    // MARK: - 读取 / 导出 / 清空

    /// 最近的日志,时间正序(旧→新),最多 `limit` 条。
    func recentEntries(limit: Int = 200) -> [AppLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return Array(entries.suffix(max(0, limit)))
    }

    var entryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    /// 导出文本:优先读磁盘全部轮转文件(跨启动完整历史,
    /// 旧→新),磁盘为空/不可读时退回内存缓冲。每行导出前
    /// 再脱敏一遍。
    func exportText() -> String {
        lock.lock()
        let diskLines = readAllDiskLinesLocked()
        let memoryLines = entries.map(Self.format)
        lock.unlock()

        let lines = diskLines.isEmpty ? memoryLines : diskLines
        let header = [
            "PlayBoxPlus 日志导出",
            "导出时间: \(Self.headerDateFormatter.string(from: Date()))",
            "App 版本: \(Self.appVersionDescription)",
            "系统: \(UIDevice.current.systemName) "
                + UIDevice.current.systemVersion,
            "条目数: \(lines.count)"
                + "(内存上限 \(maxEntries) 条,"
                + "单文件上限 \(maxFileBytes / 1024) KB"
                + " × \(maxFiles) 个文件)",
            "说明: token/cookie/password 等敏感信息已自动打码,"
                + "磁链只保留 infohash 前 8 位。",
            String(repeating: "-", count: 60),
        ]
        let body = lines.map(Self.redact)
        return (header + body).joined(separator: "\n") + "\n"
    }

    /// 把导出文本写成临时文件并返回 URL,直接喂给
    /// `ShareLink(item:)` / 分享面板。每次生成新文件名,
    /// 避免分享面板缓存到旧内容。
    func exportFileURL() throws -> URL {
        let stamp = Self.fileStampFormatter.string(from: Date())
        let suffix = UUID().uuidString.prefix(6).lowercased()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "PlayBoxPlus-log-\(stamp)-\(suffix).txt")
        try exportText().write(to: url, atomically: true,
                               encoding: .utf8)
        return url
    }

    /// 清空内存缓冲并删除全部日志文件。
    func clear() {
        lock.lock()
        entries.removeAll()
        for index in 0..<maxFiles {
            try? FileManager.default.removeItem(
                at: fileURL(index: index))
        }
        currentFileBytes = 0
        lock.unlock()
        scheduleRevisionUpdate()
    }

    var currentLogFileURL: URL { fileURL(index: 0) }

    // MARK: - 脱敏

    /// 脱敏一段文本。顺序:磁链 → cookie 整段 → authorization/
    /// bearer → 敏感键值 → URL userinfo → JWT → 长十六进制 →
    /// 长 base64。普通短串、UUID、版本号不受影响。
    static func redact(_ text: String) -> String {
        var result = text

        // 磁链:只留 infohash 前 8 位,dn/tr 等参数全部去掉。
        result = replaceMatches(
            pattern: #"magnet:\?[^\s"'<>]+"#,
            in: result, options: [.caseInsensitive]
        ) { match in
            if let hash = firstCapture(
                pattern: #"xt=urn:btih:([A-Za-z0-9]+)"#,
                in: match) {
                return "magnet:?xt=urn:btih:\(hash.prefix(8))…"
            }
            return "magnet:***"
        }
        // 裸 urn:btih:<hash>。
        result = replace(
            pattern: #"(urn:btih:)([A-Za-z0-9]{16,})"#,
            in: result, template: "$1***",
            options: [.caseInsensitive], keepPrefixOfCapture: 2)

        // Cookie 头:值含分号分隔的多对,整段吃到行尾。
        result = replace(
            pattern: #"(?i)\b(set-cookie|cookie)(\s*[:=]\s*)[^\n]+"#,
            in: result, template: "$1$2***")
        // Authorization 头 / Bearer 令牌。
        result = replace(
            pattern: #"(?i)\b(authorization)(\s*[:=]\s*)(?:bearer\s+|basic\s+)?[^\s,;]+"#,
            in: result, template: "$1$2***")
        result = replace(
            pattern: #"(?i)\bbearer\s+[A-Za-z0-9._~+/=-]+"#,
            in: result, template: "Bearer ***")

        // 敏感键值:key=value / key: value / "key": "value" /
        // URL 查询参数 ?token=…&…(值到空白/引号/&/;/逗号止)。
        let secretKeys = [
            "access_token", "refresh_token", "id_token",
            "auth_token", "x-auth-token", "x-api-key",
            "api_key", "api-key", "apikey",
            "client_secret", "private_key", "session_id",
            "sessionid", "password", "passwd", "secret",
            "token", "cookie", "credential", "session",
            "auth", "pwd",
        ].joined(separator: "|")
        result = replace(
            pattern: "(?i)\\b(\(secretKeys))"
                + #"(["']?\s*[:=]\s*["']?)[^\s"',;&}\]]+"#,
            in: result, template: "$1$2***")

        // URL 内嵌账号密码 https://user:pass@host。
        result = replace(
            pattern: #"([A-Za-z][A-Za-z0-9+.-]*://)[^/@\s:]+:[^/@\s]+@"#,
            in: result, template: "$1***@")

        // JWT(eyJ 开头的三段 base64url)。
        result = replace(
            pattern: #"\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b"#,
            in: result, template: "eyJ…***")

        // 长十六进制(≥32 位,如 sha256/infohash):留前 8 位
        // 便于对照,其余打码。0x 前缀的 ≥16 位同样处理。
        result = replaceMatches(
            pattern: #"\b0x[0-9a-fA-F]{16,}\b"#,
            in: result) { "0x\($0.dropFirst(2).prefix(8))…***" }
        result = replaceMatches(
            pattern: #"\b[0-9a-fA-F]{32,}\b"#,
            in: result) { "\($0.prefix(8))…***" }

        // 长 base64/base64url(≥40 位且同时含大写、小写与
        // 数字,避免误伤普通长单词/文件名/路径):留前 8 位。
        result = replaceMatches(
            pattern: #"(?=[A-Za-z0-9+/=_-]*\d)"#
                + #"(?=[A-Za-z0-9+/=_-]*[a-z])"#
                + #"(?=[A-Za-z0-9+/=_-]*[A-Z])"#
                + #"[A-Za-z0-9+/]{40,}={0,2}"#,
            in: result) { "\($0.prefix(8))…***" }
        result = replaceMatches(
            pattern: #"(?=[A-Za-z0-9_-]*\d)"#
                + #"(?=[A-Za-z0-9_-]*[a-z])"#
                + #"(?=[A-Za-z0-9_-]*[A-Z])"#
                + #"[A-Za-z0-9_-]{40,}"#,
            in: result) { "\($0.prefix(8))…***" }

        return result
    }

    // MARK: - 文件(均在 lock 内调用,除 init)

    private func fileURL(index: Int) -> URL {
        let name = index == 0
            ? "\(Self.baseFileName).\(Self.fileExtension)"
            : "\(Self.baseFileName).\(index).\(Self.fileExtension)"
        return logDirectory.appendingPathComponent(name)
    }

    private func loadExistingEntries() {
        let lines = readAllDiskLinesLocked()
        entries = lines.suffix(maxEntries).compactMap(Self.parse)
        let attrs = try? FileManager.default.attributesOfItem(
            atPath: currentLogFileURL.path)
        currentFileBytes = (attrs?[.size] as? NSNumber)?.intValue ?? 0
    }

    /// 旧→新读全部轮转文件。调用方须持有 lock(init 除外)。
    private func readAllDiskLinesLocked() -> [String] {
        var lines: [String] = []
        for index in stride(from: maxFiles - 1, through: 0, by: -1) {
            guard let text = try? String(
                contentsOf: fileURL(index: index),
                encoding: .utf8) else { continue }
            lines += text.split(separator: "\n",
                                omittingEmptySubsequences: true)
                .map(String.init)
        }
        return lines
    }

    private func appendToFile(line: String) {
        let data = Data((line + "\n").utf8)
        if currentFileBytes > 0,
           currentFileBytes + data.count > maxFileBytes {
            rotateFiles()
        }
        do {
            try FileManager.default.createDirectory(
                at: logDirectory, withIntermediateDirectories: true)
            let url = currentLogFileURL
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path,
                                               contents: nil)
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            currentFileBytes += data.count
        } catch {
            // 落盘失败不影响内存缓冲与导出(导出会退回内存)。
        }
    }

    private func rotateFiles() {
        let fm = FileManager.default
        if maxFiles == 1 {
            try? fm.removeItem(at: fileURL(index: 0))
        } else {
            try? fm.removeItem(at: fileURL(index: maxFiles - 1))
            for index in stride(from: maxFiles - 2,
                                through: 0, by: -1) {
                let source = fileURL(index: index)
                guard fm.fileExists(atPath: source.path) else {
                    continue
                }
                try? fm.moveItem(at: source,
                                 to: fileURL(index: index + 1))
            }
        }
        currentFileBytes = 0
    }

    // MARK: - 格式化 / 解析 / 清洗

    private static func format(_ entry: AppLogEntry) -> String {
        "\(isoFormatter.string(from: entry.timestamp)) "
            + "[\(entry.level.label)] [\(entry.category)] "
            + entry.message
    }

    private static func parse(line: String) -> AppLogEntry? {
        // 2026-12-27T03:28:19.123+08:00 [INFO] [cloud] 消息…
        let parts = line.split(separator: " ", maxSplits: 3,
                               omittingEmptySubsequences: false)
        guard parts.count >= 3,
              let timestamp = isoFormatter.date(
                from: String(parts[0]))
                ?? isoFormatterNoFraction.date(
                    from: String(parts[0])),
              parts[1].hasPrefix("["), parts[1].hasSuffix("]"),
              parts[2].hasPrefix("["), parts[2].hasSuffix("]")
        else { return nil }
        return AppLogEntry(
            timestamp: timestamp,
            level: AppLogLevel(
                label: String(parts[1].dropFirst().dropLast())),
            category: String(parts[2].dropFirst().dropLast()),
            message: parts.count > 3 ? String(parts[3]) : "")
    }

    private static func sanitizeCategory(_ raw: String) -> String {
        let cleaned = raw
            .components(separatedBy: CharacterSet.whitespacesAndNewlines
                .union(CharacterSet(charactersIn: "[]/")))
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return cleaned.isEmpty
            ? "app" : String(cleaned.prefix(32))
    }

    private static func sanitizeMessage(_ raw: String) -> String {
        var single = raw
            .replacingOccurrences(of: "\r\n", with: "\\n")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\n")
        if single.count > maxMessageCharacters {
            single = String(single.prefix(maxMessageCharacters))
                + "…(已截断)"
        }
        return single
    }

    private func scheduleRevisionUpdate() {
        lock.lock()
        if revisionUpdatePending {
            lock.unlock()
            return
        }
        revisionUpdatePending = true
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.revisionUpdatePending = false
            self.lock.unlock()
            self.revision += 1
        }
    }

    // MARK: - 格式化器 / 版本

    // 仅在 lock 内(或导出时)使用;ISO8601DateFormatter
    // 本身可跨线程格式化,这里再加锁内调用双保险。
    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime,
                                   .withFractionalSeconds]
        formatter.timeZone = .current
        return formatter
    }()

    private static let isoFormatterNoFraction: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = .current
        return formatter
    }()

    private static let headerDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    private static let fileStampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    private static var appVersionDescription: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"]
            as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    // MARK: - 正则工具

    private static func replace(
        pattern: String, in text: String, template: String,
        options: NSRegularExpression.Options = [],
        keepPrefixOfCapture: Int? = nil
    ) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: options) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        if let keepPrefixOfCapture {
            // 保留指定捕获组前 8 位(如 urn:btih:<hash>)。
            var result = text
            for match in regex.matches(in: text, range: range)
                .reversed() {
                let group = match.range(at: keepPrefixOfCapture)
                guard group.location != NSNotFound,
                      let swiftRange = Range(group, in: result)
                else { continue }
                let kept = result[swiftRange].prefix(8)
                result.replaceSubrange(swiftRange,
                                       with: "\(kept)…***")
            }
            return result
        }
        return regex.stringByReplacingMatches(
            in: text, range: range, withTemplate: template)
    }

    private static func replaceMatches(
        pattern: String, in text: String,
        options: NSRegularExpression.Options = [],
        transform: (String) -> String
    ) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: options) else { return text }
        var result = text
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range)
            .reversed() {
            guard let swiftRange = Range(match.range, in: result)
            else { continue }
            result.replaceSubrange(
                swiftRange,
                with: transform(String(result[swiftRange])))
        }
        return result
    }

    private static func firstCapture(
        pattern: String, in text: String
    ) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive]),
            let match = regex.firstMatch(
                in: text,
                range: NSRange(text.startIndex..., in: text)),
            match.numberOfRanges > 1,
            let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }
}

// MARK: - 查看 / 导出视图

/// 最近日志查看 + 导出分享 + 清空。自身不带 NavigationStack,
/// 由父级 push 或包一层即可;标题已设为「日志」。
struct LogExportView: View {
    @ObservedObject private var log: AppLog
    @State private var exportURL: URL?
    @State private var exportError: String?
    @State private var showClearConfirm = false
    @State private var copied = false
    @State private var lastPreparedAt = Date.distantPast

    init(log: AppLog = .shared) {
        _log = ObservedObject(wrappedValue: log)
    }

    var body: some View {
        List {
            Section {
                if let exportURL {
                    Button {
                        FileSharePresenter.present(
                            url: exportURL)
                    } label: {
                        Label("导出 / 分享日志",
                              systemImage: "square.and.arrow.up")
                    }
                }
                Button {
                    UIPasteboard.general.string = log.exportText()
                    copied = true
                } label: {
                    Label(copied ? "已复制" : "复制全部日志",
                          systemImage: "doc.on.doc")
                }
                Button(role: .destructive) {
                    showClearConfirm = true
                } label: {
                    Label("清空日志", systemImage: "trash")
                }
                if let exportError {
                    Text("导出文件生成失败:\(exportError)")
                        .font(.caption)
                        .foregroundColor(.red)
                }
            } footer: {
                Text("共 \(log.entryCount) 条(内存中)。"
                    + "导出前已自动打码 token/cookie/password 等"
                    + "敏感信息,磁链只保留 infohash 前 8 位。")
            }

            Section("最近日志") {
                let entries = log.recentEntries(limit: 200)
                if entries.isEmpty {
                    Text("暂无日志")
                        .foregroundColor(.secondary)
                } else {
                    ForEach(entries.reversed()) { entry in
                        entryRow(entry)
                    }
                }
            }
        }
        .pbGlassList()
        .navigationTitle("日志")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { prepareExport(force: true) }
        .onChange(of: log.revision) { _ in
            // 日志持续写入时别频繁重写导出文件;分享的是
            // 最近一次生成的快照,进页面时已强制刷新。
            prepareExport(force: false)
            copied = false
        }
        .confirmationDialog("清空全部日志?",
                            isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("清空", role: .destructive) {
                log.clear()
                prepareExport(force: true)
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func entryRow(_ entry: AppLogEntry) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(Self.timeFormatter.string(
                    from: entry.timestamp))
                    .foregroundColor(.secondary)
                Text(entry.level.label)
                    .foregroundColor(color(for: entry.level))
                    .fontWeight(.semibold)
                Text("[\(entry.category)]")
                    .foregroundColor(.secondary)
            }
            .font(.caption2.monospaced())
            Text(entry.message)
                .font(.caption.monospaced())
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }

    private func color(for level: AppLogLevel) -> Color {
        switch level {
        case .debug: return .secondary
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }

    private func prepareExport(force: Bool) {
        if !force,
           Date().timeIntervalSince(lastPreparedAt) < 5 {
            return
        }
        do {
            exportURL = try log.exportFileURL()
            exportError = nil
            lastPreparedAt = Date()
        } catch {
            exportError = error.localizedDescription
        }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()
}
