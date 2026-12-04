import AVFoundation

/// Converts interleaved stereo Float32 at the capture rate into 48 kHz stereo (planar) for the
/// encoder. Runs on the worker thread, never on the IOProc. When the capture rate is already
/// 48 kHz the samples are only de-interleaved.
public final class AudioFormatConverter {
    public static let outputRate: Double = 48000
    public let inputRate: Double
    private let converter: AVAudioConverter?
    private let inBuffer: AVAudioPCMBuffer
    private let outBuffer: AVAudioPCMBuffer

    public init(inputRate: Double, maxInputFrames: Int = 4096) throws {
        self.inputRate = inputRate
        guard let inF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 2, interleaved: false),
              let outF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.outputRate, channels: 2, interleaved: false)
        else { throw CaptureError.unsupportedFormat("\(inputRate) Hz") }
        if inputRate == Self.outputRate {
            converter = nil
        } else {
            guard let c = AVAudioConverter(from: inF, to: outF) else { throw CaptureError.unsupportedFormat("\(inputRate) Hz -> 48000 Hz") }
            c.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            c.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Normal
            converter = c
        }
        inBuffer = AVAudioPCMBuffer(pcmFormat: inF, frameCapacity: AVAudioFrameCount(maxInputFrames))!
        let outCap = AVAudioFrameCount(Double(maxInputFrames) * Self.outputRate / inputRate) + 64
        outBuffer = AVAudioPCMBuffer(pcmFormat: outF, frameCapacity: outCap)!
    }

    /// Converts `frames` interleaved stereo frames and calls `sink` with planar 48 kHz output.
    public func process(interleaved: UnsafePointer<Float>, frames: Int,
                        sink: (_ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>, _ frames: Int) -> Void) {
        precondition(frames <= Int(inBuffer.frameCapacity))
        let l = inBuffer.floatChannelData![0], r = inBuffer.floatChannelData![1]
        for i in 0..<frames {
            l[i] = interleaved[2 * i]
            r[i] = interleaved[2 * i + 1]
        }
        inBuffer.frameLength = AVAudioFrameCount(frames)
        guard let converter else {
            sink(l, r, frames)
            return
        }
        outBuffer.frameLength = 0
        var given = false
        var error: NSError?
        let input = inBuffer
        _ = converter.convert(to: outBuffer, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return input
        }
        let n = Int(outBuffer.frameLength)
        if n > 0 {
            sink(outBuffer.floatChannelData![0], outBuffer.floatChannelData![1], n)
        }
    }
}
