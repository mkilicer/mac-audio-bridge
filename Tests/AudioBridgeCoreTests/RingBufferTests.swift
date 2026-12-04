import CAudioRing
import Foundation
import Testing

@Suite struct RingBufferTests {
    func stats(_ r: OpaquePointer) -> mab_ring_stats {
        var s = mab_ring_stats()
        mab_ring_get_stats(r, &s)
        return s
    }

    @Test func capacityRoundsUpAndRejectsInvalid() {
        let r = mab_ring_create(1000)!
        defer { mab_ring_destroy(r) }
        #expect(stats(r).capacity == 1024)
        #expect(mab_ring_create(0) == nil)
        #expect(mab_ring_create((1 << 24) + 1) == nil)
    }

    @Test func interleavedWrapAroundKeepsOrder() {
        let r = mab_ring_create(8)!
        defer { mab_ring_destroy(r) }
        var out = [Float](repeating: 0, count: 16)
        var next: Float = 0
        var expected: Float = 0
        for _ in 0..<20 {
            let src: [Float] = (0..<5).flatMap { i -> [Float] in [next + Float(i), -(next + Float(i))] }
            next += 5
            src.withUnsafeBufferPointer { b in
                #expect(mab_ring_write_stereo(r, b.baseAddress, 2, b.baseAddress! + 1, 2, 5) == 5)
            }
            let n = Int(mab_ring_read(r, &out, 8))
            #expect(n == 5)
            for i in 0..<n {
                #expect(out[2 * i] == expected)
                #expect(out[2 * i + 1] == -expected)
                expected += 1
            }
        }
    }

    @Test func monoIsDuplicatedAndPlanarIsInterleaved() {
        let r = mab_ring_create(16)!
        defer { mab_ring_destroy(r) }
        let mono: [Float] = [1, 2, 3]
        mono.withUnsafeBufferPointer { mab_ring_write_stereo(r, $0.baseAddress, 1, nil, 0, 3) }
        let l: [Float] = [4, 5], rr: [Float] = [-4, -5]
        l.withUnsafeBufferPointer { lp in rr.withUnsafeBufferPointer { rp in
            mab_ring_write_stereo(r, lp.baseAddress, 1, rp.baseAddress, 1, 2)
        } }
        // 4-channel interleaved: only the first two channels are taken.
        let quad: [Float] = [7, 8, 9, 10, 11, 12, 13, 14]
        quad.withUnsafeBufferPointer { b in mab_ring_write_stereo(r, b.baseAddress, 4, b.baseAddress! + 1, 4, 2) }
        var out = [Float](repeating: 0, count: 14)
        #expect(mab_ring_read(r, &out, 7) == 7)
        #expect(out == [1, 1, 2, 2, 3, 3, 4, -4, 5, -5, 7, 8, 11, 12])
    }

    @Test func overflowIsCountedNotOverwritten() {
        let r = mab_ring_create(4)!
        defer { mab_ring_destroy(r) }
        let src = [Float](repeating: 1, count: 12)
        let n = src.withUnsafeBufferPointer { mab_ring_write_stereo(r, $0.baseAddress, 2, $0.baseAddress! + 1, 2, 6) }
        #expect(n == 4)
        #expect(stats(r).overflow_frames == 2)
        #expect(stats(r).callbacks == 1)
    }

    @Test func discardOldestKeepsNewest() {
        let r = mab_ring_create(16)!
        defer { mab_ring_destroy(r) }
        let src: [Float] = (0..<10).map(Float.init)
        src.withUnsafeBufferPointer { mab_ring_write_stereo(r, $0.baseAddress, 1, nil, 0, 10) }
        #expect(mab_ring_discard_oldest(r, 3) == 7)
        #expect(mab_ring_discard_oldest(r, 5) == 0)
        var out = [Float](repeating: 0, count: 6)
        #expect(mab_ring_read(r, &out, 3) == 3)
        #expect(out == [7, 7, 8, 8, 9, 9])
        #expect(stats(r).discarded_frames == 7)
    }

    @Test func concurrentProducerConsumer() async {
        let r = mab_ring_create(4096)!
        defer { mab_ring_destroy(r) }
        let total = 200_000
        let ptr = UInt(bitPattern: r)
        let producer = Task.detached {
            let ring = OpaquePointer(bitPattern: ptr)!
            var v: Float = 0
            var buf = [Float](repeating: 0, count: 256)
            var sent = 0
            while sent < total {
                for i in 0..<128 { buf[2 * i] = v + Float(i); buf[2 * i + 1] = -(v + Float(i)) }
                var off = 0
                while off < 128 {
                    let n = buf.withUnsafeBufferPointer { b in
                        Int(mab_ring_write_stereo(ring, b.baseAddress! + 2 * off, 2, b.baseAddress! + 2 * off + 1, 2, UInt32(128 - off)))
                    }
                    off += n
                    if n == 0 { usleep(10) }
                }
                v += 128
                sent += 128
            }
        }
        let consumer = Task.detached { () -> Bool in
            let ring = OpaquePointer(bitPattern: ptr)!
            var out = [Float](repeating: 0, count: 1024)
            var expected: Float = 0
            var got = 0
            while got < total {
                let n = Int(mab_ring_read(ring, &out, 512))
                for i in 0..<n {
                    if out[2 * i] != expected || out[2 * i + 1] != -expected { return false }
                    expected += 1
                }
                got += n
                if n == 0 { usleep(10) }
            }
            return true
        }
        await producer.value
        let ok = await consumer.value
        #expect(ok)
    }
}
