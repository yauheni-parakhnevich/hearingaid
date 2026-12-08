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
    private let layout: RecordingFolder.Layout
    private let broadcaster: AudioBroadcaster?
    private var mic: MicCapture?
    private var sys: SystemCapture?
    private var micTap: LiveTap?
    private var sysTap: LiveTap?
    public private(set) var isRecording = false

    public init(config: Config, now: Date, micOnly: Bool = false,
                broadcaster: AudioBroadcaster? = nil) throws {
        self.config = config
        self.broadcaster = broadcaster
        self.startedAt = now
        self.micOnly = micOnly
        let stamp = RecordingSession.folderName(now)
        self.folder = config.expandedBaseDir.appendingPathComponent(stamp, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let layout: RecordingFolder.Layout = micOnly ? .room : .dual
        self.layout = layout
        self.micWav = folder.appendingPathComponent("\(layout.tags[0]).raw.wav")
        self.sysWav = micOnly ? nil : folder.appendingPathComponent("others.raw.wav")
    }

    public static func folderName(_ date: Date) -> String {
        RecordingFolder.name(date)
    }

    public func start() throws {
        let micTap = broadcaster.flatMap { b in LiveTrack(tag: layout.tags[0]).map { LiveTap(track: $0, broadcaster: b) } }
        let sysTap = broadcaster.map { LiveTap(track: .others, broadcaster: $0) }
        let mic = MicCapture(url: micWav, liveTap: micTap)
        let sys = sysWav.map { SystemCapture(url: $0, liveTap: sysTap) }
        try sys?.start()     // start tap first (slower to spin up)
        do { try mic.start() } catch {
            // Don't leak the running IOProc and aggregate device.
            sys?.stop()
            throw error
        }
        self.mic = mic; self.sys = sys
        self.micTap = micTap; self.sysTap = sysTap
        isRecording = true
        broadcaster?.publish(event: .started(folder: folder.path, micOnly: micOnly, startedAt: startedAt))
    }

    /// Stops capture, runs the transcription pipeline, returns the recording folder.
    /// `stopped` goes out as soon as capture ends — live subscribers must not
    /// wait for whisper.
    public func finish() async throws -> URL {
        mic?.stop(); sys?.stop()
        isRecording = false
        // Buffers already handed to the taps are still converting; let them
        // out before `stopped` so no audio follows it.
        micTap?.flush(); sysTap?.flush()
        broadcaster?.publish(event: .stopped(folder: folder.path))
        try await PostProcessor(config: config).process(folder: folder, startedAt: startedAt)
        return folder
    }
}
