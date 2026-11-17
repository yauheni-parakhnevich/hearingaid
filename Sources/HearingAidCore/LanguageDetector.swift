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
}
