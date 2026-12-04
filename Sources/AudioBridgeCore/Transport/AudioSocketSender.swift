import Darwin
import Foundation

/// Sends audio datagrams to the sidecar's unixgram socket without ever blocking: if the
/// sidecar falls behind, packets are dropped and counted instead of queueing up (old audio is
/// worthless for live playback).
public final class AudioSocketSender {
    private var fd: Int32 = -1
    private var addr = sockaddr_un()
    public private(set) var sent: UInt64 = 0
    public private(set) var dropped: UInt64 = 0

    public init(path: String) throws {
        fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var size: Int32 = 64 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var nosig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(fd)
            fd = -1
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    }

    deinit { close() }

    public func close() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
    }

    @discardableResult
    public func send(_ data: Data) -> Bool {
        guard fd >= 0 else { dropped += 1; return false }
        let n = data.withUnsafeBytes { buf -> Int in
            withUnsafePointer(to: &addr) { ap in
                ap.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
        }
        if n == data.count { sent += 1; return true }
        dropped += 1
        return false
    }
}
