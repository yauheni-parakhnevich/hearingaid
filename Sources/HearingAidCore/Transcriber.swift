import Foundation

public enum TranscriberError: Error { case whisperFailed(Int32, String), noJSON }

public struct Transcriber {
    let config: Config
    public init(config: Config) { self.config = config }

    /// Runs whisper-cli on a 16 kHz wav; returns parsed segments.
    /// `outBase` is the JSON output path prefix (whisper appends ".json").
    public func transcribe(wav16k: URL, outBase: URL) throws -> [Segment] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: config.whisperBinary)
        proc.arguments = [
            "-m", config.whisperModel,
            "-l", config.language,
            "-oj",
            "-of", outBase.path,
            "-f", wav16k.path,
        ]
        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = Pipe()
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            throw TranscriberError.whisperFailed(proc.terminationStatus,
                String(data: errData, encoding: .utf8) ?? "")
        }
        let jsonURL = URL(fileURLWithPath: outBase.path + ".json")
        guard let data = try? Data(contentsOf: jsonURL) else { throw TranscriberError.noJSON }
        return try WhisperOutput.parse(data)
    }
}
