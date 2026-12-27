import Foundation
import Network
import SwiftUI
import WebKit

/// CatPaw 配置中心: a tiny loopback HTTP server that
/// forwards every request into the JS bundle's own
/// HTTP handler (the same handler the synthetic
/// spider dispatch uses). The bundle serves its
/// 配置中心 web page + APIs (扫码配置 / 网盘登录)
/// from those routes, so opening
/// http://127.0.0.1:9988/ in a WKWebView gives the
/// real page, and QR-login polling hits the bundle
/// directly. Loopback only; nothing is exposed to
/// the LAN. One bundle at a time (starting for a
/// different source replaces the previous one).
final class CatPawConfigServer: @unchecked Sendable {
    static let shared = CatPawConfigServer()
    static let port: UInt16 = 9988

    private let lock = NSLock()
    private var listener: NWListener?
    private var sourceID: UUID?

    private init() {}

    var url: URL {
        URL(string: "http://127.0.0.1:\(Self.port)/")!
    }

    /// Start (or reuse) the server for `source`.
    /// Returns only after the listener is `.ready`
    /// (actually accepting connections): NWListener
    /// binds asynchronously, so returning right after
    /// `start(queue:)` let the web view / tests hit
    /// connection-refused on 127.0.0.1:9988.
    /// Throws a Chinese message when the port is busy
    /// or the listener fails / times out.
    func start(source: VideoSource) async throws {
        // Locking lives in sync helpers: NSLock is
        // unavailable from async contexts.
        if let existing = existingListener(for: source) {
            try await Self.waitReady(existing)
            return
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(
            host: "127.0.0.1",
            port: NWEndpoint.Port(
                rawValue: Self.port)!)
        let newListener: NWListener
        do {
            newListener = try NWListener(using: params)
        } catch {
            throw SpiderSources.error(
                "配置中心本地服务器启动失败：\(error.localizedDescription)")
        }
        newListener.newConnectionHandler = { [weak self] conn in
            self?.handle(conn, source: source)
        }
        install(newListener, source: source)
        newListener.start(queue: .global(qos: .userInitiated))
        do {
            try await Self.waitReady(newListener)
        } catch {
            clear(ifSame: newListener)
            newListener.cancel()
            throw error
        }
    }

    private func existingListener(
        for source: VideoSource) -> NWListener? {
        lock.lock(); defer { lock.unlock() }
        guard let listener, sourceID == source.id
        else { return nil }
        return listener
    }

    private func install(_ newListener: NWListener,
                         source: VideoSource) {
        lock.lock(); defer { lock.unlock() }
        listener?.cancel()
        listener = newListener
        sourceID = source.id
    }

    private func clear(ifSame target: NWListener) {
        lock.lock(); defer { lock.unlock() }
        if listener === target {
            listener = nil
            sourceID = nil
        }
    }

    /// Wait until `listener` reaches `.ready`.
    /// Resumes exactly once; `.failed`/`.cancelled`
    /// and a 5s timeout throw a Chinese message.
    private static func waitReady(
        _ listener: NWListener) async throws {
        if case .ready = listener.state { return }
        final class ResumeOnce: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool {
                lock.lock(); defer { lock.unlock() }
                if done { return false }
                done = true
                return true
            }
        }
        let once = ResumeOnce()
        try await withCheckedThrowingContinuation {
            (continuation:
                CheckedContinuation<Void, Error>) in
            func finish(_ result: Result<Void, Error>) {
                guard once.claim() else { return }
                listener.stateUpdateHandler = nil
                continuation.resume(with: result)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.success(()))
                case .failed(let error):
                    finish(.failure(SpiderSources.error(
                        "配置中心本地服务器启动失败：\(error.localizedDescription)")))
                case .cancelled:
                    finish(.failure(SpiderSources.error(
                        "配置中心本地服务器已取消")))
                default:
                    break
                }
            }
            // State may have flipped to ready between
            // the pre-check and attaching the handler.
            if case .ready = listener.state {
                finish(.success(()))
                return
            }
            Task {
                try? await Task.sleep(
                    nanoseconds: 5_000_000_000)
                finish(.failure(SpiderSources.error(
                    "配置中心本地服务器启动超时")))
            }
        }
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        listener?.cancel()
        listener = nil
        sourceID = nil
    }

    // MARK: - One connection

    private func handle(_ conn: NWConnection,
                        source: VideoSource) {
        conn.start(queue: .global(qos: .userInitiated))
        receive(conn, buffer: Data(), source: source)
    }

    private func receive(_ conn: NWConnection,
                         buffer: Data,
                         source: VideoSource) {
        conn.receive(minimumIncompleteLength: 1,
                     maximumLength: 65536) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                Task {
                    let response = await Self.respond(
                        request, source: source)
                    conn.send(content: response,
                              completion: .contentProcessed {
                                  _ in conn.cancel()
                              })
                }
                return
            }
            if isComplete || error != nil
                || buffer.count > 8 * 1024 * 1024 {
                conn.cancel()
                return
            }
            self.receive(conn, buffer: buffer,
                         source: source)
        }
    }

    struct Request {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
    }

    /// Parse a complete HTTP/1.x request, nil while
    /// headers/body are still incomplete.
    static func parse(_ buffer: Data) -> Request? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headEnd = buffer.range(of: separator)
        else { return nil }
        let head = String(
            decoding: buffer[..<headEnd.lowerBound],
            as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ",
                                maxSplits: 2)
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":")
            else { continue }
            let key = line[..<colon]
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            let value = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        let bodyStart = headEnd.upperBound
        let length = Int(headers["content-length"] ?? "")
            ?? 0
        guard buffer.count - bodyStart >= length
        else { return nil }
        let body = length > 0
            ? buffer[bodyStart..<(bodyStart + length)]
            : Data()
        return Request(method: String(parts[0]),
                       path: String(parts[1]),
                       headers: headers,
                       body: Data(body))
    }

    private static func respond(
        _ request: Request,
        source: VideoSource) async -> Data {
        do {
            let result = try await SpiderSources.http(
                source: source, method: request.method,
                path: request.path,
                headers: request.headers,
                body: request.body)
            return serialize(status: result.status,
                             headers: result.headers,
                             body: result.body)
        } catch {
            let body = Data(
                "配置中心出错：\(error.localizedDescription)"
                    .utf8)
            return serialize(
                status: 502,
                headers: ["content-type":
                    "text/plain; charset=utf-8"],
                body: body)
        }
    }

    static func serialize(status: Int,
                          headers: [String: String],
                          body: Data) -> Data {
        var head = "HTTP/1.1 \(status) \(reason(status))\r\n"
        for (key, value) in headers
        where !["content-length", "transfer-encoding",
                "connection"].contains(key.lowercased()) {
            head += "\(key): \(value)\r\n"
        }
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        return Data(head.utf8) + body
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        default: return "Status"
        }
    }
}

/// 配置中心 sheet: starts the loopback server for the
/// JS source, then shows the bundle's own web page.
/// QR 配置 / 网盘登录 happen inside that page; the
/// bundle persists them in its sandbox db, shared
/// with spider calls.
struct CatPawConfigCenterView: View {
    let source: VideoSource
    @Environment(\.dismiss) private var dismiss
    @State private var errorText: String?
    @State private var ready = false

    var body: some View {
        NavigationStack {
            Group {
                if let errorText {
                    Text(errorText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding()
                } else if ready {
                    ConfigWebView(
                        url: CatPawConfigServer.shared.url)
                } else {
                    ProgressView("正在打开配置中心…")
                }
            }
            .navigationTitle("\(source.name) 配置中心")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .task {
            do {
                try await CatPawConfigServer.shared
                    .start(source: source)
                // Warm the bundle so the first page
                // load doesn't race script download.
                _ = try? await SpiderSources.http(
                    source: source, method: "GET",
                    path: "/check", headers: [:],
                    body: Data())
                ready = true
            } catch {
                errorText = error.localizedDescription
            }
        }
        .onDisappear {
            CatPawConfigServer.shared.stop()
        }
    }
}

private struct ConfigWebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView,
                      context: Context) {}
}
