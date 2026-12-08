import AVFoundation
import Foundation

/// Records the microphone to a WAV file via AVAudioEngine. Uses the ordinary
/// microphone TCC path (NSMicrophoneUsageDescription), which prompts fine.
///
/// The engine STOPS itself whenever the input route or format changes (default
/// input switch, Bluetooth headset entering/leaving HFP) and does not restart
/// on its own — observed as a mic track that ended at 10:42 of a 59-minute call.
/// So this listens for the configuration-change notification and restarts,
/// converting any new hardware format onto the original file format.
/// `@unchecked Sendable`: mutable state is confined to `restartQueue` (restart
/// path) or guarded inside `RateAdaptingWriter`'s lock (tap path); the
/// notification closure only hops onto `restartQueue`.
public final class MicCapture: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let url: URL
    private var writer: RateAdaptingWriter?
    private var observer: NSObjectProtocol?
    private let restartQueue = DispatchQueue(label: "com.hearingaid.mic.restart")
    private var stopped = false

    private let liveTap: LiveTap?

    public init(url: URL, liveTap: LiveTap? = nil) { self.url = url; self.liveTap = liveTap }

    public func start() throws {
        let format = engine.inputNode.outputFormat(forBus: 0)
        writer = try RateAdaptingWriter(url: url, format: format)
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.restartQueue.async { self.restart(attempt: 0) }
        }
        try attachTapAndStart()
    }

    private func attachTapAndStart() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buf, _ in
            try? self?.writer?.write(buf)
            self?.liveTap?.feed(buf)
        }
        try engine.start()
    }

    /// Re-arms the engine after a configuration change. The change often lands
    /// as a burst (device tears down, then the new one appears), during which
    /// the input format is transient — retry a few times before giving up.
    private func restart(attempt: Int) {
        guard !stopped else { return }
        engine.inputNode.removeTap(onBus: 0)
        let format = engine.inputNode.outputFormat(forBus: 0)
        if format.sampleRate > 0, format.channelCount > 0,
           (try? attachTapAndStart()) != nil {
            warn("mic input changed — resumed at \(Int(format.sampleRate)) Hz")
            return
        }
        guard attempt < 5 else {
            warn("mic restart failed after \(attempt) attempts — mic track will be short")
            return
        }
        restartQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.restart(attempt: attempt + 1)
        }
    }

    public func stop() {
        restartQueue.sync { stopped = true }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        writer?.close()
        writer = nil
    }

    private func warn(_ message: String) {
        FileHandle.standardError.write(Data("mic capture: \(message)\n".utf8))
    }
}
