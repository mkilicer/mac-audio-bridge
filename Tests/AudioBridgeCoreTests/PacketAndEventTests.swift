@testable import AudioBridgeCore
import Foundation
import Testing

@Suite struct PacketAndEventTests {
    // Same vector as TestAudioPacketGoldenVector in TransportService/unit_test.go.
    @Test func headerLayoutMatchesGoldenVector() {
        let d = AudioPacket.encode(.init(frameCount: 960, sequence: 0x0102_0304, sampleTime: 0x0102_0304_0506_0708), payload: Data([0xaa]))
        #expect(d.map { String(format: "%02x", $0) }.joined() == "0101c003040302010807060504030201aa")
    }

    @Test func roundTripAndRejects() throws {
        let h = AudioPacket.Header(frameCount: 960, sequence: .max, sampleTime: 1 << 40)
        let (h2, p) = try AudioPacket.parse(AudioPacket.encode(h, payload: Data([1, 2, 3])))
        #expect(h2 == h)
        #expect(p == Data([1, 2, 3]))
        let good = AudioPacket.encode(h, payload: Data([1]))
        #expect(throws: AudioPacket.ParseError.short) { try AudioPacket.parse(good.prefix(10)) }
        var bad = good; bad[0] = 2
        #expect(throws: AudioPacket.ParseError.version) { try AudioPacket.parse(bad) }
        bad = good; bad[1] = 9
        #expect(throws: AudioPacket.ParseError.type) { try AudioPacket.parse(bad) }
        #expect(throws: AudioPacket.ParseError.payload) { try AudioPacket.parse(good.prefix(16)) }
        #expect(throws: AudioPacket.ParseError.payload) { try AudioPacket.parse(AudioPacket.encode(h, payload: Data(count: 1277))) }
    }

    @Test func parsesTransportEvents() {
        func ev(_ s: String) -> TransportEvent? { TransportProcess.parse(line: Data(s.utf8)) }
        #expect(ev(#"{"event":"listening","port":8766,"addresses":["en0=192.168.1.5","bad"]}"#)
            == .listening(port: 8766, addresses: [NetworkAddress(interface: "en0", ip: "192.168.1.5")]))
        #expect(ev(#"{"event":"addresses","addresses":["en1=10.0.0.4"]}"#)
            == .addresses([NetworkAddress(interface: "en1", ip: "10.0.0.4")]))
        if case let .pairing(tok, exp) = ev(#"{"event":"pairing","token":"abc","expiresAt":"2026-12-04T12:10:00Z"}"#) {
            #expect(tok == "abc")
            #expect(exp == ISO8601DateFormatter().date(from: "2026-12-04T12:10:00Z"))
        } else {
            Issue.record("pairing not parsed")
        }
        if case let .status(st) = ev(#"{"event":"status","sessions":1,"packetsIn":50,"peers":[{"id":"p1","state":"connected","seconds":3,"stats":{"rttMs":4.5,"jitterBufferMs":40,"packetsLost":1,"packetsReceived":100}}]}"#) {
            #expect(st.packetsIn == 50)
            #expect(st.peers.first?.rttMs == 4.5)
            #expect(st.peers.first?.jitterBufferMs == 40)
            #expect(st.peers.first?.packetsLost == 1)
        } else {
            Issue.record("status not parsed")
        }
        #expect(ev("not json") == nil)
        #expect(ev(#"{"event":"unknown"}"#) == nil)
    }

    @Test func socketDirectoryIsPrivateTempAndCleansOnlyItself() throws {
        let d = try SocketDirectory()
        #expect(d.path.hasPrefix(NSTemporaryDirectory()))
        #expect((d.path as NSString).lastPathComponent.hasPrefix("mab."))
        let keep = (d.path as NSString).appendingPathComponent("keep.txt")
        FileManager.default.createFile(atPath: keep, contents: Data("x".utf8))
        d.remove() // must not delete a regular file, so the directory stays
        #expect(FileManager.default.fileExists(atPath: keep))
        try FileManager.default.removeItem(atPath: keep)
        d.remove()
        #expect(!FileManager.default.fileExists(atPath: d.path))
    }
}
