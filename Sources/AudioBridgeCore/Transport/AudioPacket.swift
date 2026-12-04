import Foundation

/// The datagram format shared with the transport sidecar (TransportService/ipc.go).
///
///     offset size field
///     0      1    version (1)
///     1      1    type (1 = Opus)
///     2      2    frameCount, UInt16 LE (48 kHz frames in this packet)
///     4      4    sequence, UInt32 LE (wraps)
///     8      8    sampleTime, UInt64 LE (48 kHz frames since the stream started)
///     16     n    Opus packet (1...1276 bytes)
public enum AudioPacket {
    public static let version: UInt8 = 1
    public static let typeOpus: UInt8 = 1
    public static let headerSize = 16
    public static let maxPayload = 1276

    public struct Header: Equatable {
        public var frameCount: UInt16
        public var sequence: UInt32
        public var sampleTime: UInt64
        public init(frameCount: UInt16, sequence: UInt32, sampleTime: UInt64) {
            self.frameCount = frameCount
            self.sequence = sequence
            self.sampleTime = sampleTime
        }
    }

    public enum ParseError: Error { case short, version, type, payload }

    public static func encode(_ h: Header, payload: Data) -> Data {
        var d = Data(capacity: headerSize + payload.count)
        d.append(version)
        d.append(typeOpus)
        withUnsafeBytes(of: h.frameCount.littleEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: h.sequence.littleEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: h.sampleTime.littleEndian) { d.append(contentsOf: $0) }
        d.append(payload)
        return d
    }

    public static func parse(_ d: Data) throws -> (Header, Data) {
        guard d.count >= headerSize else { throw ParseError.short }
        let b = [UInt8](d.prefix(headerSize))
        guard b[0] == version else { throw ParseError.version }
        guard b[1] == typeOpus else { throw ParseError.type }
        func le<T: FixedWidthInteger>(_ off: Int, _: T.Type) -> T {
            var v: T = 0
            for i in 0..<MemoryLayout<T>.size { v |= T(b[off + i]) << (8 * i) }
            return v
        }
        let payload = d.dropFirst(headerSize)
        guard !payload.isEmpty, payload.count <= maxPayload else { throw ParseError.payload }
        return (Header(frameCount: le(2, UInt16.self), sequence: le(4, UInt32.self), sampleTime: le(8, UInt64.self)), Data(payload))
    }
}
