import Foundation

/// Decides which language a recording is in, before it is transcribed, so a
/// non-English meeting is not run through the English-only default model.
///
/// whisper-cli's `-dl` reads only the first 30 s of a file and ignores `-ot`,
/// and it answers silence with a confident-looking "en" at p ≈ 0.37. So this
/// samples windows from across each track itself and only trusts answers
/// above `minConfidence`.
public struct LanguageDetector {
    public struct Detection: Equatable, Sendable {
        public let code: String
        public let confidence: Double
        public init(code: String, confidence: Double) {
            self.code = code; self.confidence = confidence
        }
    }

    /// Length of one detection window — what whisper reads per call.
    public static let windowSeconds = 30.0
    /// Answers below this are discarded; silence measured at 0.32–0.37.
    public static let minConfidence = 0.5
    private static let fractions = [0.1, 0.3, 0.5, 0.7, 0.9]

    /// Window start times, in whole seconds, spread across a track of
    /// `duration` seconds. A track no longer than one window gets one window.
    public static func windowStarts(duration: Double) -> [Double] {
        guard duration > windowSeconds else { return [0] }
        var starts: [Double] = []
        for f in fractions {
            let s = min((f * duration).rounded(.down), duration - windowSeconds)
            if !starts.contains(s) { starts.append(s) }
        }
        return starts
    }

    /// The `auto-detected language: xx (p = 0.97)` line from whisper's stderr.
    public static func parse(stderr: String) -> Detection? {
        let pattern = try! Regex(#"auto-detected language: ([a-z]{2,3}) \(p = ([0-9]*\.?[0-9]+)\)"#)
        guard let m = stderr.firstMatch(of: pattern),
              let code = m.output[1].substring,
              let pText = m.output[2].substring,
              let p = Double(pText) else { return nil }
        return Detection(code: String(code), confidence: p)
    }

    /// Pools window results: drops low-confidence ones, sums p per language,
    /// highest sum wins (ties: alphabetically first). The returned confidence
    /// is the winner's mean p. `nil` when nothing is confident.
    public static func decide(_ results: [Detection]) -> Detection? {
        let confident = results.filter { $0.confidence >= minConfidence }
        let byCode = Dictionary(grouping: confident, by: \.code)
        func total(_ hits: [Detection]) -> Double { hits.reduce(0) { $0 + $1.confidence } }
        let best = byCode.max { a, b in
            let ta = total(a.value), tb = total(b.value)
            return ta != tb ? ta < tb : a.key > b.key
        }
        guard let best else { return nil }
        return Detection(code: best.key, confidence: total(best.value) / Double(best.value.count))
    }

    let config: Config
    let log: (String) -> Void

    public init(config: Config, log: @escaping (String) -> Void = { _ in }) {
        self.config = config
        self.log = log
    }

    /// Samples windows from every wav, asks whisper for each one's language,
    /// and votes. Never throws: any failure only costs that window's vote, and
    /// `nil` sends the caller down the English path it took before detection.
    public func detect(wavs: [URL]) -> Detection? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: config.multilingualModel) else {
            log("language detection skipped: no multilingual model at \(config.multilingualModel)")
            return nil
        }
        let dir = fm.temporaryDirectory
            .appendingPathComponent("hearingaid-lang-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            log("language detection skipped: \(error)")
            return nil
        }
        defer { try? fm.removeItem(at: dir) }

        var results: [Detection] = []
        for (i, wav) in wavs.enumerated() {
            guard let duration = PostProcessor.duration(of: wav) else { continue }
            for (j, start) in LanguageDetector.windowStarts(duration: duration).enumerated() {
                let window = dir.appendingPathComponent("\(i)-\(j).wav")
                do {
                    try AudioProcessing.extractWindow(source: wav, start: start,
                                                      seconds: LanguageDetector.windowSeconds,
                                                      dest: window)
                    if let r = LanguageDetector.parse(stderr: try runDetect(window)) {
                        results.append(r)
                    }
                } catch {
                    // whisperFailed carries all of whisper's stderr — hundreds of
                    // model-load lines — so log only the exit status for it.
                    let reason: String
                    if case TranscriberError.whisperFailed(let status, _) = error {
                        reason = "whisper exited \(status)"
                    } else {
                        reason = "\(error)"
                    }
                    log("language detection: \(wav.lastPathComponent) at \(Int(start))s failed: \(reason)")
                }
                try? fm.removeItem(at: window)
            }
        }
        return LanguageDetector.decide(results)
    }

    /// One `whisper-cli -dl` call; returns its stderr. stderr goes to a temp
    /// file rather than a Pipe for the same reason as in `Transcriber`.
    private func runDetect(_ wav: URL) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: config.whisperBinary)
        proc.arguments = ["-m", config.multilingualModel, "-l", "auto", "-dl", "-f", wav.path]
        let errLog = FileManager.default.temporaryDirectory
            .appendingPathComponent("hearingaid-dl-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: errLog.path, contents: nil)
        let errHandle = try FileHandle(forWritingTo: errLog)
        defer {
            try? errHandle.close()
            try? FileManager.default.removeItem(at: errLog)
        }
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errHandle
        try proc.run()
        proc.waitUntilExit()
        let text = (try? String(contentsOf: errLog, encoding: .utf8)) ?? ""
        guard proc.terminationStatus == 0 else {
            throw TranscriberError.whisperFailed(proc.terminationStatus, text)
        }
        return text
    }
}
