import Compression
import Foundation
import Network

// MARK: - Clean-room minimal eDonkey2000 (ed2k) client
//
// Implemented from the public protocol descriptions (eMule protocol
// specification / aMule wiki opcode tables), not copied from any existing
// client. Scope of this first version:
//   * TCP server login (OP_LOGINREQUEST), ID assignment, source lookup
//     by file hash (OP_GETSOURCES / OP_FOUNDSOURCES)
//   * `s=` sources embedded in the link
//   * Direct peer transfer: OP_HELLO/OP_HELLOANSWER, OP_SETREQFILEID,
//     OP_FILESTATUS, OP_HASHSETREQUEST/ANSWER, OP_STARTUPLOADREQ,
//     OP_REQUESTPARTS (and the 64-bit eMule variant for >4 GiB files),
//     OP_SENDINGPART / OP_COMPRESSEDPART
//   * 9,728,000-byte chunk MD4 verification, resume state on disk
//   * Head/tail-first block scheduling for streaming playback
// Not implemented (see docs/ENGINE_INTEGRATION.md): Kad DHT, LowID
// callback through the server, source exchange, AICH, protocol
// obfuscation, uploading to other peers. Peers behind NAT that need a
// callback (LowID) therefore cannot be reached; HighID sources work.

struct Ed2kSource: Hashable {
    var host: String
    var port: UInt16
}

enum Ed2kEngineError: LocalizedError {
    case badLink
    case connectionFailed(String)
    case noSources
    case protocolError(String)

    var errorDescription: String? {
        switch self {
        case .badLink: return "ed2k 链接缺少文件名/大小/哈希"
        case .connectionFailed(let detail): return "ed2k 连接失败：\(detail)"
        case .noSources: return "ed2k 服务器未返回可用源（可能无源，或源均为 LowID）"
        case .protocolError(let detail): return "ed2k 协议错误：\(detail)"
        }
    }
}

// MARK: - Wire helpers

enum Ed2kWire {
    static let protoEdonkey: UInt8 = 0xE3
    static let protoEmuleExt: UInt8 = 0xC5

    /// Frame: protocol byte, u32 LE size (including opcode), opcode, payload.
    static func packet(proto: UInt8 = protoEdonkey, opcode: UInt8, payload: Data = Data()) -> Data {
        var data = Data()
        data.append(proto)
        data.appendLE(UInt32(payload.count + 1))
        data.append(opcode)
        data.append(payload)
        return data
    }

    /// Old-style tag: type, u16 name length, name byte, value.
    static func tag(name: UInt8, string: String) -> Data {
        var data = Data()
        data.append(0x02) // string
        data.appendLE(UInt16(1))
        data.append(name)
        let bytes = Data(string.utf8)
        data.appendLE(UInt16(bytes.count))
        data.append(bytes)
        return data
    }

    static func tag(name: UInt8, uint32 value: UInt32) -> Data {
        var data = Data()
        data.append(0x03) // u32
        data.appendLE(UInt16(1))
        data.append(name)
        data.appendLE(value)
        return data
    }

    static func helloTags(nick: String) -> Data {
        var tags = Data()
        tags.appendLE(UInt32(3))
        tags.append(tag(name: 0x01, string: nick))       // CT_NAME
        tags.append(tag(name: 0x11, uint32: 0x3C))       // CT_VERSION
        tags.append(tag(name: 0x0F, uint32: 4662))       // CT_PORT
        return tags
    }

    static func userHash() -> Data {
        let key = "ed2k.userHash"
        if let stored = UserDefaults.standard.data(forKey: key), stored.count == 16 {
            return stored
        }
        var hash = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        hash[5] = 14   // eMule user-hash markers
        hash[14] = 111
        UserDefaults.standard.set(hash, forKey: key)
        return hash
    }
}

extension Data {
    mutating func appendLE(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendLE(_ value: UInt32) {
        for i in 0..<4 { append(UInt8((value >> (8 * i)) & 0xFF)) }
    }

    mutating func appendLE(_ value: UInt64) {
        for i in 0..<8 { append(UInt8((value >> (8 * i)) & 0xFF)) }
    }

    func u16LE(at offset: Int) -> UInt16? {
        guard offset + 2 <= count else { return nil }
        return UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func u32LE(at offset: Int) -> UInt32? {
        guard offset + 4 <= count else { return nil }
        var value: UInt32 = 0
        for i in 0..<4 { value |= UInt32(self[offset + i]) << (8 * i) }
        return value
    }

    func u64LE(at offset: Int) -> UInt64? {
        guard offset + 8 <= count else { return nil }
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(self[offset + i]) << (8 * i) }
        return value
    }

    static func fromHex(_ hex: String) -> Data? {
        guard hex.count % 2 == 0 else { return nil }
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

// MARK: - TCP connection

final class Ed2kConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "ed2k.connection")

    init(host: String, port: UInt16) {
        connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port) ?? 4662,
            using: .tcp
        )
    }

    func connect(timeout: TimeInterval = 15) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = LockedFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.claim() { continuation.resume() }
                case .failed(let error):
                    if resumed.claim() {
                        continuation.resume(throwing: Ed2kEngineError.connectionFailed("\(error)"))
                    }
                case .cancelled:
                    if resumed.claim() {
                        continuation.resume(throwing: Ed2kEngineError.connectionFailed("连接已取消"))
                    }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                if resumed.claim() {
                    self?.connection.cancel()
                    continuation.resume(throwing: Ed2kEngineError.connectionFailed("连接超时"))
                }
            }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: Ed2kEngineError.connectionFailed("\(error)"))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    func receiveExact(_ count: Int) async throws -> Data {
        var result = Data()
        while result.count < count {
            let remaining = count - result.count
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1,
                                   maximumLength: remaining) { data, _, isComplete, error in
                    if let error {
                        continuation.resume(throwing: Ed2kEngineError.connectionFailed("\(error)"))
                    } else if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if isComplete {
                        continuation.resume(throwing: Ed2kEngineError.connectionFailed("连接被对方关闭"))
                    } else {
                        continuation.resume(returning: Data())
                    }
                }
            }
            if chunk.isEmpty {
                throw Ed2kEngineError.connectionFailed("连接被对方关闭")
            }
            result.append(chunk)
        }
        return result
    }

    struct Packet {
        var proto: UInt8
        var opcode: UInt8
        var payload: Data
    }

    func receivePacket() async throws -> Packet {
        let head = try await receiveExact(5)
        let proto = head[0]
        guard let size = head.u32LE(at: 1), size >= 1, size <= 64 * 1024 * 1024 else {
            throw Ed2kEngineError.protocolError("包长度异常")
        }
        let body = try await receiveExact(Int(size))
        return Packet(proto: proto, opcode: body[0], payload: Data(body.dropFirst()))
    }

    /// Receive with a deadline; returns nil on timeout.
    func receivePacket(timeout: TimeInterval) async throws -> Packet? {
        try await withThrowingTaskGroup(of: Packet?.self) { group in
            group.addTask { try await self.receivePacket() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            if first == nil { cancel() }
            return first
        }
    }

    func cancel() { connection.cancel() }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if value { return false }
        value = true
        return true
    }
}

// MARK: - Download

final class Ed2kDownload: StreamSource, @unchecked Sendable {
    static let chunkSize: Int64 = 9_728_000
    static let blockSize: Int64 = 184_320

    /// Well-known public ed2k servers used only for source lookup of the
    /// file hash the user pasted (protocol bootstrap, like DHT bootstrap
    /// nodes — no content is listed or fetched from them). Verified
    /// responding in public server lists, Dec 2026.
    static let defaultServers: [Ed2kSource] = [
        Ed2kSource(host: "176.123.5.89", port: 4725),   // eMule Sunrise
        Ed2kSource(host: "176.125.242.230", port: 5555), // eNode
        Ed2kSource(host: "91.208.162.87", port: 4232),   // Sharing-Devils No.4
        Ed2kSource(host: "85.17.116.222", port: 6082),   // ed2k-rust
        Ed2kSource(host: "45.82.80.155", port: 5687),    // eMule Security
    ]

    let taskID: UUID
    let fileName: String
    let fileSize: Int64
    let fileHash: Data
    let linkSources: [Ed2kSource]
    let fileURL: URL
    private let stateURL: URL

    var onProgress: ((EngineProgress) -> Void)?
    var onError: ((String) -> Void)?

    private let lock = NSLock()
    private var partHashes: [Data]
    private var intervals: [(start: Int64, end: Int64)] = [] // [start, end)
    private var completedChunks: Set<Int> = []
    private var reservedBlocks: Set<Int64> = []
    private var streamOffset: Int64 = 0
    private var activePeers = 0
    private var running = false
    private var connections: [Ed2kConnection] = []
    private var runTask: Task<Void, Never>?
    private var lastReportTime = Date()
    private var lastReportBytes: Int64 = 0

    var displayName: String { fileName }
    var chunkCount: Int { Int((fileSize + Self.chunkSize - 1) / Self.chunkSize) }

    init(task: DownloadTask, link: Ed2kLink, downloadDirectory: URL) throws {
        guard let name = link.fileName, let size = link.fileSize,
              let hashHex = link.fileHash, let hash = Data.fromHex(hashHex) else {
            throw Ed2kEngineError.badLink
        }
        taskID = task.id
        fileName = name
        fileSize = size
        fileHash = hash
        partHashes = link.partHashes.compactMap { Data.fromHex($0) }
        linkSources = link.sources.compactMap { Self.parseSource($0) }

        let safeName = name.replacingOccurrences(of: "/", with: "_")
        fileURL = downloadDirectory.appendingPathComponent(safeName)
        let stateDir = downloadDirectory.appendingPathComponent(".ed2k", isDirectory: true)
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        stateURL = stateDir.appendingPathComponent("\(hashHex).json")

        loadState()
        prepareFile()
    }

    static func parseSource(_ raw: String) -> Ed2kSource? {
        // s= sources are usually http URLs; accept bare host:port too.
        var text = raw
        if let url = URL(string: raw), let host = url.host {
            return Ed2kSource(host: host, port: UInt16(url.port ?? 4662))
        }
        text = text.replacingOccurrences(of: "ed2k://", with: "")
        let parts = text.split(separator: ":")
        guard parts.count == 2, let port = UInt16(parts[1]) else { return nil }
        return Ed2kSource(host: String(parts[0]), port: port)
    }

    // MARK: Lifecycle

    func start() {
        lock.lock()
        if running { lock.unlock(); return }
        running = true
        lock.unlock()
        reportProgress(state: .downloading)
        runTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    func pause() {
        lock.lock()
        running = false
        let conns = connections
        connections = []
        reservedBlocks = []
        lock.unlock()
        runTask?.cancel()
        conns.forEach { $0.cancel() }
        saveState()
        reportProgress(state: .paused)
    }

    func remove(deleteFiles: Bool) {
        pause()
        if deleteFiles {
            try? FileManager.default.removeItem(at: fileURL)
            try? FileManager.default.removeItem(at: stateURL)
        }
    }

    var isComplete: Bool {
        lock.lock()
        defer { lock.unlock() }
        return completedChunks.count >= chunkCount && chunkCount > 0
    }

    private var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    // MARK: Main loop

    private func runLoop() async {
        if isComplete {
            reportProgress(state: .completed)
            return
        }
        var round = 0
        while isRunning && !isComplete {
            round += 1
            var sources = linkSources
            let discovered = await discoverSources()
            for source in discovered where !sources.contains(source) {
                sources.append(source)
            }
            if sources.isEmpty {
                onError?(Ed2kEngineError.noSources.localizedDescription)
                // Keep retrying; servers/sources come and go.
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                continue
            }
            await downloadFromPeers(sources: Array(sources.prefix(40)))
            if !isComplete && isRunning {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
        if isComplete {
            saveState()
            reportProgress(state: .completed)
        }
    }

    // MARK: Server source discovery

    private func discoverSources() async -> [Ed2kSource] {
        await withTaskGroup(of: [Ed2kSource].self) { group in
            for server in Self.defaultServers {
                group.addTask { [weak self] in
                    guard let self else { return [] }
                    return (try? await self.queryServer(server)) ?? []
                }
            }
            var all: [Ed2kSource] = []
            for await found in group {
                for source in found where !all.contains(source) {
                    all.append(source)
                }
            }
            return all
        }
    }

    private func queryServer(_ server: Ed2kSource) async throws -> [Ed2kSource] {
        let conn = Ed2kConnection(host: server.host, port: server.port)
        defer { conn.cancel() }
        try await conn.connect(timeout: 12)

        var login = Data()
        login.append(Ed2kWire.userHash())
        login.appendLE(UInt32(0)) // client IP: server fills in / LowID
        login.appendLE(UInt16(4662))
        login.append(Ed2kWire.helloTags(nick: "PlayBoxPlus"))
        try await conn.send(Ed2kWire.packet(opcode: 0x01, payload: login))

        // Wait for OP_IDCHANGE (0x40); ignore messages/status meanwhile.
        var loggedIn = false
        for _ in 0..<20 {
            guard let packet = try await conn.receivePacket(timeout: 15) else { break }
            if packet.opcode == 0x40 { loggedIn = true; break }
            if packet.opcode == 0x05 { throw Ed2kEngineError.protocolError("服务器拒绝登录") }
        }
        guard loggedIn else { throw Ed2kEngineError.protocolError("服务器登录超时") }

        var request = Data()
        request.append(fileHash)
        request.appendLE(UInt32(truncatingIfNeeded: fileSize))
        try await conn.send(Ed2kWire.packet(opcode: 0x19, payload: request)) // OP_GETSOURCES

        for _ in 0..<20 {
            guard let packet = try await conn.receivePacket(timeout: 15) else { break }
            if packet.opcode == 0x42 { // OP_FOUNDSOURCES
                return Self.parseFoundSources(packet.payload)
            }
        }
        return []
    }

    static func parseFoundSources(_ payload: Data) -> [Ed2kSource] {
        // hash(16) + count(u8) + count * (ip 4 bytes + port u16 LE)
        guard payload.count >= 17 else { return [] }
        let count = Int(payload[16])
        var sources: [Ed2kSource] = []
        var offset = 17
        for _ in 0..<count {
            guard offset + 6 <= payload.count else { break }
            let a = payload[offset], b = payload[offset + 1]
            let c = payload[offset + 2], d = payload[offset + 3]
            let port = payload.u16LE(at: offset + 4) ?? 0
            offset += 6
            // LowID clients are encoded as a small integer ID, not an IP;
            // they need a server callback (not implemented), so skip.
            if c == 0 && d == 0 { continue }
            if port == 0 { continue }
            sources.append(Ed2kSource(host: "\(a).\(b).\(c).\(d)", port: port))
        }
        return sources
    }

    // MARK: Peer transfer

    private func downloadFromPeers(sources: [Ed2kSource]) async {
        let maxConcurrent = 6
        var index = 0
        await withTaskGroup(of: Void.self) { group in
            func spawnNext() {
                guard index < sources.count, isRunning, !isComplete else { return }
                let source = sources[index]
                index += 1
                group.addTask { [weak self] in
                    await self?.peerSession(source)
                }
            }
            for _ in 0..<min(maxConcurrent, sources.count) { spawnNext() }
            while await group.next() != nil {
                if isRunning && !isComplete { spawnNext() }
            }
        }
    }

    private func peerSession(_ source: Ed2kSource) async {
        let conn = Ed2kConnection(host: source.host, port: source.port)
        lock.lock()
        connections.append(conn)
        activePeers += 1
        lock.unlock()
        defer {
            conn.cancel()
            lock.lock()
            connections.removeAll { $0 === conn }
            activePeers = max(0, activePeers - 1)
            lock.unlock()
        }

        var myReserved: [Int64] = []
        defer {
            lock.lock()
            for start in myReserved { reservedBlocks.remove(start) }
            lock.unlock()
        }
        do {
            try await conn.connect(timeout: 15)

            // OP_HELLO: hash size byte, user hash, ip, port, tags.
            var hello = Data()
            hello.append(16)
            hello.append(Ed2kWire.userHash())
            hello.appendLE(UInt32(0))
            hello.appendLE(UInt16(4662))
            hello.append(Ed2kWire.helloTags(nick: "PlayBoxPlus"))
            try await conn.send(Ed2kWire.packet(opcode: 0x01, payload: hello))

            var peerParts: [Bool]?
            var accepted = false
            var requestedHashSet = false
            var pending: [(start: Int64, end: Int64)] = []

            // Ask for the file, then (if needed) the hash set, then a slot.
            try await conn.send(Ed2kWire.packet(opcode: 0x4F, payload: fileHash)) // OP_SETREQFILEID

            while isRunning && !isComplete {
                if accepted && pending.isEmpty {
                    pending = reserveBlocks(peerParts: peerParts, count: 3)
                    myReserved = pending.map { $0.start }
                    if pending.isEmpty {
                        // Nothing this peer can give us right now.
                        return
                    }
                    try await sendBlockRequest(conn: conn, blocks: pending)
                }

                guard let packet = try await conn.receivePacket(timeout: 120) else {
                    return
                }
                switch (packet.proto, packet.opcode) {
                case (Ed2kWire.protoEdonkey, 0x4C): // OP_HELLOANSWER
                    break
                case (Ed2kWire.protoEdonkey, 0x50): // OP_FILESTATUS
                    peerParts = Self.parseFileStatus(packet.payload)
                    if partHashes.isEmpty && chunkCount > 1 && !requestedHashSet {
                        requestedHashSet = true
                        try await conn.send(Ed2kWire.packet(opcode: 0x51, payload: fileHash))
                    } else if !accepted {
                        try await conn.send(Ed2kWire.packet(opcode: 0x54, payload: fileHash))
                    }
                case (Ed2kWire.protoEdonkey, 0x52): // OP_HASHSETANSWER
                    if let hashes = Self.parseHashSet(packet.payload), !hashes.isEmpty {
                        lock.lock()
                        if partHashes.isEmpty { partHashes = hashes }
                        lock.unlock()
                        saveState()
                    }
                    if !accepted {
                        try await conn.send(Ed2kWire.packet(opcode: 0x54, payload: fileHash))
                    }
                case (Ed2kWire.protoEdonkey, 0x48): // OP_FILEREQANSNOFIL
                    return
                case (Ed2kWire.protoEdonkey, 0x55): // OP_ACCEPTUPLOADREQ
                    accepted = true
                case (Ed2kWire.protoEdonkey, 0x5C): // OP_QUEUERANKING
                    // Stay queued; peer will send ACCEPT when our turn comes.
                    break
                case (Ed2kWire.protoEdonkey, 0x46): // OP_SENDINGPART
                    if let (start, data) = Self.parseSendingPart(packet.payload, wide: false) {
                        writeBlock(start: start, data: data)
                        pending = Self.trimPending(pending, receivedStart: start, receivedEnd: start + Int64(data.count))
                    }
                case (Ed2kWire.protoEmuleExt, 0xA2): // OP_SENDINGPART_I64
                    if let (start, data) = Self.parseSendingPart(packet.payload, wide: true) {
                        writeBlock(start: start, data: data)
                        pending = Self.trimPending(pending, receivedStart: start, receivedEnd: start + Int64(data.count))
                    }
                case (Ed2kWire.protoEmuleExt, 0x40): // OP_COMPRESSEDPART
                    if let (start, data) = Self.parseCompressedPart(packet.payload) {
                        writeBlock(start: start, data: data)
                        pending = Self.trimPending(pending, receivedStart: start, receivedEnd: start + Int64(data.count))
                    }
                case (Ed2kWire.protoEdonkey, 0x49), (Ed2kWire.protoEdonkey, 0x56):
                    return // end of download / cancel transfer
                default:
                    break // mule info, source exchange, etc.: ignore
                }
            }
        } catch {
            // Peer failed; the defer above releases its block
            // reservations and the scheduler tries the next source.
        }
    }

    private func sendBlockRequest(conn: Ed2kConnection,
                                  blocks: [(start: Int64, end: Int64)]) async throws {
        if fileSize > 0xFFFF_FFFF {
            var payload = Data()
            payload.append(fileHash)
            for i in 0..<3 {
                let block = i < blocks.count ? blocks[i] : (start: Int64(0), end: Int64(0))
                payload.appendLE(UInt64(block.start))
                payload.appendLE(UInt64(block.end))
            }
            try await conn.send(Ed2kWire.packet(proto: Ed2kWire.protoEmuleExt,
                                                opcode: 0xA3, payload: payload))
        } else {
            var payload = Data()
            payload.append(fileHash)
            for i in 0..<3 {
                let block = i < blocks.count ? blocks[i] : (start: Int64(0), end: Int64(0))
                payload.appendLE(UInt32(block.start))
                payload.appendLE(UInt32(block.end))
            }
            try await conn.send(Ed2kWire.packet(opcode: 0x47, payload: payload))
        }
    }

    static func parseFileStatus(_ payload: Data) -> [Bool]? {
        // hash(16) + part count(u16) + bitfield, LSB first per byte.
        guard payload.count >= 18, let count = payload.u16LE(at: 16) else { return nil }
        var parts: [Bool] = []
        for i in 0..<Int(count) {
            let byteIndex = 18 + i / 8
            guard byteIndex < payload.count else { break }
            parts.append((payload[byteIndex] >> (i % 8)) & 1 == 1)
        }
        return parts
    }

    static func parseHashSet(_ payload: Data) -> [Data]? {
        // hash(16) + count(u16) + count * 16-byte part hashes.
        guard payload.count >= 18, let count = payload.u16LE(at: 16) else { return nil }
        var hashes: [Data] = []
        var offset = 18
        for _ in 0..<Int(count) {
            guard offset + 16 <= payload.count else { break }
            hashes.append(payload.subdata(in: offset..<(offset + 16)))
            offset += 16
        }
        return hashes
    }

    static func parseSendingPart(_ payload: Data, wide: Bool) -> (start: Int64, data: Data)? {
        if wide {
            guard payload.count > 32,
                  let start = payload.u64LE(at: 16),
                  let end = payload.u64LE(at: 24), end > start else { return nil }
            return (Int64(start), payload.dropFirst(32))
        }
        guard payload.count > 24,
              let start = payload.u32LE(at: 16),
              let end = payload.u32LE(at: 20), end > start else { return nil }
        return (Int64(start), payload.dropFirst(24))
    }

    static func parseCompressedPart(_ payload: Data) -> (start: Int64, data: Data)? {
        // hash(16) + start(u32) + compressed size(u32) + zlib stream.
        // The uncompressed length is not sent; inflate into a block-sized
        // buffer (a block is at most 184320 bytes).
        guard payload.count > 24, let start = payload.u32LE(at: 16) else { return nil }
        let compressed = payload.dropFirst(24)
        var output = Data(count: Int(blockSize))
        let written = output.withUnsafeMutableBytes { dst -> Int in
            compressed.withUnsafeBytes { src -> Int in
                guard let dstBase = dst.baseAddress, let srcBase = src.baseAddress else { return 0 }
                return compression_decode_buffer(
                    dstBase.assumingMemoryBound(to: UInt8.self), Int(blockSize),
                    srcBase.assumingMemoryBound(to: UInt8.self), compressed.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        return (Int64(start), output.prefix(written))
    }

    static func trimPending(_ pending: [(start: Int64, end: Int64)],
                            receivedStart: Int64, receivedEnd: Int64) -> [(start: Int64, end: Int64)] {
        pending.compactMap { block in
            if receivedStart <= block.start && receivedEnd >= block.end { return nil }
            if receivedStart <= block.start && receivedEnd > block.start {
                return (start: receivedEnd, end: block.end)
            }
            return block
        }
    }

    // MARK: Block scheduling / storage

    /// Reserve up to `count` blocks this peer has. Order: from the
    /// streaming playhead forward (head first initially), one slot kept
    /// for the tail chunk (MP4 moov) until it is complete.
    private func reserveBlocks(peerParts: [Bool]?, count: Int) -> [(start: Int64, end: Int64)] {
        lock.lock()
        defer { lock.unlock() }

        func peerHas(_ offset: Int64) -> Bool {
            guard let peerParts else { return true }
            let chunk = Int(offset / Self.chunkSize)
            return chunk < peerParts.count && peerParts[chunk]
        }
        func isDownloaded(_ start: Int64, _ end: Int64) -> Bool {
            intervals.contains { $0.start <= start && $0.end >= end }
        }

        var result: [(start: Int64, end: Int64)] = []
        let tailStart = max(0, (Int64(chunkCount) - 1) * Self.chunkSize)
        let tailDone = completedChunks.contains(chunkCount - 1)

        func consider(_ start: Int64) {
            guard result.count < count else { return }
            let chunkEnd = min(fileSize, (start / Self.chunkSize + 1) * Self.chunkSize)
            let end = min(start + Self.blockSize, chunkEnd)
            guard end > start, !reservedBlocks.contains(start),
                  !isDownloaded(start, end), peerHas(start) else { return }
            reservedBlocks.insert(start)
            result.append((start: start, end: end))
        }

        // Tail boost: one block from the last chunk.
        if !tailDone && chunkCount > 1 {
            var offset = tailStart
            while offset < fileSize && result.isEmpty {
                consider(offset)
                offset += Self.blockSize
            }
        }
        // From playhead forward, then wrap to the beginning.
        var offset = (streamOffset / Self.blockSize) * Self.blockSize
        while offset < fileSize && result.count < count {
            consider(offset)
            offset += Self.blockSize
        }
        offset = 0
        while offset < streamOffset && result.count < count {
            consider(offset)
            offset += Self.blockSize
        }
        return result
    }

    private func writeBlock(start: Int64, data: Data) {
        guard start >= 0, start < fileSize, !data.isEmpty else { return }
        let trimmed = data.prefix(Int(min(Int64(data.count), fileSize - start)))
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            try? handle.seek(toOffset: UInt64(start))
            try? handle.write(contentsOf: trimmed)
            try? handle.close()
        }
        lock.lock()
        addInterval(start: start, end: start + Int64(trimmed.count))
        reservedBlocks.remove(start)
        let chunksToVerify = newlyCoveredChunks()
        lock.unlock()

        for chunk in chunksToVerify {
            verifyChunk(chunk)
        }
        saveState()
        reportProgress(state: isComplete ? .completed : .downloading)
    }

    private func addInterval(start: Int64, end: Int64) {
        intervals.append((start: start, end: end))
        intervals.sort { $0.start < $1.start }
        var merged: [(start: Int64, end: Int64)] = []
        for interval in intervals {
            if let last = merged.last, interval.start <= last.end {
                merged[merged.count - 1] = (start: last.start, end: max(last.end, interval.end))
            } else {
                merged.append(interval)
            }
        }
        intervals = merged
    }

    private func newlyCoveredChunks() -> [Int] {
        var result: [Int] = []
        for chunk in 0..<chunkCount where !completedChunks.contains(chunk) {
            let start = Int64(chunk) * Self.chunkSize
            let end = min(fileSize, start + Self.chunkSize)
            if intervals.contains(where: { $0.start <= start && $0.end >= end }) {
                result.append(chunk)
            }
        }
        return result
    }

    private func verifyChunk(_ chunk: Int) {
        let start = Int64(chunk) * Self.chunkSize
        let end = min(fileSize, start + Self.chunkSize)
        lock.lock()
        let expected: Data?
        if chunkCount == 1 {
            expected = fileHash
        } else if chunk < partHashes.count {
            expected = partHashes[chunk]
        } else {
            expected = nil
        }
        lock.unlock()

        var ok = true
        if let expected, let data = readRange(offset: start, length: end - start) {
            ok = MD4.hash(data) == expected
        }
        lock.lock()
        if ok {
            completedChunks.insert(chunk)
        } else {
            // Corrupt chunk: drop its intervals and download it again.
            intervals = intervals.flatMap { interval -> [(start: Int64, end: Int64)] in
                if interval.end <= start || interval.start >= end { return [interval] }
                var pieces: [(start: Int64, end: Int64)] = []
                if interval.start < start { pieces.append((start: interval.start, end: start)) }
                if interval.end > end { pieces.append((start: end, end: interval.end)) }
                return pieces
            }
        }
        lock.unlock()
    }

    private func readRange(offset: Int64, length: Int64) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(offset))
            var result = Data()
            while Int64(result.count) < length {
                guard let part = try handle.read(upToCount: Int(length) - result.count),
                      !part.isEmpty else { break }
                result.append(part)
            }
            return result
        } catch {
            return nil
        }
    }

    private func prepareFile() {
        let manager = FileManager.default
        if !manager.fileExists(atPath: fileURL.path) {
            manager.createFile(atPath: fileURL.path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            // Pre-size (sparse) so streaming reads at any offset succeed
            // once the engine marks the range available.
            try? handle.truncate(atOffset: UInt64(fileSize))
            try? handle.close()
        }
    }

    // MARK: StreamSource

    func isRangeAvailable(offset: Int64, length: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let end = min(fileSize, offset + length)
        return intervals.contains { $0.start <= offset && $0.end >= end }
    }

    func prioritizeRange(offset: Int64, length: Int64) {
        lock.lock()
        streamOffset = max(0, min(offset, max(0, fileSize - 1)))
        lock.unlock()
    }

    // MARK: Progress / persistence

    private func reportProgress(state: TaskStatus) {
        lock.lock()
        let downloaded = intervals.reduce(Int64(0)) { $0 + ($1.end - $1.start) }
        let peers = activePeers
        let now = Date()
        let elapsed = now.timeIntervalSince(lastReportTime)
        var rate: Int64 = 0
        if elapsed >= 0.5 {
            rate = Int64(Double(max(0, downloaded - lastReportBytes)) / elapsed)
            lastReportTime = now
            lastReportBytes = downloaded
        }
        lock.unlock()

        onProgress?(EngineProgress(
            taskID: taskID,
            fractionComplete: fileSize > 0 ? Double(downloaded) / Double(fileSize) : 0,
            downloadedBytes: downloaded,
            downloadRate: rate,
            uploadRate: 0,
            peers: peers,
            seeds: 0,
            state: state,
            files: [EngineFileInfo(index: 0, path: fileName,
                                   length: fileSize, downloadedBytes: downloaded)],
            totalSize: fileSize
        ))
    }

    private struct PersistedState: Codable {
        var completedChunks: [Int]
        var intervals: [[Int64]]
        var partHashes: [String]
    }

    private func loadState() {
        guard let data = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(PersistedState.self, from: data) else {
            return
        }
        completedChunks = Set(state.completedChunks)
        intervals = state.intervals.compactMap {
            $0.count == 2 ? (start: $0[0], end: $0[1]) : nil
        }
        if partHashes.isEmpty {
            partHashes = state.partHashes.compactMap { Data.fromHex($0) }
        }
        // If the data file vanished, forget the resume state.
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            completedChunks = []
            intervals = []
        }
    }

    private func saveState() {
        lock.lock()
        let state = PersistedState(
            completedChunks: Array(completedChunks).sorted(),
            intervals: intervals.map { [$0.start, $0.end] },
            partHashes: partHashes.map { $0.hexString }
        )
        lock.unlock()
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }
}
