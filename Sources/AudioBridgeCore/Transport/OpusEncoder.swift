import AVFoundation

/// Encodes 48 kHz stereo PCM to Opus with Apple's built-in encoder (AudioToolbox,
/// kAudioFormatOpus) so no codec library has to be bundled. One call = one 20 ms Opus packet.
public final class OpusEncoder {
    public static let frameSize = 960 // 20 ms at 48 kHz
    public let bitRate: Int
    private let converter: AVAudioConverter
    private let pcm: AVAudioPCMBuffer
    private let compressed: AVAudioCompressedBuffer

    public init(bitRate: Int = 128_000) throws {
        guard let inF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false) else {
            throw CaptureError.unsupportedFormat("48000 Hz PCM")
        }
        var desc = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
                                               mBytesPerPacket: 0, mFramesPerPacket: UInt32(Self.frameSize),
                                               mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        guard let outF = AVAudioFormat(streamDescription: &desc), let c = AVAudioConverter(from: inF, to: outF) else {
            throw CaptureError.unsupportedFormat("Opus encoder unavailable")
        }
        c.bitRate = bitRate
        converter = c
        self.bitRate = c.bitRate
        pcm = AVAudioPCMBuffer(pcmFormat: inF, frameCapacity: AVAudioFrameCount(Self.frameSize))!
        compressed = AVAudioCompressedBuffer(format: outF, packetCapacity: 1, maximumPacketSize: max(1500, c.maximumOutputPacketSize))
    }

    /// Encodes exactly `frameSize` frames. Returns the Opus packet, or nil if the encoder
    /// produced nothing for this call (the API allows priming; not seen in practice).
    public func encode(left: UnsafePointer<Float>, right: UnsafePointer<Float>) -> Data? {
        let l = pcm.floatChannelData![0], r = pcm.floatChannelData![1]
        l.update(from: left, count: Self.frameSize)
        r.update(from: right, count: Self.frameSize)
        pcm.frameLength = AVAudioFrameCount(Self.frameSize)
        compressed.packetCount = 0
        compressed.byteLength = 0
        var fed = false
        var error: NSError?
        let input = pcm
        let status = converter.convert(to: compressed, error: &error) { _, st in
            if fed { st.pointee = .noDataNow; return nil }
            fed = true
            st.pointee = .haveData
            return input
        }
        guard status != .error, compressed.packetCount > 0 else { return nil }
        let size: Int
        if let pd = compressed.packetDescriptions, compressed.packetCount == 1 {
            size = Int(pd[0].mDataByteSize)
        } else {
            size = Int(compressed.byteLength)
        }
        return Data(bytes: compressed.data, count: size)
    }
}
