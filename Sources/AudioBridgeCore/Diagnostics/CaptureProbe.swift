import CAudioRing
import Foundation

/// Captures for a few seconds without any network and reports what actually arrived:
/// IO callbacks, frames per second, level, silence and encoded Opus packets. Used by
/// `abtool capture-check` and the app's `--selftest-capture` mode.
public enum CaptureProbe {
    public struct Second: Codable, Sendable {
        public var peakDB: Float
        public var rmsDB: Float
        public var ioCallbacks: UInt64
        public var framesPerSecond: UInt64
        public var opusPackets: UInt64
        public var backlogMs: Double
        public var overflowFrames: UInt64
        public var discardedFrames: UInt64
        public var silentSeconds: Double
    }

    public struct Report: Codable, Sendable {
        public var format = "–"
        public var device = "–"
        public var error: String?
        public var seconds: [Second] = []
        public var opusBytes = 0
        /// Frames per second actually delivered over the whole run (≈ real capture rate).
        public var measuredRate: Double = 0
    }

    public static func run(source: SourceChoice, muteLocal: Bool = false, seconds: Int,
                           onSecond: ((Second) -> Void)? = nil) -> Report {
        var report = Report()
        guard let ring = mab_ring_create(1 << 15) else {
            report.error = CaptureError.ringAllocation.localizedDescription
            return report
        }
        defer { mab_ring_destroy(ring) }

        let src: AudioSource
        switch source {
        case .system:
            src = CoreAudioTap(ring: ring, target: .system, muteLocal: muteLocal)
        case let .app(bid, name):
            src = CoreAudioTap(ring: ring, target: .processes(AudioProcessList.processObjects(forBundleID: bid), name: name), muteLocal: muteLocal)
        case .testTone:
            src = TestToneSource(ring: ring)
        }
        do {
            try src.start()
        } catch {
            report.error = error.localizedDescription
            return report
        }
        defer { src.stop() }
        report.format = src.formatDescription
        if let tap = src as? CoreAudioTap { report.device = tap.outputDeviceName }

        let bytes = ManagedCounter()
        let pipeline = AudioPipeline(ring: ring, inputRate: src.sampleRate) { d in bytes.add(d.count - AudioPacket.headerSize) }
        do {
            try pipeline.start()
        } catch {
            report.error = error.localizedDescription
            return report
        }
        defer { pipeline.stop() }

        var last = pipeline.stats
        let started = Date()
        for _ in 0..<seconds {
            Thread.sleep(forTimeInterval: 1)
            let s = pipeline.stats
            let sec = Second(peakDB: s.peakDB, rmsDB: s.rmsDB,
                             ioCallbacks: s.ioCallbacks - last.ioCallbacks,
                             framesPerSecond: s.capturedFrames - last.capturedFrames,
                             opusPackets: s.packetsEncoded - last.packetsEncoded,
                             backlogMs: s.backlogMs,
                             overflowFrames: s.ringOverflowFrames - last.ringOverflowFrames,
                             discardedFrames: s.ringDiscardedFrames - last.ringDiscardedFrames,
                             silentSeconds: s.silentSeconds)
            report.seconds.append(sec)
            onSecond?(sec)
            last = s
        }
        let elapsed = Date().timeIntervalSince(started)
        report.measuredRate = elapsed > 0 ? Double(pipeline.stats.capturedFrames) / elapsed : 0
        report.opusBytes = bytes.value
        return report
    }
}

final class ManagedCounter: @unchecked Sendable {
    private var v = 0
    private let lock = NSLock()
    func add(_ n: Int) { lock.lock(); v += n; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return v }
}
