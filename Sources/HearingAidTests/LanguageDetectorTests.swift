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
}
