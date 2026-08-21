// @preconcurrency: AVAudioConverter's input block is typed @Sendable in this
// SDK, but conversion here is synchronous single-threaded — the buffer never
// escapes the call.
@preconcurrency import AVFoundation
import Foundation

/// Writes PCM buffers to a wav file whose format is fixed at creation, absorbing
/// mid-recording changes to the incoming format. When a Bluetooth headset flips
/// between A2DP and HFP the hardware rate (and sometimes channel count) changes
/// under a live capture; buffers that no longer match the file are resampled
/// through an `AVAudioConverter` instead of being dropped or — worse — written
/// with the wrong rate interpretation.
public final class RateAdaptingWriter {
    private var file: AVAudioFile?
    private let fileFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var converterInput: AVAudioFormat?
    private let lock = NSLock()

    /// Opens `url` for writing in `format`. The file keeps this format for its
    /// whole life regardless of what later buffers look like.
    public init(url: URL, format: AVAudioFormat) throws {
        self.fileFormat = format
        self.file = try AVAudioFile(forWriting: url, settings: format.settings,
                                    commonFormat: format.commonFormat,
                                    interleaved: format.isInterleaved)
    }

    /// The number of frames written so far, at the file's rate. Zero after close.
    public var length: AVAudioFramePosition {
        lock.lock(); defer { lock.unlock() }
        return file?.length ?? 0
    }

    public func write(_ buffer: AVAudioPCMBuffer) throws {
        lock.lock(); defer { lock.unlock() }
        guard let file else { return }   // closed — drop late buffers silently
        if buffer.format == fileFormat {
            try file.write(from: buffer)
            return
        }
        // Rebuild the converter only when the incoming format actually changes;
        // a converter carries resampler state across calls, which keeps the
        // output continuous between consecutive buffers of the same format.
        if converter == nil || converterInput != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: fileFormat)
            converterInput = buffer.format
        }
        guard let converter else {
            throw RateAdaptingWriterError.conversionUnavailable(
                from: buffer.format, to: fileFormat)
        }
        let ratio = fileFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: fileFormat, frameCapacity: capacity) else {
            throw RateAdaptingWriterError.conversionUnavailable(
                from: buffer.format, to: fileFormat)
        }
        // The input block runs synchronously inside convert(); the checker just
        // can't see that, hence the unsafe opt-out.
        nonisolated(unsafe) var fed = false
        var convErr: NSError?
        converter.convert(to: out, error: &convErr) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buffer
        }
        if let convErr { throw convErr }
        if out.frameLength > 0 { try file.write(from: out) }
    }

    /// Flushes and closes the file (AVAudioFile finalizes its header on
    /// release). Late buffers from a still-draining capture thread are dropped.
    public func close() {
        lock.lock(); defer { lock.unlock() }
        converter = nil
        file = nil
    }
}

public enum RateAdaptingWriterError: Error, CustomStringConvertible {
    case conversionUnavailable(from: AVAudioFormat, to: AVAudioFormat)

    public var description: String {
        switch self {
        case .conversionUnavailable(let from, let to):
            return "no converter from \(from) to \(to)"
        }
    }
}
