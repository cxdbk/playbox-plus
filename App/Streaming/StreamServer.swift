import Darwin
import Foundation

/// A file that is still downloading, exposed to AVPlayer over HTTP.
///
/// The download engines implement the availability/priority hooks; the
/// server reads bytes straight from the partially-downloaded file on disk
/// once the engine says the range is present (libtorrent: pieces
/// hash-checked; ed2k: blocks written).
protocol StreamSource: AnyObject {
    var fileURL: URL { get }
    var fileSize: Int64 { get }
    var displayName: String { get }
    func isRangeAvailable(offset: Int64, length: Int64) -> Bool
    func prioritizeRange(offset: Int64, length: Int64)
}

/// Minimal HTTP/1.1 server bound to 127.0.0.1 only, serving Range
/// requests for registered `StreamSource`s. AVPlayer cannot play a
/// growing file directly, but it happily streams from a local HTTP URL
/// with `Accept-Ranges: bytes` — including its initial range probes
/// (head, then often tail for the MP4 moov atom). Ranges that are not
/// downloaded yet block (with a generous timeout) instead of erroring,
/// so playback stalls-and-resumes like a slow network stream.
final class StreamServer {
    static let shared = StreamServer()

    private let lock = NSLock()
    private var sources: [String: StreamSource] = [:]
    private var listenFD: Int32 = -1
    private(set) var port: UInt16 = 0

    private init() {}

    /// Registers a source and returns its playable URL, starting the
    /// server on first use. The file name rides in the path so AVPlayer
    /// can sniff the container from the extension.
    func url(for source: StreamSource) throws -> URL {
        try startIfNeeded()
        let token = UUID().uuidString
        lock.lock()
        sources[token] = source
        lock.unlock()
        let name = source.displayName
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
            ?? "video.mp4"
        guard let url = URL(string: "http://127.0.0.1:\(port)/stream/\(token)/\(name)") else {
            throw StreamServerError.badURL
        }
        return url
    }

    private func startIfNeeded() throws {
        lock.lock()
        defer { lock.unlock() }
        guard listenFD < 0 else { return }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StreamServerError.socketFailed }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse,
                   socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // ephemeral
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            close(fd)
            throw StreamServerError.socketFailed
        }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = getsockname(fd, $0, &len)
            }
        }
        port = UInt16(bigEndian: actual.sin_port)
        listenFD = fd

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop(fd: fd)
        }
    }

    private func acceptLoop(fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { continue }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handle(client: client)
                close(client)
            }
        }
    }

    private func source(forToken token: String) -> StreamSource? {
        lock.lock()
        defer { lock.unlock() }
        return sources[token]
    }

    private func handle(client: Int32) {
        guard let request = readRequestHead(client: client) else { return }
        let lines = request.components(separatedBy: "\r\n")
        guard let first = lines.first else { return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = String(parts[0])
        let path = String(parts[1])
        // /stream/<token>/<filename>
        let segments = path.split(separator: "/").map(String.init)
        guard segments.count >= 2, segments[0] == "stream",
              let source = source(forToken: segments[1]) else {
            send(client: client, status: "404 Not Found", headers: [:], body: Data())
            return
        }

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range:") {
                rangeHeader = String(line.dropFirst("range:".count))
                    .trimmingCharacters(in: .whitespaces)
            }
        }

        let size = source.fileSize
        var start: Int64 = 0
        var end: Int64 = max(0, size - 1)
        var isRange = false
        if let rangeHeader, rangeHeader.hasPrefix("bytes=") {
            let spec = String(rangeHeader.dropFirst("bytes=".count))
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2 {
                if let s = Int64(bounds[0]) {
                    start = s
                    end = Int64(bounds[1]) ?? (size - 1)
                } else if let suffix = Int64(bounds[1]), suffix > 0 {
                    start = max(0, size - suffix)
                    end = size - 1
                }
                isRange = true
            }
        }
        guard size > 0, start < size else {
            send(client: client, status: "416 Range Not Satisfiable",
                 headers: ["Content-Range": "bytes */\(size)"], body: Data())
            return
        }
        end = min(end, size - 1)
        let length = end - start + 1

        var headers = [
            "Content-Type": Self.mimeType(for: source.displayName),
            "Accept-Ranges": "bytes",
            "Content-Length": "\(length)",
            "Connection": "close",
        ]
        if isRange {
            headers["Content-Range"] = "bytes \(start)-\(end)/\(size)"
        }
        let status = isRange ? "206 Partial Content" : "200 OK"
        guard sendHead(client: client, status: status, headers: headers) else { return }
        if method == "HEAD" { return }

        // Tell the engine where the playhead is, then stream chunk by
        // chunk, waiting for not-yet-downloaded ranges.
        source.prioritizeRange(offset: start, length: min(length, 8 * 1024 * 1024))
        var offset = start
        let chunkSize: Int64 = 256 * 1024
        while offset <= end {
            let want = min(chunkSize, end - offset + 1)
            guard waitAvailable(source: source, offset: offset, length: want) else {
                return // timed out or source went away; drop connection
            }
            guard let data = readFile(source.fileURL, offset: offset, length: want),
                  !data.isEmpty else {
                // Engine said available but the read came up short
                // (file still being created): brief wait and retry.
                Thread.sleep(forTimeInterval: 0.2)
                continue
            }
            if !sendAll(client: client, data: data) { return }
            offset += Int64(data.count)
            if offset <= end {
                source.prioritizeRange(offset: offset,
                                       length: min(end - offset + 1, 8 * 1024 * 1024))
            }
        }
    }

    /// Blocks until the range is downloaded. AVPlayer tolerates a slow
    /// response far better than an error, so wait up to ~3 minutes per
    /// chunk before giving up.
    private func waitAvailable(source: StreamSource, offset: Int64, length: Int64) -> Bool {
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            if source.isRangeAvailable(offset: offset, length: length) {
                return true
            }
            source.prioritizeRange(offset: offset, length: max(length, 4 * 1024 * 1024))
            Thread.sleep(forTimeInterval: 0.25)
        }
        return false
    }

    private func readFile(_ url: URL, offset: Int64, length: Int64) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: Int(length))
        } catch {
            return nil
        }
    }

    private func readRequestHead(client: Int32) -> String? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < 64 * 1024 {
            let n = recv(client, &buffer, buffer.count, 0)
            if n <= 0 { return nil }
            data.append(contentsOf: buffer[0..<n])
            if let text = String(data: data, encoding: .utf8),
               text.contains("\r\n\r\n") {
                return text
            }
        }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    private func sendHead(client: Int32, status: String, headers: [String: String]) -> Bool {
        var head = "HTTP/1.1 \(status)\r\n"
        for (key, value) in headers { head += "\(key): \(value)\r\n" }
        head += "\r\n"
        return sendAll(client: client, data: Data(head.utf8))
    }

    private func send(client: Int32, status: String, headers: [String: String], body: Data) {
        var all = headers
        all["Content-Length"] = "\(body.count)"
        all["Connection"] = "close"
        if sendHead(client: client, status: status, headers: all), !body.isEmpty {
            _ = sendAll(client: client, data: body)
        }
    }

    private func sendAll(client: Int32, data: Data) -> Bool {
        var sent = 0
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            while sent < data.count {
                let n = Darwin.send(client, base + sent, data.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    static func mimeType(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mp3": return "audio/mpeg"
        case "m4a", "aac": return "audio/mp4"
        case "wav": return "audio/wav"
        default: return "application/octet-stream"
        }
    }
}

enum StreamServerError: LocalizedError {
    case socketFailed
    case badURL

    var errorDescription: String? {
        switch self {
        case .socketFailed: return "本地流式播放服务启动失败"
        case .badURL: return "流式播放地址生成失败"
        }
    }
}
