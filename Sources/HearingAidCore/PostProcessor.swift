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

    /// Puts the sizes back into any raw wav in `folder` whose header was never
    /// finalized, and returns the tags it repaired. A daemon killed mid-capture
    /// (crash, logout, reboot) never closes its `AVAudioFile`s, so the samples
    /// are all on disk under a header saying the file is empty — every later
    /// read of it fails with Core Audio -50. Recovering those folders is what
    /// `process` is for, so this runs before anything reads the audio.
    @discardableResult
    public static func repairUnfinalizedAudio(folder: URL) throws -> [String] {
        try RecordingFolder.tags.filter { tag in
            guard case .raw(let raw) = resolveSource(folder: folder, tag: tag) else { return false }
            return try WavRepair.repairIfUnfinalized(url: raw) != nil
        }
    }

    /// Transcribes both tracks, writes `transcript.md` and `meta.json`, then
    /// archives raw audio to m4a. Safe to re-run: every step either reuses
    /// provably-complete intermediates or regenerates them.
    public func process(folder: URL, startedAt: Date) async throws {
        for tag in try PostProcessor.repairUnfinalizedAudio(folder: folder) {
            log("\(tag): recovered an unfinalized wav header — capture was killed mid-recording")
        }

        let transcriber = Transcriber(config: config)
        var sources: [String: Source] = [:]
        var segments: [String: [Segment]] = [:]

        for tag in RecordingFolder.tags {
            guard let source = PostProcessor.resolveSource(folder: folder, tag: tag) else {
                throw PostProcessorError.noAudio(tag)
            }
            sources[tag] = source
            segments[tag] = try transcribe(folder: folder, tag: tag,
                                           source: source, transcriber: transcriber)
        }

        let header = "Recording — " + RecordingFolder.headerStamp(startedAt)
        let md = TranscriptMerger.merge(you: segments["you"] ?? [],
                                        others: segments["others"] ?? [], header: header)
        try md.write(to: folder.appendingPathComponent("transcript.md"),
                     atomically: true, encoding: .utf8)
        log("wrote transcript.md")

        try writeMeta(folder: folder, startedAt: startedAt)

        // Only raw sources need archiving — an m4a source is already the archive.
        for tag in RecordingFolder.tags {
            guard case .raw(let raw) = sources[tag] else { continue }
            log("archiving \(tag).m4a")
            try await AudioProcessing.encodeM4A(
                source: raw, dest: folder.appendingPathComponent("\(tag).m4a"))
            try? FileManager.default.removeItem(at: raw)
        }
    }

    private func transcribe(folder: URL, tag: String, source: Source,
                            transcriber: Transcriber) throws -> [Segment] {
        let wav16 = folder.appendingPathComponent("\(tag).16k.wav")
        if PostProcessor.isUsable16k(wav16, matching: source.url) {
            log("\(tag): reusing \(wav16.lastPathComponent)")
        } else {
            try? FileManager.default.removeItem(at: wav16)
            log("\(tag): downsampling \(source.url.lastPathComponent) → 16 kHz")
            try AudioProcessing.downsampleToWhisperWav(source: source.url, dest: wav16)
        }

        // A half-written JSON from a killed run would parse into a truncated
        // transcript, so it's discarded rather than trusted.
        let json = folder.appendingPathComponent("\(tag).json")
        try? FileManager.default.removeItem(at: json)

        log("\(tag): transcribing \(PostProcessor.durationText(wav16))")
        let segs = try transcriber.transcribe(wav16k: wav16,
                                              outBase: folder.appendingPathComponent(tag))
        try? FileManager.default.removeItem(at: wav16)
        try? FileManager.default.removeItem(at: json)
        return segs
    }

    private func writeMeta(folder: URL, startedAt: Date) throws {
        let meta: [String: Any] = [
            "start": ISO8601DateFormatter().string(from: startedAt),
            "model": config.whisperModel,
            "language": config.language,
        ]
        let data = try JSONSerialization.data(withJSONObject: meta,
                                              options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appendingPathComponent("meta.json"))
    }

    /// `(h:mm:ss)` for logging, empty when the duration can't be read.
    static func durationText(_ url: URL) -> String {
        guard let d = duration(of: url) else { return "" }
        let s = Int(d.rounded())
        return String(format: "(%d:%02d:%02d)", s / 3600, (s % 3600) / 60, s % 60)
    }
}
