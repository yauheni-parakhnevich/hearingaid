import AVFoundation
import Foundation
import HearingAidCore

func sampleRateFixTests() {
    suite("SampleRateFix.inferredRate") {
        // Bluetooth HFP: device really ran at 16 kHz for an hour, header claims 48 kHz.
        expectEqual(SampleRateFix.inferredRate(frames: 16000 * 3600, elapsed: 3600,
                                               headerRate: 48000), 16000,
                    "hour of 16 kHz frames under a 48 kHz header")

        // Same failure at 24 kHz (the observed factor-2 recording).
        expectEqual(SampleRateFix.inferredRate(frames: 24000 * 1702, elapsed: 1702,
                                               headerRate: 48000), 24000,
                    "factor-2 mismatch snaps to 24 kHz")

        // Healthy capture: measured matches header — nothing to fix.
        expect(SampleRateFix.inferredRate(frames: 48000 * 100, elapsed: 100,
                                          headerRate: 48000) == nil,
               "matching rate needs no correction")

        // Small clock slop still counts as matching the snapped standard rate.
        expectEqual(SampleRateFix.inferredRate(frames: 16050 * 600, elapsed: 600,
                                               headerRate: 48000), 16000,
                    "2% slop still snaps to 16 kHz")

        // Rate changed mid-recording: average lands between standards — refuse to guess.
        expect(SampleRateFix.inferredRate(frames: 30000 * 600, elapsed: 600,
                                          headerRate: 48000) == nil,
               "mixed-rate average matches no standard rate")

        // Too short to trust wall-clock evidence.
        expect(SampleRateFix.inferredRate(frames: 16000 * 5, elapsed: 5,
                                          headerRate: 48000) == nil,
               "under 10 s of evidence is ignored")

        expect(SampleRateFix.inferredRate(frames: 0, elapsed: 3600,
                                          headerRate: 48000) == nil,
               "no frames, no inference")
    }

    suite("SampleRateFix.patchWavSampleRate") {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 2 s at 48 kHz; after patching to 16 kHz the same frames read as 6 s.
        let wav = dir.appendingPathComponent("patch.wav")
        try writeSilentWav(wav, seconds: 2, sampleRate: 48000)
        try SampleRateFix.patchWavSampleRate(url: wav, to: 16000)
        let f = try AVAudioFile(forReading: wav)
        expectEqual(f.processingFormat.sampleRate, 16000, "header rate rewritten")
        let dur = Double(f.length) / f.processingFormat.sampleRate
        expect(abs(dur - 6.0) < 0.01, "2 s of 48 kHz frames reads as 6 s at 16 kHz, got \(dur)")

        // Not a wav — must throw, not corrupt.
        let junk = dir.appendingPathComponent("junk.wav")
        try Data("this is not a riff file at all".utf8).write(to: junk)
        do {
            try SampleRateFix.patchWavSampleRate(url: junk, to: 16000)
            expect(false, "patching junk should throw")
        } catch {}

        do {
            try SampleRateFix.patchWavSampleRate(
                url: dir.appendingPathComponent("missing.wav"), to: 16000)
            expect(false, "patching a missing file should throw")
        } catch {}
    }
}
