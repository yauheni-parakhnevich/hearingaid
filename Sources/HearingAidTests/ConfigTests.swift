import Foundation
import HearingAidCore

func configTests() {
    suite("Config") {
        let c = Config.default
        expectEqual(c.language, "auto")
        expectEqual(c.audioFormat, "m4a")
        expect(c.whisperModel.hasSuffix("ggml-large-v3-turbo.bin"), "model default")
        expect(c.vadModel.hasSuffix("ggml-silero-v6.2.0.bin"), "VAD model default")
        expectEqual(c.baseDir, "~/Recordings")

        var t = Config.default
        t.baseDir = "~/Recordings"
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        expectEqual(t.expandedBaseDir.path, home + "/Recordings")

        let data = try JSONEncoder().encode(c)
        expectEqual(try JSONDecoder().decode(Config.self, from: data), c)
    }

    suite("Config decoding an older file") {
        // Every config.json on disk predates `multilingualModel`. Decoding must
        // fill it in, not fail — `Config.load()` swallows a decode error and
        // returns `.default`, which would silently reset every other setting.
        let older = """
        {
          "baseDir": "~/Meetings",
          "whisperBinary": "/opt/whisper/whisper-cli",
          "whisperModel": "/opt/whisper/ggml-base.en.bin",
          "language": "en",
          "audioFormat": "m4a"
        }
        """
        let c = try JSONDecoder().decode(Config.self, from: Data(older.utf8))
        expectEqual(c.baseDir, "~/Meetings", "existing settings survive")
        expectEqual(c.language, "en", "existing settings survive")
        expectEqual(c.multilingualModel, Config.default.multilingualModel,
                    "missing key falls back to the default")
        expectEqual(c.whisperModel, "/opt/whisper/ggml-base.en.bin", "chosen model survives")
        expectEqual(c.vadModel, Config.default.vadModel, "missing VAD key falls back too")

        expect(Config.default.multilingualModel.hasSuffix("ggml-large-v3-turbo.bin"),
               "multilingual default is the turbo model, got \(Config.default.multilingualModel)")
        expect(!Config.default.multilingualModel.contains(".en."),
               "multilingual default must not be an English-only model")
    }

    suite("Transcriber arguments") {
        let wav = URL(fileURLWithPath: "/tmp/a.wav"), out = URL(fileURLWithPath: "/tmp/a")
        var c = Config.default
        c.whisperModel = "/m/turbo.bin"
        c.language = "en"

        // Any file that exists will do: only its presence is checked.
        c.vadModel = CommandLine.arguments[0]
        expectEqual(Transcriber(config: c).arguments(wav16k: wav, outBase: out),
                    ["-m", "/m/turbo.bin", "-l", "en", "-oj", "-of", "/tmp/a", "-f", "/tmp/a.wav",
                     "--vad", "-vm", CommandLine.arguments[0]], "VAD on when its model exists")

        let plain = ["-m", "/m/turbo.bin", "-l", "en", "-oj", "-of", "/tmp/a", "-f", "/tmp/a.wav"]
        c.vadModel = "/nonexistent/silero.bin"
        expectEqual(Transcriber(config: c).arguments(wav16k: wav, outBase: out), plain,
                    "missing VAD model must not fail the transcription")
        c.vadModel = ""
        expectEqual(Transcriber(config: c).arguments(wav16k: wav, outBase: out), plain,
                    "empty string turns VAD off")
    }

    suite("Config summary keys") {
        let d = Config.default
        expectEqual(d.summarize, true, "summaries on by default")
        expectEqual(d.claudeBinary, "~/.local/bin/claude")
        expectEqual(d.summaryModel, "opus")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        expectEqual(d.expandedClaudeBinary, home + "/.local/bin/claude")

        // A config.json written before these keys existed keeps everything else.
        let older = #"{"baseDir": "~/Meetings", "language": "en"}"#
        let c = try JSONDecoder().decode(Config.self, from: Data(older.utf8))
        expectEqual(c.baseDir, "~/Meetings")
        expectEqual(c.summarize, true)
        expectEqual(c.summaryModel, "opus")

        let off = #"{"summarize": false, "summaryModel": "sonnet"}"#
        let o = try JSONDecoder().decode(Config.self, from: Data(off.utf8))
        expectEqual(o.summarize, false, "summarize: false is honoured")
        expectEqual(o.summaryModel, "sonnet")
        expectEqual(try JSONDecoder().decode(Config.self, from: try JSONEncoder().encode(o)), o,
                    "round-trips")
    }
}
