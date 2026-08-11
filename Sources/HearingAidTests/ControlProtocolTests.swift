import Foundation
import HearingAidCore

func controlProtocolTests() {
    suite("ControlProtocol") {
        let data = try Wire.encode(Command.start)
        expect(data.last == UInt8(ascii: "\n"), "command encodes with trailing newline")
        expectEqual(try Wire.decode(Command.self, from: data), .start)

        let r = Reply(ok: true, state: "recording", message: "started")
        let d2 = try Wire.encode(r)
        expectEqual(try Wire.decode(Reply.self, from: d2), r)

        let withFolder = Reply(ok: true, state: "recording", message: "recording 5s",
                               folder: "/Users/me/Recordings/2026-08-11_09-00-00")
        expectEqual(try Wire.decode(Reply.self, from: try Wire.encode(withFolder)), withFolder)

        // A reply from before `folder` existed still decodes.
        let legacy = Data(#"{"ok":true,"state":"idle","message":"idle"}"#.utf8)
        expect(try Wire.decode(Reply.self, from: legacy).folder == nil,
               "absent folder decodes to nil")
    }
}
