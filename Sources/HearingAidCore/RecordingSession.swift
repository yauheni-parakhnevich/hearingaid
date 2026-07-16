import Foundation

/// Orchestrates a single recording: captures mic + system audio, then on
/// `finish()` runs both tracks through the transcription pipeline, merges
/// them into a markdown transcript, archives the raw audio to m4a, and
/// writes session metadata.
public final class RecordingSession {
    private let config: Config
    public let startedAt: Date
    private let folder: URL
    private let micWav: URL
    private let sysWav: URL
    private var mic: MicCapture?
    private var sys: SystemCapture?
    public private(set) var isRecording = false

    public init(config: Config, now: Date) throws {
        self.config = config
        self.startedAt = now
        let stamp = RecordingSession.folderName(now)
        self.folder = config.expandedBaseDir.appendingPathComponent(stamp, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.micWav = folder.appendingPathComponent("you.raw.wav")
        self.sysWav = folder.appendingPathComponent("others.raw.wav")
    }

    public static func folderName(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f.string(from: date)
    }

    public func start() throws {
        let mic = MicCapture(url: micWav)
        let sys = SystemCapture(url: sysWav)
        try sys.start()      // start tap first (slower to spin up)
        try mic.start()
        self.mic = mic; self.sys = sys
        isRecording = true
    }

    /// Stops capture, runs the transcription pipeline, returns the recording folder.
    public func finish() async throws -> URL {
        mic?.stop(); sys?.stop()
        isRecording = false

        let transcriber = Transcriber(config: config)
        let youSegs = try transcribeTrack(raw: micWav, tag: "you", transcriber: transcriber)
        let othersSegs = try transcribeTrack(raw: sysWav, tag: "others", transcriber: transcriber)

        let header = "Recording — " + RecordingSession.headerStamp(startedAt)
        let md = TranscriptMerger.merge(you: youSegs, others: othersSegs, header: header)
        try md.write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)

        try writeMeta()
        try await archive(raw: micWav, name: "you.m4a")
        try await archive(raw: sysWav, name: "others.m4a")
        try? FileManager.default.removeItem(at: micWav)
        try? FileManager.default.removeItem(at: sysWav)
        return folder
    }

    private func transcribeTrack(raw: URL, tag: String, transcriber: Transcriber) throws -> [Segment] {
        let wav16 = folder.appendingPathComponent("\(tag).16k.wav")
        try AudioProcessing.downsampleToWhisperWav(source: raw, dest: wav16)
        let segs = try transcriber.transcribe(wav16k: wav16, outBase: folder.appendingPathComponent(tag))
        try? FileManager.default.removeItem(at: wav16)
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(tag).json"))
        return segs
    }

    private func archive(raw: URL, name: String) async throws {
        try await AudioProcessing.encodeM4A(source: raw, dest: folder.appendingPathComponent(name))
    }

    private func writeMeta() throws {
        let meta: [String: Any] = [
            "start": ISO8601DateFormatter().string(from: startedAt),
            "model": config.whisperModel,
            "language": config.language,
        ]
        let data = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appendingPathComponent("meta.json"))
    }

    private static func headerStamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }
}
