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
    }
}
