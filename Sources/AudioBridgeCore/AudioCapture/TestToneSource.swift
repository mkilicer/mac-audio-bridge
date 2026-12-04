import CAudioRing
import Foundation

/// A synthetic source for testing the path to the phone without capturing anything.
/// It is labelled as a test tone everywhere in the UI; it is never presented as captured audio.
public final class TestToneSource: AudioSource {
    public enum Pattern: Sendable {
        /// 0.6 s beep on the left (440 Hz), then on the right (660 Hz), alternating every second.
        case leftRight
        /// Continuous 440 Hz on the left only, right silent: used by the automated stereo test.
        case leftOnly
    }

    public let sampleRate: Double
    public var formatDescription: String { "Test sesi, \(Int(sampleRate)) Hz stereo Float32" }
    private let ring: OpaquePointer
    private let pattern: Pattern
    private var thread: Thread?
    private let running = ManagedAtomicFlag()
    private var finished: DispatchSemaphore?

    public init(ring: OpaquePointer, sampleRate: Double = 48000, pattern: Pattern = .leftRight) {
        self.ring = ring
        self.sampleRate = sampleRate
        self.pattern = pattern
    }

    deinit { stop() }

    public func start() throws {
        guard !running.value else { return }
        running.value = true
        let ring = self.ring, rate = sampleRate, pattern = self.pattern, flag = running
        let done = DispatchSemaphore(value: 0)
        finished = done
        let t = Thread {
            defer { done.signal() }
            let chunk = Int(rate / 100) // 10 ms
            var left = [Float](repeating: 0, count: chunk)
            var right = [Float](repeating: 0, count: chunk)
            var n: Int64 = 0
            let start = DispatchTime.now().uptimeNanoseconds
            while flag.value {
                for i in 0..<chunk {
                    let (l, r) = TestToneSource.sample(at: Double(n + Int64(i)) / rate, pattern: pattern)
                    left[i] = l
                    right[i] = r
                }
                left.withUnsafeBufferPointer { l in
                    right.withUnsafeBufferPointer { r in
                        _ = mab_ring_write_stereo(ring, l.baseAddress, 1, r.baseAddress, 1, UInt32(chunk))
                    }
                }
                n += Int64(chunk)
                // Pace on the absolute schedule so the tone runs at exactly `rate` on average.
                let due = start + UInt64(Double(n) / rate * 1e9)
                let now = DispatchTime.now().uptimeNanoseconds
                if due > now { usleep(useconds_t((due - now) / 1000)) }
            }
        }
        t.name = "MacAudioBridge.TestTone"
        t.qualityOfService = QualityOfService.userInteractive
        thread = t
        t.start()
    }

    static func sample(at t: Double, pattern: Pattern) -> (Float, Float) {
        let phase = t - floor(t)
        switch pattern {
        case .leftOnly:
            return (Float(0.5 * sin(2 * Double.pi * 440 * t)), 0)
        case .leftRight:
            guard phase < 0.6 else { return (0, 0) }
            let env: Double = min(1.0, phase * 50, (0.6 - phase) * 50) // 20 ms fades
            let leftSide = Int(t) % 2 == 0
            let freq: Double = leftSide ? 440 : 660
            let v = Float(0.3 * env * sin(2 * Double.pi * freq * t))
            return leftSide ? (v, 0) : (0, v)
        }
    }

    /// Returns after the generator thread has exited.
    public func stop() {
        running.value = false
        if let finished { _ = finished.wait(timeout: .now() + 2) }
        finished = nil
        thread = nil
    }
}

/// A tiny lock-protected Bool shared between threads.
public final class ManagedAtomicFlag: @unchecked Sendable {
    private var v = false
    private let lock = NSLock()
    public init() {}
    public var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}
