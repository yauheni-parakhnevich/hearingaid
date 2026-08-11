import AVFoundation
import Foundation

public enum PostProcessorError: Error, CustomStringConvertible {
    case noAudio(String)

    public var description: String {
        switch self {
        case .noAudio(let tag): return "no audio for track \"\(tag)\""
        }
    }
}

/// Runs the post-capture pipeline against a recording folder: transcribe both
/// tracks, merge to markdown, write metadata, archive the raw audio. Knows
/// nothing about capture, so it serves both the end of a live session and the
/// `process` command recovering a folder whose earlier run died.
public struct PostProcessor {
    /// What a track is transcribed from. `.m4a` means an earlier run archived
    /// the audio and then died before writing the transcript.
    public enum Source: Equatable {
        case raw(URL)
        case m4a(URL)

        public var url: URL {
            switch self {
            case .raw(let u), .m4a(let u): return u
            }
        }
    }

    let config: Config
    let log: (String) -> Void

    public init(config: Config, log: @escaping (String) -> Void = { _ in }) {
        self.config = config
        self.log = log
    }

    /// Which file to transcribe for `tag`. Prefers the raw wav; falls back to
    /// the archived m4a; `nil` when the track has no audio at all.
    public static func resolveSource(folder: URL, tag: String) -> Source? {
        let fm = FileManager.default
        let raw = folder.appendingPathComponent("\(tag).raw.wav")
        if fm.fileExists(atPath: raw.path) { return .raw(raw) }
        let m4a = folder.appendingPathComponent("\(tag).m4a")
        if fm.fileExists(atPath: m4a.path) { return .m4a(m4a) }
        return nil
    }

    /// Duration in seconds, or `nil` if the file is missing or unreadable.
    /// Reads only the header — no sample data is loaded.
    public static func duration(of url: URL) -> Double? {
        guard let f = try? AVAudioFile(forReading: url) else { return nil }
        let rate = f.processingFormat.sampleRate
        guard rate > 0 else { return nil }
        return Double(f.length) / rate
    }

    /// Whether a 16 kHz file left behind by an earlier run can be reused.
    /// Only if it covers the whole source: a crash mid-downsample leaves a
    /// short file, and reusing that would silently truncate the transcript.
    /// Worth checking rather than always regenerating — `downsampleToWhisperWav`
    /// reads the entire source into one buffer, several GB for a long meeting.
    public static func isUsable16k(_ wav16: URL, matching source: URL) -> Bool {
        guard let have = duration(of: wav16), let want = duration(of: source) else { return false }
        return abs(have - want) <= 1.0
    }
}
