import AVFoundation
import Foundation

public enum PostProcessorError: Error, CustomStringConvertible {
    case noAudio(String)
    case invalidLanguage(String)
    case multilingualModelMissing(String)
    case mixedLayout(String)

    public var description: String {
        switch self {
        case .noAudio(let tag): return "no audio for track \"\(tag)\""
        case .invalidLanguage(let code):
            return "not a whisper language code: \(code.debugDescription) "
                + "— expected two or three letters, e.g. ru, en, de"
        case .mixedLayout(let path):
            return "\(path) holds both a mic-only track (room.*) and dual-track audio "
                + "(you.* / others.*) — move one set out and re-run"
        case .multilingualModelMissing(let path):
            return "no multilingual model at \(path) — the default model is "
                + "English-only and would transcribe the audio as English. Get one with: "
                + "whisper.cpp/models/download-ggml-model.sh large-v3-turbo"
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
    /// Language to transcribe in, overriding the config. `nil` is the ordinary
    /// run; anything else renames the outputs and switches to the multilingual
    /// model, so re-running a finished folder in another language is additive.
    let language: String?
    let log: (String) -> Void

    public init(config: Config, language: String? = nil,
                log: @escaping (String) -> Void = { _ in }) {
        self.config = config
        self.language = language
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
        try RecordingFolder.layout(of: folder).tags.filter { tag in
            guard case .raw(let raw) = resolveSource(folder: folder, tag: tag) else { return false }
            return try WavRepair.repairIfUnfinalized(url: raw) != nil
        }
    }

    /// Normalizes a `--language` code and checks the run can actually work,
    /// before it spends minutes on whisper. Two failures are worth catching
    /// early: a code that is not a language (it becomes part of a filename), and
    /// a missing multilingual model (whisper would warn and transcribe in
    /// English rather than fail).
    public static func prepareLanguage(_ code: String, config: Config) throws -> String {
        let normalized = code.lowercased()
        guard normalized.range(of: "^[a-z]{2,3}$", options: .regularExpression) != nil else {
            throw PostProcessorError.invalidLanguage(code)
        }
        guard FileManager.default.fileExists(atPath: config.multilingualModel) else {
            throw PostProcessorError.multilingualModelMissing(config.multilingualModel)
        }
        return normalized
    }

    /// What a language override adds to every filename the run produces, so a
    /// second pass over an already-transcribed folder cannot clobber the first.
    private static func suffix(_ language: String?) -> String {
        language.map { "_" + $0.uppercased() } ?? ""
    }

    public static func transcriptName(language: String?) -> String {
        "transcript\(suffix(language)).md"
    }

    public static func metaName(language: String?) -> String {
        "meta\(suffix(language)).json"
    }

    /// The config the transcriber actually runs under. A language override also
    /// swaps in the multilingual model: the default is an English-only `.en`
    /// build, and whisper answers `-l ru` on one of those with
    /// "model is not multilingual, ignoring language" — a warning, not an
    /// error — then transcribes Russian speech as English.
    public static func effectiveConfig(_ config: Config, language: String?) -> Config {
        guard let language else { return config }
        var c = config
        c.whisperModel = config.multilingualModel
        c.language = language
        return c
    }

    /// The config a detection result calls for. English — or no confident
    /// answer — keeps the fast `.en` model; anything else gets the
    /// multilingual model in that language, exactly as a `--language` override.
    public static func detectedConfig(_ config: Config,
                                      detected: LanguageDetector.Detection?) -> Config {
        guard let detected, detected.code != "en" else {
            var c = config
            c.language = "en"
            return c
        }
        return effectiveConfig(config, language: detected.code)
    }

    /// Transcript title. A variant run says which language produced it.
    public static func header(startedAt: Date, language: String?) -> String {
        let base = "Recording — " + RecordingFolder.headerStamp(startedAt)
        return language.map { "\(base) (\($0))" } ?? base
    }

    /// Transcript text for a layout. Pure, so the one place the two layouts
    /// differ in output is testable without running whisper.
    public static func render(layout: RecordingFolder.Layout,
                              segments: [String: [Segment]], header: String) -> String {
        switch layout {
        case .dual:
            return TranscriptMerger.merge(you: segments["you"] ?? [],
                                          others: segments["others"] ?? [], header: header)
        case .room:
            return TranscriptMerger.unlabeled(segments["room"] ?? [], header: header)
        }
    }

    /// Transcribes the folder's tracks, writes `transcript.md` and `meta.json`, then
    /// archives raw audio to m4a. Safe to re-run: every step either reuses
    /// provably-complete intermediates or regenerates them.
    public func process(folder: URL, startedAt: Date) async throws {
        let layout = try RecordingFolder.layout(of: folder)
        for tag in try PostProcessor.repairUnfinalizedAudio(folder: folder) {
            log("\(tag): recovered an unfinalized wav header — capture was killed mid-recording")
        }

        // Phase 1: every track's 16 kHz wav — detection needs them all before
        // any transcription starts.
        var sources: [String: Source] = [:]
        var wavs16: [String: URL] = [:]
        for tag in layout.tags {
            guard let source = PostProcessor.resolveSource(folder: folder, tag: tag) else {
                throw PostProcessorError.noAudio(tag)
            }
            sources[tag] = source
            wavs16[tag] = try prepare16k(folder: folder, tag: tag, source: source)
        }

        // Phase 2: the language. Only when nothing chose one explicitly.
        let detectionRan = language == nil && config.language == "auto"
        var detected: LanguageDetector.Detection?
        let used: Config
        if detectionRan {
            log("detecting language")
            detected = LanguageDetector(config: config, log: log)
                .detect(wavs: layout.tags.compactMap { wavs16[$0] })
            if let detected {
                log("language: \(detected.code) (confidence "
                    + String(format: "%.2f", detected.confidence) + ")")
            } else {
                log("language: none detected — transcribing as English")
            }
            used = PostProcessor.detectedConfig(config, detected: detected)
        } else {
            used = PostProcessor.effectiveConfig(config, language: language)
        }

        // Phase 3: transcribe every track in that language.
        let transcriber = Transcriber(config: used)
        var segments: [String: [Segment]] = [:]
        for tag in layout.tags {
            segments[tag] = try transcribe(folder: folder, tag: tag, wav16: wavs16[tag]!,
                                           transcriber: transcriber)
        }

        let header = PostProcessor.header(startedAt: startedAt, language: language)
        let md = PostProcessor.render(layout: layout, segments: segments, header: header)
        let name = PostProcessor.transcriptName(language: language)
        try md.write(to: folder.appendingPathComponent(name),
                     atomically: true, encoding: .utf8)
        log("wrote \(name)")

        try writeMeta(folder: folder, startedAt: startedAt, layout: layout, used: used,
                      detectionRan: detectionRan, detected: detected)

        // Only raw sources need archiving — an m4a source is already the archive.
        for tag in layout.tags {
            guard case .raw(let raw) = sources[tag] else { continue }
            log("archiving \(tag).m4a")
            try await AudioProcessing.encodeM4A(
                source: raw, dest: folder.appendingPathComponent("\(tag).m4a"))
            try? FileManager.default.removeItem(at: raw)
        }
    }

    /// The track's 16 kHz whisper input: reused when an earlier run left a
    /// complete one, regenerated otherwise.
    private func prepare16k(folder: URL, tag: String, source: Source) throws -> URL {
        let wav16 = folder.appendingPathComponent("\(tag).16k.wav")
        if PostProcessor.isUsable16k(wav16, matching: source.url) {
            log("\(tag): reusing \(wav16.lastPathComponent)")
        } else {
            try? FileManager.default.removeItem(at: wav16)
            log("\(tag): downsampling \(source.url.lastPathComponent) → 16 kHz")
            try AudioProcessing.downsampleToWhisperWav(source: source.url, dest: wav16)
        }
        return wav16
    }

    private func transcribe(folder: URL, tag: String, wav16: URL,
                            transcriber: Transcriber) throws -> [Segment] {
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

    private func writeMeta(folder: URL, startedAt: Date, layout: RecordingFolder.Layout,
                           used: Config, detectionRan: Bool,
                           detected: LanguageDetector.Detection?) throws {
        // Records what the run actually used, not what the config holds — the
        // two differ whenever an override or a detection swapped the model.
        var meta: [String: Any] = [
            "start": ISO8601DateFormatter().string(from: startedAt),
            "model": used.whisperModel,
            "language": used.language,
            "tracks": layout.tags,
        ]
        if detectionRan {
            meta["detectedLanguage"] = detected.map {
                // A Double serializes as 0.93999999999999995; a decimal as 0.94.
                ["code": $0.code,
                 "confidence": NSDecimalNumber(string: String(format: "%.2f", $0.confidence))]
                    as [String: Any]
            } ?? ["code": NSNull()]
        }
        let data = try JSONSerialization.data(withJSONObject: meta,
                                              options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appendingPathComponent(
            PostProcessor.metaName(language: language)))
    }

    /// `(h:mm:ss)` for logging, empty when the duration can't be read.
    static func durationText(_ url: URL) -> String {
        guard let d = duration(of: url) else { return "" }
        let s = Int(d.rounded())
        return String(format: "(%d:%02d:%02d)", s / 3600, (s % 3600) / 60, s % 60)
    }
}
