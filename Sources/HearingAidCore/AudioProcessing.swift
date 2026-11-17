import AVFoundation
import Foundation

public enum AudioProcessingError: Error { case converterInit, exportFailed(String) }

public enum AudioProcessing {
    /// Downsample any wav to 16 kHz mono Int16 wav (whisper input format).
    public static func downsampleToWhisperWav(source: URL, dest: URL) throws {
        let src = try AVAudioFile(forReading: source)
        let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                      sampleRate: 16000, channels: 1, interleaved: true)!
        // Must pass commonFormat/interleaved explicitly here to match outFormat
        // exactly. Without them, AVAudioFile defaults its processingFormat to
        // canonical deinterleaved Float32, so writing an interleaved Int16 buffer
        // forces an internal ExtAudioFile conversion that crashes
        // (CAAssertRtn/ExtAudioFile::WriteInputProc abort) on this SDK.
        let dst = try AVAudioFile(forWriting: dest, settings: outFormat.settings,
                                   commonFormat: .pcmFormatInt16, interleaved: true)
        guard let converter = AVAudioConverter(from: src.processingFormat, to: outFormat) else {
            throw AudioProcessingError.converterInit
        }
        let inBuf = AVAudioPCMBuffer(pcmFormat: src.processingFormat,
                                     frameCapacity: AVAudioFrameCount(src.length))!
        try src.read(into: inBuf)

        let ratio = outFormat.sampleRate / src.processingFormat.sampleRate
        let outCap = AVAudioFrameCount(Double(inBuf.frameLength) * ratio) + 1024
        let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCap)!
        var fed = false
        var err: NSError?
        converter.convert(to: outBuf, error: &err) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true; status.pointee = .haveData; return inBuf
        }
        if let err { throw err }
        try dst.write(from: outBuf)
    }

    /// Copies `seconds` of audio starting at `start` from a 16 kHz whisper wav
    /// into `dest`, clamped at end of file. Language detection needs this
    /// because `whisper-cli -dl` ignores `-ot` and always reads the first 30 s.
    public static func extractWindow(source: URL, start: Double, seconds: Double,
                                     dest: URL) throws {
        // Int16 interleaved on both sides, for the reason given in
        // downsampleToWhisperWav: a mismatched processingFormat crashes the writer.
        let src = try AVAudioFile(forReading: source, commonFormat: .pcmFormatInt16,
                                  interleaved: true)
        let format = src.processingFormat
        let rate = format.sampleRate
        let first = min(AVAudioFramePosition(start * rate), src.length)
        let count = AVAudioFrameCount(min(AVAudioFramePosition(seconds * rate),
                                          src.length - first))
        let dst = try AVAudioFile(forWriting: dest, settings: format.settings,
                                  commonFormat: .pcmFormatInt16, interleaved: true)
        guard count > 0 else { return }
        src.framePosition = first
        // AVAudioFile.read can return fewer frames than asked for (it stops at an
        // internal packet boundary after a seek), so keep reading until filled.
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
        var remaining = count
        while remaining > 0 {
            try src.read(into: buf, frameCount: remaining)
            if buf.frameLength == 0 { break }
            try dst.write(from: buf)
            remaining -= buf.frameLength
        }
    }

    /// Encode a wav to m4a/AAC for archival.
    public static func encodeM4A(source: URL, dest: URL) async throws {
        let asset = AVURLAsset(url: source)
        guard let export = AVAssetExportSession(asset: asset,
            presetName: AVAssetExportPresetAppleM4A) else {
            throw AudioProcessingError.exportFailed("no export session")
        }
        // Remove any stale file at dest — export(to:as:) refuses to overwrite.
        try? FileManager.default.removeItem(at: dest)
        do {
            try await export.export(to: dest, as: .m4a)
        } catch {
            throw AudioProcessingError.exportFailed(error.localizedDescription)
        }
    }
}
