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

    suite("PostProcessor language variants") {
        // No override: every name and setting is exactly what it was before.
        expectEqual(PostProcessor.transcriptName(language: nil), "transcript.md")
        expectEqual(PostProcessor.metaName(language: nil), "meta.json")
        expectEqual(PostProcessor.effectiveConfig(Config.default, language: nil),
                    Config.default, "no override leaves the config untouched")

        // A language override renames the outputs so a second pass over an
        // already-transcribed folder cannot clobber the first transcript.
        expectEqual(PostProcessor.transcriptName(language: "ru"), "transcript_RU.md")
        expectEqual(PostProcessor.metaName(language: "ru"), "meta_RU.json")
        expectEqual(PostProcessor.transcriptName(language: "de"), "transcript_DE.md")

        // ...and swaps in the multilingual model. The default model is
        // English-only and answers `-l ru` with a warning, not an error, so
        // forgetting this would produce an English transcript of Russian speech.
        let ru = PostProcessor.effectiveConfig(Config.default, language: "ru")
        expectEqual(ru.whisperModel, Config.default.multilingualModel,
                    "override runs on the multilingual model")
        expectEqual(ru.language, "ru", "override reaches whisper as -l ru")
        expectEqual(ru.baseDir, Config.default.baseDir, "nothing else changes")

        // The transcript says which language pass produced it.
        let stamp = Date(timeIntervalSince1970: 1_757_000_000)
        expect(!PostProcessor.header(startedAt: stamp, language: nil).contains("("),
               "default header is unchanged")
        expect(PostProcessor.header(startedAt: stamp, language: "ru").hasSuffix(" (ru)"),
               "variant header names the language, got "
               + PostProcessor.header(startedAt: stamp, language: "ru"))
    }

    suite("PostProcessor.prepareLanguage") {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let model = dir.appendingPathComponent("ggml-large-v3-turbo.bin")
        try touch(model)
        var config = Config.default
        config.multilingualModel = model.path

        expectEqual(try PostProcessor.prepareLanguage("ru", config: config), "ru")
        expectEqual(try PostProcessor.prepareLanguage("RU", config: config), "ru",
                    "case is normalized so the filename suffix is predictable")
        expectEqual(try PostProcessor.prepareLanguage("yue", config: config), "yue",
                    "three-letter codes are valid")

        // The code becomes a filename. Nothing that can escape the folder.
        for bad in ["../../etc/passwd", "ru/x", "", "russian", "r"] {
            do {
                _ = try PostProcessor.prepareLanguage(bad, config: config)
                expect(false, "\(bad.debugDescription) should be rejected")
            } catch {}
        }

        // Refuse before spending minutes: whisper would otherwise warn and
        // transcribe Russian as English.
        var missing = Config.default
        missing.multilingualModel = dir.appendingPathComponent("absent.bin").path
        do {
            _ = try PostProcessor.prepareLanguage("ru", config: missing)
            expect(false, "a missing multilingual model should be refused")
        } catch {
            expect("\(error)".contains("download-ggml-model.sh"),
                   "error tells the user how to get the model, got \(error)")
        }
    }

    suite("PostProcessor.render") {
        let segs: [String: [Segment]] = [
            "room": [Segment(start: 4, end: 5, text: "second"),
                     Segment(start: 1, end: 2, text: "first")],
        ]
        expectEqual(PostProcessor.render(layout: .room, segments: segs, header: "H"),
                    "# H\n\n**[00:00:01]** first\n**[00:00:04]** second",
                    "room layout renders unlabelled, in start order")

        let you = [Segment(start: 0, end: 1, text: "hi")]
        let others = [Segment(start: 2, end: 3, text: "hello")]
        expectEqual(PostProcessor.render(layout: .dual,
                                         segments: ["you": you, "others": others], header: "H"),
                    TranscriptMerger.merge(you: you, others: others, header: "H"),
                    "dual layout is exactly the existing merge")
    }

    suite("PostProcessor.repairUnfinalizedAudio mic-only") {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }

        let folder = base.appendingPathComponent("2026-11-16_10-00-00", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let room = folder.appendingPathComponent("room.raw.wav")
        try writeSilentWav(room, seconds: 2, sampleRate: 48000)
        try unfinalizeWav(room)

        expectEqual(try PostProcessor.repairUnfinalizedAudio(folder: folder), ["room"])
        let d = PostProcessor.duration(of: room)
        expect(d != nil && abs(d! - 2) < 0.01,
               "room.raw.wav readable again, got \(String(describing: d))")
    }

    suite("PostProcessor.detectedConfig") {
        let c = Config.default
        let none = PostProcessor.detectedConfig(c, detected: nil)
        expectEqual(none.whisperModel, c.whisperModel, "nothing detected → English model")
        expectEqual(none.language, "en")

        let en = PostProcessor.detectedConfig(
            c, detected: LanguageDetector.Detection(code: "en", confidence: 0.9))
        expectEqual(en.whisperModel, c.whisperModel, "English stays on the fast .en model")
        expectEqual(en.language, "en")

        let ru = PostProcessor.detectedConfig(
            c, detected: LanguageDetector.Detection(code: "ru", confidence: 0.9))
        expectEqual(ru.whisperModel, c.multilingualModel, "other languages need the multilingual model")
        expectEqual(ru.language, "ru")
    }
}
