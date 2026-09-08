import Foundation
import HearingAidCore

func postProcessorTests() {
    suite("PostProcessor.resolveSource") {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }

        // The 2026-08-06 layout: both raws, plus a leftover 16k for others.
        let crashed = try makeFolder(in: base, named: "crashed",
                                     files: ["you.raw.wav", "others.raw.wav", "others.16k.wav"])
        expectEqual(PostProcessor.resolveSource(folder: crashed, tag: "you"),
                    .raw(crashed.appendingPathComponent("you.raw.wav")))
        expectEqual(PostProcessor.resolveSource(folder: crashed, tag: "others"),
                    .raw(crashed.appendingPathComponent("others.raw.wav")))

        // Crash after archiving: only the m4a survives.
        let archived = try makeFolder(in: base, named: "archived", files: ["you.m4a"])
        expectEqual(PostProcessor.resolveSource(folder: archived, tag: "you"),
                    .m4a(archived.appendingPathComponent("you.m4a")))
        expect(PostProcessor.resolveSource(folder: archived, tag: "others") == nil,
               "no audio for others")

        // Raw wins over m4a — it's the higher-fidelity source.
        let both = try makeFolder(in: base, named: "both", files: ["you.raw.wav", "you.m4a"])
        expectEqual(PostProcessor.resolveSource(folder: both, tag: "you"),
                    .raw(both.appendingPathComponent("you.raw.wav")))

        let empty = try makeFolder(in: base, named: "empty", files: [])
        expect(PostProcessor.resolveSource(folder: empty, tag: "you") == nil, "empty folder")
    }

    suite("PostProcessor.isUsable16k") {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = dir.appendingPathComponent("others.raw.wav")
        let complete = dir.appendingPathComponent("complete.16k.wav")
        let truncated = dir.appendingPathComponent("truncated.16k.wav")
        try writeSilentWav(source, seconds: 3, sampleRate: 48000)
        try writeSilentWav(complete, seconds: 3)
        try writeSilentWav(truncated, seconds: 1)

        expect(PostProcessor.isUsable16k(complete, matching: source),
               "same duration at a different rate is reusable")
        expect(!PostProcessor.isUsable16k(truncated, matching: source),
               "short 16k means a crash mid-downsample — regenerate")
        expect(!PostProcessor.isUsable16k(dir.appendingPathComponent("missing.wav"),
                                          matching: source),
               "absent 16k — regenerate")
    }

    suite("PostProcessor.duration") {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = dir.appendingPathComponent("two.wav")
        try writeSilentWav(wav, seconds: 2)
        let d = PostProcessor.duration(of: wav)
        expect(d != nil && abs(d! - 2) < 0.01, "2 s wav reads as 2 s, got \(String(describing: d))")
        expect(PostProcessor.duration(of: dir.appendingPathComponent("nope.wav")) == nil,
               "missing file has no duration")
    }

    suite("PostProcessor.repairUnfinalizedAudio") {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }

        // The folder a killed daemon leaves: mic wav never finalized, system
        // wav closed cleanly, plus a stub 16k from the run that already failed.
        let folder = base.appendingPathComponent("2026-09-04_14-04-30", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let you = folder.appendingPathComponent("you.raw.wav")
        let others = folder.appendingPathComponent("others.raw.wav")
        try writeSilentWav(you, seconds: 3, sampleRate: 48000)
        try writeSilentWav(others, seconds: 3, sampleRate: 48000)
        try unfinalizeWav(you)

        expectEqual(try PostProcessor.repairUnfinalizedAudio(folder: folder), ["you"],
                    "only the unfinalized track is repaired")
        let d = PostProcessor.duration(of: you)
        expect(d != nil && abs(d! - 3) < 0.01,
               "you.raw.wav readable again, got \(String(describing: d))")

        // A folder with nothing to fix reports nothing and is safe to re-run.
        expectEqual(try PostProcessor.repairUnfinalizedAudio(folder: folder), [],
                    "second pass has nothing to repair")

        // Missing tracks are not this function's problem — process() reports those.
        let bare = try makeFolder(in: base, named: "bare", files: [])
        expectEqual(try PostProcessor.repairUnfinalizedAudio(folder: bare), [],
                    "no audio, nothing to repair")
    }
}
