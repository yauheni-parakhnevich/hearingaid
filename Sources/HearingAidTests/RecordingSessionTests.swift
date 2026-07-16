import Foundation
import HearingAidCore

func recordingSessionTests() {
    suite("RecordingSession") {
        let name = RecordingSession.folderName(Date(timeIntervalSince1970: 0))
        // yyyy-MM-dd_HH-mm-ss  (exact digits vary by timezone; check the shape)
        let ok = name.range(of: "^\\d{4}-\\d{2}-\\d{2}_\\d{2}-\\d{2}-\\d{2}$", options: .regularExpression) != nil
        expect(ok, "folderName shape, got \(name)")
    }
}
