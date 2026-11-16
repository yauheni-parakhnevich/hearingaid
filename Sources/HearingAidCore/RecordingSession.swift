import Foundation

/// Orchestrates a single recording: captures mic + system audio (or the mic
/// alone), then on `finish()` hands the folder to `PostProcessor` for
/// transcription, merging, and archival.
public final class RecordingSession {
    private let config: Config
    public let startedAt: Date
    /// Readable so the daemon can report which folder it is recording into —
    /// `process` needs that to leave an in-flight recording alone.
    public let folder: URL
    /// Mic only, for in-person meetings: no system capture, and the track is
    /// `room` rather than `you` since the mic hears everyone present.
    public let micOnly: Bool
    private let micWav: URL
    private let sysWav: URL?
    private var mic: MicCapture?
    private var sys: SystemCapture?
    public private(set) var isRecording = false

    public init(config: Config, now: Date, micOnly: Bool = false) throws {
        self.config = config
        self.startedAt = now
        self.micOnly = micOnly
        let stamp = RecordingSession.folderName(now)
        self.folder = config.expandedBaseDir.appendingPathComponent(stamp, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let layout: RecordingFolder.Layout = micOnly ? .room : .dual
        self.micWav = folder.appendingPathComponent("\(layout.tags[0]).raw.wav")
        self.sysWav = micOnly ? nil : folder.appendingPathComponent("others.raw.wav")
    }

    public static func folderName(_ date: Date) -> String {
        RecordingFolder.name(date)
    }

    public func start() throws {
        let mic = MicCapture(url: micWav)
        let sys = sysWav.map { SystemCapture(url: $0) }
        try sys?.start()     // start tap first (slower to spin up)
        try mic.start()
        self.mic = mic; self.sys = sys
        isRecording = true
    }

    /// Stops capture, runs the transcription pipeline, returns the recording folder.
    public func finish() async throws -> URL {
        mic?.stop(); sys?.stop()
        isRecording = false
        try await PostProcessor(config: config).process(folder: folder, startedAt: startedAt)
        return folder
    }
}
