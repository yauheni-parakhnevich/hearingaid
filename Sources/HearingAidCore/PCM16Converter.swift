// @preconcurrency: see RateAdaptingWriter — convert()'s input block is typed
// @Sendable but runs synchronously.
@preconcurrency import AVFoundation
import Foundation

/// Converts capture buffers of any PCM format to 16 kHz mono s16le bytes, the
/// format WhisperLiveKit's `--pcm-input` expects. Keeps one converter across
/// calls (resampler state keeps the output continuous) and rebuilds it when
/// the incoming format changes. Not thread-safe: use from one serial queue.
public final class PCM16Converter {
    public static let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                   channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var input: AVAudioFormat?

    public init() {}

    /// Returns nil when the buffer can't be converted or produced no frames
    /// (the resampler may hold back its first few frames).
    public func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
        if converter == nil || input != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: Self.outputFormat)
            converter?.downmix = true
            input = buffer.format
        }
        guard let converter, buffer.frameLength > 0 else { return nil }
        let ratio = Self.outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity)
        else { return nil }
        nonisolated(unsafe) var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buffer
        }
        guard err == nil, out.frameLength > 0, let ch = out.int16ChannelData else { return nil }
        return Data(bytes: ch[0], count: Int(out.frameLength) * MemoryLayout<Int16>.size)
    }
}
