import Foundation

public enum TranscriberError: Error { case whisperFailed(Int32, String), noJSON }

public struct Transcriber {
    let config: Config
    public init(config: Config) { self.config = config }

    /// whisper-cli arguments for one track. Each track is silent while the other
    /// side talks, and whisper fills silence with invented, looping sentences;
    /// VAD drops the silence first. Without the VAD model file whisper-cli
    /// would fail, so then it runs without VAD.
    public func arguments(wav16k: URL, outBase: URL) -> [String] {
        var args = [
            "-m", config.whisperModel,
            "-l", config.language,
            "-oj",
            "-of", outBase.path,
            "-f", wav16k.path,
        ]
        if FileManager.default.fileExists(atPath: config.vadModel) {
            args += ["--vad", "-vm", config.vadModel]
        }
        return args
    }

    /// Runs whisper-cli on a 16 kHz wav; returns parsed segments.
    /// `outBase` is the JSON output path prefix (whisper appends ".json").
    public func transcribe(wav16k: URL, outBase: URL) throws -> [Segment] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: config.whisperBinary)
        proc.arguments = arguments(wav16k: wav16k, outBase: outBase)
        // whisper-cli streams every segment to stdout and progress to stderr.
        // A Pipe nobody drains fills its 64 KB buffer and blocks the child
        // forever, so anything past roughly 40 minutes of audio hangs. stdout
        // is discarded outright — segments are read back from the JSON file —
        // and stderr goes to a temp file, which has no such limit and is still
        // there to quote if whisper fails.
        let errLog = FileManager.default.temporaryDirectory
            .appendingPathComponent("hearingaid-whisper-\(UUID().uuidString).log")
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
        if proc.terminationStatus != 0 {
            let text = (try? String(contentsOf: errLog, encoding: .utf8)) ?? ""
            throw TranscriberError.whisperFailed(proc.terminationStatus, text)
        }
        let jsonURL = URL(fileURLWithPath: outBase.path + ".json")
        guard let data = try? Data(contentsOf: jsonURL) else { throw TranscriberError.noJSON }
        return try WhisperOutput.parse(data)
    }
}
