import CAudioRing
import Foundation

public struct PipelineStats: Sendable, Equatable {
    public var inputRate: Double = 0
    public var packetsEncoded: UInt64 = 0
    public var ringOverflowFrames: UInt64 = 0 // IOProc found the ring full
    public var ringDiscardedFrames: UInt64 = 0 // worker dropped old audio to cap latency
    public var ioCallbacks: UInt64 = 0
    public var backlogMs: Double = 0 // audio waiting in the ring (calculated)
    public var peakDB: Float = -120 // last ~100 ms, dBFS
    public var rmsDB: Float = -120
    public var silentSeconds: Double = 0 // consecutive digital silence (exact zeros)
    public var capturedFrames: UInt64 = 0
    public init() {}
}

/// Worker thread: ring -> (resample to 48 kHz) -> Opus 20 ms packets -> sink.
/// The ring is drained every few milliseconds; if audio piles up (e.g. the thread was starved)
/// the oldest audio is discarded so the stream never drifts behind real time.
public final class AudioPipeline {
    public let ring: OpaquePointer
    public let inputRate: Double
    /// Keep at most this much audio waiting; anything older is discarded.
    public var maxBacklogMs: Double = 60

    private let sink: (Data) -> Void
    private var thread: Thread?
    private let running = ManagedAtomicFlag()
    private var finished: DispatchSemaphore?
    private let lock = NSLock()
    private var _stats = PipelineStats()
    /// Ring counters when this pipeline started: the stats show only what this pipeline dropped,
    /// not the intentional flush of old audio at start or earlier runs on the same ring.
    private var baseOverflow: UInt64 = 0
    private var baseDiscarded: UInt64 = 0

    public init(ring: OpaquePointer, inputRate: Double, sink: @escaping (Data) -> Void) {
        self.ring = ring
        self.inputRate = inputRate
        self.sink = sink
        _stats.inputRate = inputRate
    }

    deinit { stop() }

    public var stats: PipelineStats {
        lock.lock(); defer { lock.unlock() }
        var s = _stats
        var rs = mab_ring_stats()
        mab_ring_get_stats(ring, &rs)
        s.ringOverflowFrames = rs.overflow_frames &- baseOverflow
        s.ringDiscardedFrames = rs.discarded_frames &- baseDiscarded
        s.ioCallbacks = rs.callbacks
        s.backlogMs = Double(rs.available) / inputRate * 1000
        return s
    }

    public func start() throws {
        guard !running.value else { return }
        let converter = try AudioFormatConverter(inputRate: inputRate)
        let encoder = try OpusEncoder()
        running.value = true
        let done = DispatchSemaphore(value: 0)
        finished = done
        let t = Thread { [self] in
            self.loop(converter: converter, encoder: encoder)
            done.signal()
        }
        t.name = "MacAudioBridge.Encoder"
        t.qualityOfService = QualityOfService.userInteractive
        thread = t
        t.start()
    }

    /// Returns after the worker thread has exited, so the ring can be released afterwards.
    public func stop() {
        running.value = false
        if let finished { _ = finished.wait(timeout: .now() + 2) }
        finished = nil
        thread = nil
    }

    private func loop(converter: AudioFormatConverter, encoder: OpusEncoder) {
        let chunk = 1024
        var interleaved = [Float](repeating: 0, count: chunk * 2)
        var fifoL = [Float](repeating: 0, count: 8192)
        var fifoR = [Float](repeating: 0, count: 8192)
        var fifoCount = 0
        var seq: UInt32 = 0
        var sampleTime: UInt64 = 0
        var peak: Float = 0, sumSq: Double = 0, meterFrames = 0
        var silentFrames = 0
        let maxBacklogFrames = UInt32(inputRate * maxBacklogMs / 1000)
        let keepFrames = UInt32(inputRate * 0.02)

        // Drop whatever accumulated before we started: never play stale audio.
        mab_ring_discard_oldest(ring, 0)
        var rs = mab_ring_stats()
        mab_ring_get_stats(ring, &rs)
        lock.lock()
        baseOverflow = rs.overflow_frames
        baseDiscarded = rs.discarded_frames
        lock.unlock()

        while running.value {
            if mab_ring_available(ring) > maxBacklogFrames {
                mab_ring_discard_oldest(ring, keepFrames)
            }
            while running.value {
                let n = interleaved.withUnsafeMutableBufferPointer { Int(mab_ring_read(ring, $0.baseAddress, UInt32(chunk))) }
                if n == 0 { break }

                var allZero = true
                for i in 0..<(n * 2) {
                    let v = interleaved[i]
                    if v != 0 { allZero = false }
                    let a = abs(v)
                    if a > peak { peak = a }
                    sumSq += Double(v * v)
                }
                meterFrames += n
                silentFrames = allZero ? silentFrames + n : 0

                interleaved.withUnsafeBufferPointer { src in
                    converter.process(interleaved: src.baseAddress!, frames: n) { l, r, m in
                        if fifoCount + m > fifoL.count { fifoCount = 0 } // never grow unbounded
                        fifoL.withUnsafeMutableBufferPointer { $0.baseAddress!.advanced(by: fifoCount).update(from: l, count: m) }
                        fifoR.withUnsafeMutableBufferPointer { $0.baseAddress!.advanced(by: fifoCount).update(from: r, count: m) }
                        fifoCount += m
                    }
                }

                while fifoCount >= OpusEncoder.frameSize {
                    let packet: Data? = fifoL.withUnsafeBufferPointer { l in
                        fifoR.withUnsafeBufferPointer { r in encoder.encode(left: l.baseAddress!, right: r.baseAddress!) }
                    }
                    let remaining = fifoCount - OpusEncoder.frameSize
                    fifoL.withUnsafeMutableBufferPointer { b in
                        b.baseAddress!.update(from: b.baseAddress!.advanced(by: OpusEncoder.frameSize), count: remaining)
                    }
                    fifoR.withUnsafeMutableBufferPointer { b in
                        b.baseAddress!.update(from: b.baseAddress!.advanced(by: OpusEncoder.frameSize), count: remaining)
                    }
                    fifoCount = remaining
                    if let packet {
                        let header = AudioPacket.Header(frameCount: UInt16(OpusEncoder.frameSize), sequence: seq, sampleTime: sampleTime)
                        sink(AudioPacket.encode(header, payload: packet))
                        lock.lock(); _stats.packetsEncoded += 1; lock.unlock()
                    }
                    seq &+= 1
                    sampleTime &+= UInt64(OpusEncoder.frameSize)
                }

                if Double(meterFrames) >= inputRate / 10 {
                    let rms = sqrt(sumSq / Double(meterFrames * 2))
                    lock.lock()
                    _stats.peakDB = peak > 0 ? 20 * log10(peak) : -120
                    _stats.rmsDB = rms > 0 ? Float(20 * log10(rms)) : -120
                    _stats.silentSeconds = Double(silentFrames) / inputRate
                    _stats.capturedFrames += UInt64(meterFrames)
                    lock.unlock()
                    peak = 0; sumSq = 0; meterFrames = 0
                }
            }
            usleep(4000)
        }
    }
}
