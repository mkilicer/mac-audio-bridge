@testable import AudioBridgeCore
import CAudioRing
import Foundation
import Testing

@Suite struct AudioProcessingTests {
    func sine(rate: Double, freq: Double, seconds: Double) -> [Float] {
        let n = Int(rate * seconds)
        var out = [Float](repeating: 0, count: n * 2)
        for i in 0..<n { out[2 * i] = Float(0.5 * sin(2 * .pi * freq * Double(i) / rate)) } // right stays silent
        return out
    }

    func convert(rate: Double, input: [Float]) throws -> (l: [Float], r: [Float]) {
        let c = try AudioFormatConverter(inputRate: rate)
        var l: [Float] = [], r: [Float] = []
        let frames = input.count / 2
        var off = 0
        while off < frames {
            let n = min(1024, frames - off)
            input.withUnsafeBufferPointer { b in
                c.process(interleaved: b.baseAddress! + 2 * off, frames: n) { lp, rp, m in
                    l.append(contentsOf: UnsafeBufferPointer(start: lp, count: m))
                    r.append(contentsOf: UnsafeBufferPointer(start: rp, count: m))
                }
            }
            off += n
        }
        return (l, r)
    }

    func zeroCrossings(_ x: ArraySlice<Float>) -> Int {
        var n = 0
        var prev = x.first ?? 0
        for v in x.dropFirst() { if (prev < 0) != (v < 0) { n += 1 }; prev = v }
        return n
    }

    @Test func passthroughAt48k() throws {
        let (l, r) = try convert(rate: 48000, input: sine(rate: 48000, freq: 1000, seconds: 0.5))
        #expect(l.count == 24000)
        #expect(r.allSatisfy { $0 == 0 })
    }

    @Test(arguments: [44100.0, 96000.0, 32000.0])
    func resamplesTo48kKeepingPitchAndChannels(rate: Double) throws {
        let (l, r) = try convert(rate: rate, input: sine(rate: rate, freq: 500, seconds: 1))
        #expect(abs(l.count - 48000) <= 400)
        // 500 Hz over ~1 s = ~1000 zero crossings; ignore converter edges.
        let mid = l[2400..<(l.count - 2400)]
        let expected = 1000.0 * Double(mid.count) / 48000
        #expect(abs(Double(zeroCrossings(mid)) - expected) <= 4)
        #expect(r.map { abs($0) }.max()! < 0.001)
    }

    @Test func opusPacketsAreStereo20msAndBounded() throws {
        let enc = try OpusEncoder()
        let src = sine(rate: 48000, freq: 440, seconds: 0.5)
        var l = [Float](repeating: 0, count: 960), r = l
        var sizes: [Int] = []
        for k in 0..<25 {
            for i in 0..<960 { l[i] = src[2 * (k * 960 + i)]; r[i] = l[i] * 0.5 }
            if let p = enc.encode(left: l, right: r) {
                sizes.append(p.count)
                // TOC byte: config 0...31 in the top 5 bits, stereo flag bit 2.
                let toc = p[0]
                #expect(toc & 0x04 != 0, "stereo flag")
                let config = Int(toc >> 3)
                // 20 ms frame: CELT FB config 31 or SILK/hybrid 20 ms configs.
                #expect([1, 5, 9, 13, 15, 19, 23, 27, 31].contains(config), "config \(config)")
            }
        }
        #expect(sizes.count >= 24)
        #expect(sizes.allSatisfy { $0 > 0 && $0 <= AudioPacket.maxPayload })
        let kbps = Double(sizes.reduce(0, +) * 8) / (Double(sizes.count) * 0.02) / 1000
        #expect(kbps > 64 && kbps < 200, "bitrate \(kbps)")
    }

    @Test func pipelineProducesContinuousPacketsAndDropsStaleAudio() async throws {
        let ring = mab_ring_create(1 << 15)!
        defer { mab_ring_destroy(ring) }
        // Stale audio before start must be discarded, never sent.
        let stale = [Float](repeating: 0.1, count: 9600 * 2)
        stale.withUnsafeBufferPointer { b in mab_ring_write_stereo(ring, b.baseAddress, 2, b.baseAddress! + 1, 2, 9600) }

        let collected = Collected()
        let tone = TestToneSource(ring: ring, sampleRate: 44100)
        let pipe = AudioPipeline(ring: ring, inputRate: 44100) { collected.append($0) }
        try pipe.start()
        let clock = ContinuousClock()
        let began = clock.now
        try tone.start()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        tone.stop()
        let elapsed = clock.now - began
        pipe.stop()

        // One packet per 20 ms of tone actually produced (the sleep may overshoot on a busy
        // machine). The 9600 stale frames would add 10 more packets if they were sent.
        let packets = try collected.all.map { try AudioPacket.parse($0).0 }
        let expected = Int((Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18) / 0.02)
        #expect(packets.count >= expected - 6 && packets.count <= expected + 3, "packets \(packets.count), expected about \(expected)")
        for (i, h) in packets.enumerated() {
            #expect(h.sequence == UInt32(i))
            #expect(h.sampleTime == UInt64(i) * 960)
            #expect(h.frameCount == 960)
        }
        var s = mab_ring_stats()
        mab_ring_get_stats(ring, &s)
        #expect(s.discarded_frames >= 9600)
    }

    @Test func tonePatternAlternatesSides() {
        let a = TestToneSource.sample(at: 0.3, pattern: .leftRight)
        #expect(a.0 != 0 && a.1 == 0)
        let b = TestToneSource.sample(at: 1.3, pattern: .leftRight)
        #expect(b.0 == 0 && b.1 != 0)
        let gap = TestToneSource.sample(at: 0.8, pattern: .leftRight)
        #expect(gap == (0, 0))
        #expect(TestToneSource.sample(at: 0.123, pattern: .leftOnly).1 == 0)
    }
}

final class Collected: @unchecked Sendable {
    private var items: [Data] = []
    private let lock = NSLock()
    func append(_ d: Data) { lock.lock(); items.append(d); lock.unlock() }
    var all: [Data] { lock.lock(); defer { lock.unlock() }; return items }
}
