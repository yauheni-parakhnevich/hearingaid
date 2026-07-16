import Foundation
import HearingAidCore

func whisperOutputTests() {
    suite("WhisperOutput") {
        let json = """
        { "transcription": [
            { "offsets": { "from": 0, "to": 3000 }, "text": " Hi, can you hear me?" },
            { "offsets": { "from": 3200, "to": 5000 }, "text": " Yes." }
        ] }
        """.data(using: .utf8)!
        let segs = try WhisperOutput.parse(json)
        expectEqual(segs.count, 2)
        expectEqual(segs[0].start, 0.0)
        expectEqual(segs[0].end, 3.0)
        expectEqual(segs[0].text, "Hi, can you hear me?")
        expectEqual(segs[1].start, 3.2)

        let empty = """
        { "transcription": [ { "offsets": { "from": 0, "to": 500 }, "text": "   " } ] }
        """.data(using: .utf8)!
        expect(try WhisperOutput.parse(empty).isEmpty, "blank text skipped")
    }
}
