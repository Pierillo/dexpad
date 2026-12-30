import Foundation
import AVFoundation

/// Shared by the iOS player and the macOS protocol probe, so AAC decoding can
/// be checked against an actual remote stream without a speaker or UI.
public final class AACDecoder {
    public static let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
    private let converter: AVAudioConverter
    public init(configuration: Data) throws {
        var description = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue), mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        guard let input = AVAudioFormat(streamDescription: &description), let converter = AVAudioConverter(from: input, to: Self.outputFormat) else { throw ScrcpyError.message("AAC decoder unavailable") }
        self.converter = converter; converter.magicCookie = configuration
    }
    public func decode(_ data: Data) throws -> AVAudioPCMBuffer? {
        guard !data.isEmpty, data.count <= 1024 * 1024 else { throw ScrcpyError.message("Invalid AAC frame") }
        let input = AVAudioCompressedBuffer(format: converter.inputFormat, packetCapacity: 1, maximumPacketSize: data.count)
        data.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: data.count)
        input.byteLength = UInt32(data.count); input.packetCount = 1
        input.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 1024, mDataByteSize: UInt32(data.count))
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: 4096) else { throw ScrcpyError.message("Cannot allocate audio buffer") }
        var delivered = false, error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if delivered { state.pointee = .noDataNow; return nil }; delivered = true; state.pointee = .haveData; return input
        }
        if status == .error { throw error ?? ScrcpyError.message("AAC conversion failed") }
        return output.frameLength > 0 ? output : nil
    }
}

/// Multi-codec scrcpy audio stream decoder supporting raw 16-bit stereo 48 kHz PCM,
/// Opus (via AudioToolbox `kAudioFormatOpus`), and AAC-LC (via `AACDecoder`).
public final class AudioStreamDecoder {
    public static let outputFormat = AACDecoder.outputFormat
    public let codec: String
    private var aac: AACDecoder?
    private var opusConverter: AVAudioConverter?

    public init(codec: String) throws {
        let normalized = codec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "raw", "aac":
            self.codec = normalized
        case "opus":
            var description = AudioStreamBasicDescription(
                mSampleRate: 48000,
                mFormatID: kAudioFormatOpus,
                mFormatFlags: 0,
                mBytesPerPacket: 0,
                mFramesPerPacket: 0,
                mBytesPerFrame: 0,
                mChannelsPerFrame: 2,
                mBitsPerChannel: 0,
                mReserved: 0
            )
            guard let input = AVAudioFormat(streamDescription: &description),
                  let converter = AVAudioConverter(from: input, to: Self.outputFormat) else {
                throw ScrcpyError.message("Opus decoder unavailable")
            }
            self.codec = normalized
            self.opusConverter = converter
        default:
            throw ScrcpyError.message("Unsupported audio codec: \(codec)")
        }
    }

    public func configure(_ data: Data) throws {
        switch codec {
        case "aac":
            aac = try AACDecoder(configuration: data)
        case "opus", "raw":
            // OpusHead / raw streams need no AudioToolbox magic cookie; decoder is already initialized.
            break
        default:
            break
        }
    }

    public func decode(_ data: Data, configuration: Bool) throws -> AVAudioPCMBuffer? {
        if configuration {
            try configure(data)
            return nil
        }
        return try decode(data)
    }

    public func decode(_ data: Data) throws -> AVAudioPCMBuffer? {
        guard !data.isEmpty, data.count <= 1024 * 1024 else { throw ScrcpyError.message("Invalid audio frame") }
        switch codec {
        case "raw":
            return try decodeRawPCM(data)
        case "opus":
            return try decodeOpus(data)
        case "aac":
            return try aac?.decode(data)
        default:
            throw ScrcpyError.message("Unsupported audio codec: \(codec)")
        }
    }

    /// Converts scrcpy raw 16-bit signed little-endian interleaved stereo 48 kHz PCM
    /// directly into non-interleaved Float32 PCM with zero codec delay.
    private func decodeRawPCM(_ data: Data) throws -> AVAudioPCMBuffer? {
        let frameCount = data.count / 4
        guard frameCount > 0 else { return nil }
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: AVAudioFrameCount(frameCount)),
              let channels = output.floatChannelData else {
            throw ScrcpyError.message("Cannot allocate raw PCM audio buffer")
        }
        output.frameLength = AVAudioFrameCount(frameCount)
        let left = channels[0], right = channels[1]
        let scale: Float = 1.0 / 32768.0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let samples = base.assumingMemoryBound(to: UInt8.self)
            for i in 0..<frameCount {
                let offset = i * 4
                let l = Int16(bitPattern: UInt16(samples[offset]) | (UInt16(samples[offset + 1]) << 8))
                let r = Int16(bitPattern: UInt16(samples[offset + 2]) | (UInt16(samples[offset + 3]) << 8))
                left[i] = Float(l) * scale
                right[i] = Float(r) * scale
            }
        }
        return output
    }

    private func decodeOpus(_ data: Data) throws -> AVAudioPCMBuffer? {
        guard let converter = opusConverter else { throw ScrcpyError.message("Opus decoder unavailable") }
        let input = AVAudioCompressedBuffer(format: converter.inputFormat, packetCapacity: 1, maximumPacketSize: data.count)
        data.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: data.count)
        input.byteLength = UInt32(data.count)
        input.packetCount = 1
        input.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(data.count))
        // Max single Opus packet duration is 120 ms = 5760 frames at 48 kHz.
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: 5760) else {
            throw ScrcpyError.message("Cannot allocate Opus audio buffer")
        }
        var delivered = false, error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if delivered { state.pointee = .noDataNow; return nil }
            delivered = true
            state.pointee = .haveData
            return input
        }
        if status == .error { throw error ?? ScrcpyError.message("Opus conversion failed") }
        return output.frameLength > 0 ? output : nil
    }
}
