import Foundation
import HearingAidCore

func languageDetectorTests() {
    suite("AudioProcessing.extractWindow") {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }

        let source = base.appendingPathComponent("track.16k.wav")
        try writeSilentWav(source, seconds: 100)

        let mid = base.appendingPathComponent("mid.wav")
        try AudioProcessing.extractWindow(source: source, start: 10, seconds: 30, dest: mid)
        let midLen = PostProcessor.duration(of: mid)
        expect(midLen != nil && abs(midLen! - 30) < 0.01,
               "30 s window from the middle, got \(String(describing: midLen))")

        let tail = base.appendingPathComponent("tail.wav")
        try AudioProcessing.extractWindow(source: source, start: 90, seconds: 30, dest: tail)
        let tailLen = PostProcessor.duration(of: tail)
        expect(tailLen != nil && abs(tailLen! - 10) < 0.01,
               "window past the end is clamped, got \(String(describing: tailLen))")
    }

    suite("LanguageDetector.windowStarts") {
        expectEqual(LanguageDetector.windowStarts(duration: 10), [0],
                    "short track: one window over all of it")
        expectEqual(LanguageDetector.windowStarts(duration: 30), [0])
        expectEqual(LanguageDetector.windowStarts(duration: 100), [10, 30, 50, 70],
                    "90 clamps to 70 and is deduplicated")
        expectEqual(LanguageDetector.windowStarts(duration: 1000), [100, 300, 500, 700, 900])
    }

    suite("LanguageDetector.parse") {
        let real = """
        whisper_model_load: n_langs       = 100
        whisper_full_with_state: auto-detected language: en (p = 0.961002)
        """
        expectEqual(LanguageDetector.parse(stderr: real),
                    LanguageDetector.Detection(code: "en", confidence: 0.961002))
        expectEqual(LanguageDetector.parse(stderr: "whisper_model_load: n_langs = 100"), nil,
                    "no detection line")
        expectEqual(LanguageDetector.parse(stderr: ""), nil)
    }

    suite("LanguageDetector.decide") {
        typealias D = LanguageDetector.Detection
        expectEqual(LanguageDetector.decide([]), nil, "no windows")
        expectEqual(LanguageDetector.decide([D(code: "en", confidence: 0.37),
                                             D(code: "en", confidence: 0.32)]), nil,
                    "silence-level confidence never wins")

        // ru: 0.75 + 0.5 = 1.25 beats en: 1.0; en 0.25 is dropped outright.
        // Binary-exact fractions so the mean compares exactly.
        let mixed = [D(code: "ru", confidence: 0.75), D(code: "en", confidence: 1.0),
                     D(code: "ru", confidence: 0.5), D(code: "en", confidence: 0.25)]
        expectEqual(LanguageDetector.decide(mixed), D(code: "ru", confidence: 0.625),
                    "highest summed p wins; confidence is the winner's mean")

        expectEqual(LanguageDetector.decide([D(code: "ru", confidence: 0.75),
                                             D(code: "de", confidence: 0.75)]),
                    D(code: "de", confidence: 0.75), "tie goes to the alphabetically first")
    }
}
