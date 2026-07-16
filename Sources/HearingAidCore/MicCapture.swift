import AVFoundation
import Foundation

/// Records the microphone to a WAV file via AVAudioEngine. Uses the ordinary
/// microphone TCC path (NSMicrophoneUsageDescription), which prompts fine.
public final class MicCapture {
    private let engine = AVAudioEngine()
    private let url: URL
    private var file: AVAudioFile?

    public init(url: URL) { self.url = url }

    public func start() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        self.file = file
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buf, _ in
            try? self?.file?.write(from: buf)
        }
        try engine.start()
    }

    public func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        file = nil
    }
}
