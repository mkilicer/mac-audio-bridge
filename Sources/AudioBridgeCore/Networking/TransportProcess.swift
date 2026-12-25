import Darwin
import Foundation

/// Status of one receiving browser, as reported by the transport sidecar.
public struct PeerInfo: Equatable, Sendable, Identifiable {
    public var id: String
    public var session: String
    public var remote: String
    public var state: String
    public var seconds: Int
    /// Measured by the phone's browser (WebRTC getStats), not by the Mac.
    public var rttMs: Double?
    public var jitterBufferMs: Double?
    public var packetsLost: Int?
    public var packetsReceived: Int?
    public var concealedPct: Double?
}

public struct TransportStatus: Equatable, Sendable {
    public var peers: [PeerInfo] = []
    public var sessions = 0
    public var packetsIn: UInt64 = 0
    public var packetsBad: UInt64 = 0
    public var seqGaps: UInt64 = 0
    public init() {}
}

public enum TransportEvent: Equatable, Sendable {
    case listening(port: Int, addresses: [NetworkAddress])
    /// The Mac's LAN addresses changed since `listening`.
    case addresses([NetworkAddress])
    case pairing(token: String, expiresAt: Date)
    case paired(session: String, remote: String)
    case revoked(sessions: Int)
    case status(TransportStatus)
    case portError(String)
    case fatal(String)
    case stopped
    case exited(code: Int32)
}

public struct NetworkAddress: Equatable, Hashable, Sendable {
    public var interface: String
    public var ip: String
    public init(interface: String, ip: String) {
        self.interface = interface
        self.ip = ip
    }
}

/// A private (0700) temporary directory holding the audio socket. Cleanup only unlinks the one
/// socket file and then rmdir()s the directory, which fails harmlessly unless it is empty: it
/// can never delete anything else.
struct SocketDirectory {
    let path: String
    let socketPath: String

    init() throws {
        let base = NSTemporaryDirectory()
        guard base.hasPrefix("/"), base.count > 1 else { throw POSIXError(.ENOENT) }
        var template = Array((base as NSString).appendingPathComponent("mab.XXXXXX").utf8CString)
        let made: String? = template.withUnsafeMutableBufferPointer { buf in
            guard let p = mkdtemp(buf.baseAddress) else { return nil }
            return String(cString: p) // copied while the buffer is still alive
        }
        guard let made, made.hasPrefix(base), (made as NSString).lastPathComponent.hasPrefix("mab.") else {
            throw POSIXError(.EIO)
        }
        path = made
        socketPath = (made as NSString).appendingPathComponent("a.sock")
        guard socketPath.utf8.count < 104 else { throw POSIXError(.ENAMETOOLONG) }
    }

    func remove() {
        var st = stat()
        if lstat(socketPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK {
            unlink(socketPath)
        }
        rmdir(path)
    }
}

/// Runs the bundled `mab-transport` helper (Go + Pion) as a child process.
/// Control: JSON lines on its stdin. Events: JSON lines on its stdout. Audio: unixgram socket.
/// Closing stdin makes the helper shut down, so it cannot outlive the app.
public final class TransportProcess {
    public struct Options {
        public var executable: URL
        public var webDirectory: URL
        public var port: Int
        public var maxClients: Int
        public var loopback = false
        public init(executable: URL, webDirectory: URL, port: Int, maxClients: Int) {
            self.executable = executable
            self.webDirectory = webDirectory
            self.port = port
            self.maxClients = maxClients
        }
    }

    public var socketPath: String { socketDir.socketPath }
    private let socketDir: SocketDirectory
    private let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private var lineBuffer = Data()
    private let onEvent: (TransportEvent) -> Void
    private let queue = DispatchQueue(label: "MacAudioBridge.Transport")
    private var terminated = false

    /// `onEvent` is called on the main queue.
    public init(options: Options, onEvent: @escaping (TransportEvent) -> Void) throws {
        self.onEvent = onEvent
        socketDir = try SocketDirectory()

        process.executableURL = options.executable
        var args = [
            "-port", String(options.port), "-web", options.webDirectory.path,
            "-socket", socketDir.socketPath, "-max-clients", String(options.maxClients),
        ]
        if options.loopback { args.append("-loopback") }
        process.arguments = args
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        process.terminationHandler = { [weak self] p in
            let code = p.terminationStatus
            DispatchQueue.main.async { self?.onEvent(.exited(code: code)) }
        }
        stdout.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard let self, !data.isEmpty else { return }
            self.queue.async { self.consume(data) }
        }
        stderr.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            if !data.isEmpty { FileHandle.standardError.write(data) } // the helper never logs tokens
        }
    }

    deinit { terminate() }

    public func run() throws {
        try process.run()
    }

    public var isRunning: Bool { process.isRunning }

    public func send(command: String, value: Int? = nil) {
        var obj: [String: Any] = ["cmd": command]
        if let value { obj["value"] = value }
        guard process.isRunning, var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0a)
        try? stdin.fileHandleForWriting.write(contentsOf: data)
    }

    /// Asks the helper to stop, waits briefly, then kills it if needed. Idempotent.
    public func terminate() {
        guard !terminated else { return }
        terminated = true
        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil
        if process.isRunning {
            send(command: "shutdown")
            try? stdin.fileHandleForWriting.close()
            let deadline = Date().addingTimeInterval(2)
            while process.isRunning && Date() < deadline { usleep(20_000) }
            if process.isRunning { process.terminate() }
        }
        socketDir.remove()
    }

    private func consume(_ data: Data) {
        lineBuffer.append(data)
        if lineBuffer.count > 1 << 20 { lineBuffer.removeAll() } // bounded
        while let nl = lineBuffer.firstIndex(of: 0x0a) {
            let line = lineBuffer[lineBuffer.startIndex..<nl]
            lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
            if let ev = Self.parse(line: Data(line)) {
                DispatchQueue.main.async { self.onEvent(ev) }
            }
        }
    }

    private static func parseAddresses(_ obj: [String: Any]) -> [NetworkAddress] {
        (obj["addresses"] as? [String] ?? []).compactMap { s in
            let parts = s.split(separator: "=", maxSplits: 1).map(String.init)
            return parts.count == 2 ? NetworkAddress(interface: parts[0], ip: parts[1]) : nil
        }
    }

    static func parse(line: Data) -> TransportEvent? {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let event = obj["event"] as? String else { return nil }
        switch event {
        case "listening":
            return .listening(port: obj["port"] as? Int ?? 0, addresses: parseAddresses(obj))
        case "addresses":
            return .addresses(parseAddresses(obj))
        case "pairing":
            let exp = (obj["expiresAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
            return .pairing(token: obj["token"] as? String ?? "", expiresAt: exp)
        case "paired":
            return .paired(session: obj["session"] as? String ?? "", remote: obj["remote"] as? String ?? "")
        case "revoked":
            return .revoked(sessions: obj["sessions"] as? Int ?? 0)
        case "status":
            var st = TransportStatus()
            st.sessions = obj["sessions"] as? Int ?? 0
            st.packetsIn = (obj["packetsIn"] as? NSNumber)?.uint64Value ?? 0
            st.packetsBad = (obj["packetsBad"] as? NSNumber)?.uint64Value ?? 0
            st.seqGaps = (obj["seqGaps"] as? NSNumber)?.uint64Value ?? 0
            st.peers = (obj["peers"] as? [[String: Any]] ?? []).map { p in
                let s = p["stats"] as? [String: Any]
                return PeerInfo(id: p["id"] as? String ?? "", session: p["session"] as? String ?? "",
                                remote: p["remote"] as? String ?? "", state: p["state"] as? String ?? "",
                                seconds: p["seconds"] as? Int ?? 0,
                                rttMs: s?["rttMs"] as? Double, jitterBufferMs: s?["jitterBufferMs"] as? Double,
                                packetsLost: s?["packetsLost"] as? Int, packetsReceived: s?["packetsReceived"] as? Int,
                                concealedPct: s?["concealedPct"] as? Double)
            }
            return .status(st)
        case "portError":
            return .portError(obj["error"] as? String ?? "")
        case "fatal":
            return .fatal(obj["error"] as? String ?? "")
        case "stopped":
            return .stopped
        default:
            return nil
        }
    }
}
