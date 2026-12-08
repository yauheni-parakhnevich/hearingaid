import Foundation
import HearingAidCore

func recordingSessionTests() {
    suite("RecordingSession") {
        let name = RecordingSession.folderName(Date(timeIntervalSince1970: 0))
        // yyyy-MM-dd_HH-mm-ss  (exact digits vary by timezone; check the shape)
        let ok = name.range(of: "^\\d{4}-\\d{2}-\\d{2}_\\d{2}-\\d{2}-\\d{2}$", options: .regularExpression) != nil
        expect(ok, "folderName shape, got \(name)")
    }

    // No capture devices touched: the session is built but never started.
    suite("RecordingSession live events") {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("hars-\(getpid())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        var config = Config.default
        config.baseDir = base.path
        let path = NSTemporaryDirectory() + "hars-\(getpid()).sock"
        let b = AudioBroadcaster(socketPath: path)
        try b.start()
        defer { b.stop() }
        let c = try UnixSocket.connect(path: path)
        defer { close(c) }
        expectEqual(try readLiveItems(c, count: 1), [.event(.idle)], "subscriber sees idle")
        let s = try RecordingSession(config: config, now: Date(), broadcaster: b)
        expect(!s.isRecording, "not recording before start")
        expectEqual(try readLiveItems(c, count: 1, timeout: 0.3), [],
                    "a session that never started publishes nothing")
    }
}
