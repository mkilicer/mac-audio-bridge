import AudioToolbox
import CAudioRing
import CoreAudio
import Foundation

/// Something that writes stereo Float32 frames into a ring buffer in real time.
public protocol AudioSource: AnyObject {
    /// Sample rate of the frames written to the ring (known after `start`).
    var sampleRate: Double { get }
    /// A short human description of the actual format, for diagnostics.
    var formatDescription: String { get }
    func start() throws
    func stop()
}

public enum TapTarget: Equatable, Sendable {
    /// Every process except the ones listed (normally our own).
    case system
    /// Only these HAL process objects, mixed down to stereo.
    case processes([AudioObjectID], name: String)
}

/// Captures audio with a Core Audio process tap (macOS 14.2+), following the lifecycle in
/// Apple's "Capturing system audio with Core Audio taps": tap -> private aggregate device that
/// contains the tap -> IOProc. No virtual driver, no microphone, no screen capture.
public final class CoreAudioTap: AudioSource {
    public let target: TapTarget
    public let muteLocal: Bool
    /// What the IOProc actually delivers (the aggregate's rate).
    public private(set) var sampleRate: Double = 0
    /// The rate the tap reports; can differ from `sampleRate`.
    public private(set) var tapRate: Double = 0
    public private(set) var formatDescription: String = "–"
    public private(set) var outputDeviceName: String = "–"
    public private(set) var tapID = AudioObjectID(kAudioObjectUnknown)
    /// The device that clocks the aggregate; its sample rate is the capture rate.
    public private(set) var clockDeviceID = AudioObjectID(kAudioObjectUnknown)

    private let ring: OpaquePointer
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var started = false
    /// Input buffers in the aggregate that belong to the clock device rather than the tap.
    /// The aggregate lists sub-device streams before tap streams; they are skipped so that a
    /// device with inputs (e.g. a USB interface) can never leak its microphone into the stream.
    private var skipBuffers = 0

    /// `ring` must outlive this object; the IOProc writes into it from the real-time thread.
    public init(ring: OpaquePointer, target: TapTarget, muteLocal: Bool) {
        self.ring = ring
        self.target = target
        self.muteLocal = muteLocal
    }

    deinit { stop() }

    public func start() throws {
        if started { return }
        do {
            try createTap()
            try createAggregate()
            try startIO()
            started = true
        } catch {
            stop() // releases whatever was created before the failure
            throw error
        }
    }

    /// Idempotent. Order: stop IO -> destroy IOProc -> destroy aggregate -> destroy tap.
    public func stop() {
        if let procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        started = false
    }

    private func createTap() throws {
        let desc: CATapDescription
        switch target {
        case .system:
            let me = CA.processObject(pid: getpid()).map { [$0] } ?? []
            desc = CATapDescription(stereoGlobalTapButExcludeProcesses: me)
        case let .processes(ids, name):
            guard !ids.isEmpty else { throw CaptureError.noMatchingProcess(name) }
            desc = CATapDescription(stereoMixdownOfProcesses: ids)
        }
        desc.name = "MacAudioBridge"
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = muteLocal ? .mutedWhenTapped : .unmuted
        var id = AudioObjectID(kAudioObjectUnknown)
        let st = AudioHardwareCreateProcessTap(desc, &id)
        guard st == noErr, id != kAudioObjectUnknown else { throw CaptureError.tapCreationFailed(st) }
        tapID = id
    }

    private func createAggregate() throws {
        let tapUID = try CA.getString(tapID, kAudioTapPropertyUID)
        let tapFormat: AudioStreamBasicDescription = try CA.get(tapID, kAudioTapPropertyFormat, AudioStreamBasicDescription())
        try Self.validate(tapFormat)
        tapRate = tapFormat.mSampleRate

        // The default output device is the aggregate's clock. It is not recorded from: the tap
        // is the only input used. (A Mac mini always has its internal speaker device, even when
        // the display has no audio, so this works with nothing plugged in.) An aggregate with
        // only the tap and no clock device delivered no IO callbacks in testing.
        let output = try CA.defaultOutputDevice()
        clockDeviceID = output
        let outputUID = try CA.deviceUID(output)
        outputDeviceName = CA.deviceName(output)
        skipBuffers = CA.inputBufferCount(output)

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MacAudioBridge Tap",
            kAudioAggregateDeviceUIDKey: "io.github.mkilicer.macaudiobridge.tap." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: tapUID]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        let st = AudioHardwareCreateAggregateDevice(description as CFDictionary, &agg)
        guard st == noErr, agg != kAudioObjectUnknown else { throw CaptureError.aggregateCreationFailed(st) }
        aggregateID = agg

        // The IOProc runs at the aggregate's rate, which follows the clock device (e.g. a Mac
        // mini speaker at 44.1 kHz) even when the tap itself reports 48 kHz. Use what the
        // aggregate's input stream actually delivers, not the tap's nominal format.
        var ioFormat: AudioStreamBasicDescription = (try? CA.get(agg, kAudioDevicePropertyStreamFormat, AudioStreamBasicDescription(),
                                                                 scope: kAudioObjectPropertyScopeInput)) ?? tapFormat
        let nominal: Float64 = (try? CA.get(agg, kAudioDevicePropertyNominalSampleRate, Float64(0))) ?? 0
        if nominal > 0 { ioFormat.mSampleRate = nominal }
        try Self.validate(ioFormat)
        sampleRate = ioFormat.mSampleRate
        formatDescription = Self.describe(ioFormat)
    }

    private func startIO() throws {
        let ring = self.ring
        let skip = skipBuffers
        // Real-time thread: only pointer arithmetic and the lock-free C ring write below.
        let block: AudioDeviceIOBlock = { _, inInputData, _, _, _ in
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            let count = abl.count - skip
            if count <= 0 { return }
            let b0 = abl[skip]
            guard let d0 = b0.mData?.assumingMemoryBound(to: Float.self), b0.mNumberChannels > 0 else { return }
            let ch0 = b0.mNumberChannels
            let frames = b0.mDataByteSize / (UInt32(MemoryLayout<Float>.size) * ch0)
            if ch0 >= 2 {
                // Interleaved: L and R are the first two channels.
                mab_ring_write_stereo(ring, d0, ch0, d0 + 1, ch0, frames)
            } else if count >= 2, let d1 = abl[skip + 1].mData?.assumingMemoryBound(to: Float.self) {
                // Non-interleaved: one buffer per channel.
                mab_ring_write_stereo(ring, d0, 1, d1, abl[skip + 1].mNumberChannels, frames)
            } else {
                // Mono: duplicate to both sides.
                mab_ring_write_stereo(ring, d0, 1, d0, 1, frames)
            }
        }
        var proc: AudioDeviceIOProcID?
        var st = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, nil, block)
        guard st == noErr, let proc else { throw CaptureError.ioStartFailed(st) }
        procID = proc
        st = AudioDeviceStart(aggregateID, proc)
        guard st == noErr else { throw CaptureError.ioStartFailed(st) }
    }

    static func validate(_ f: AudioStreamBasicDescription) throws {
        let isFloat = f.mFormatID == kAudioFormatLinearPCM && (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && f.mBitsPerChannel == 32
        guard isFloat, f.mChannelsPerFrame >= 1, f.mSampleRate >= 8000 else {
            throw CaptureError.unsupportedFormat(describe(f))
        }
    }

    static func describe(_ f: AudioStreamBasicDescription) -> String {
        let interleaved = (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        let kind = (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0 ? "Float\(f.mBitsPerChannel)" : "Int\(f.mBitsPerChannel)"
        return "\(Int(f.mSampleRate)) Hz, \(f.mChannelsPerFrame) kanal, \(kind), \(interleaved ? "interleaved" : "non-interleaved")"
    }
}
