import Foundation
import HearingAidCore

func controlProtocolTests() {
    suite("ControlProtocol") {
        let data = try Wire.encode(Command.start)
        expect(data.last == UInt8(ascii: "\n"), "command encodes with trailing newline")
        expectEqual(try Wire.decode(Command.self, from: data), .start)
        let micOnly = try Wire.encode(Command.startMicOnly)
        expectEqual(try Wire.decode(Command.self, from: micOnly), .startMicOnly,
                    "mic-only start round-trips")
        expectEqual(String(decoding: micOnly, as: UTF8.self), "\"startMicOnly\"\n",
                    "wire form is the bare case name")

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

/// A client that gives up before a slow reply must not kill the server with
/// SIGPIPE (the daemon would die mid-call); the next client is still served.
func controlServerSigpipeTests() {
    suite("ControlServer survives a client that hangs up early") {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctl-\(UUID().uuidString.prefix(8)).sock").path
        defer { unlink(path) }
        let server = ControlServer(socketPath: path) { _ in
            usleep(300_000)        // slow, like stop during post-processing
            return Reply(ok: true, state: "idle", message: "idle")
        }
        Thread.detachNewThread { try? server.run() }
        var fd: Int32 = -1
        for _ in 0..<50 {
            if let c = try? UnixSocket.connect(path: path) { fd = c; break }
            usleep(20_000)
        }
        expect(fd >= 0, "server listening")
        let cmd = try Wire.encode(Command.status)
        _ = UnixSocket.writeAll(fd, cmd)
        close(fd)                  // hang up before the reply
        usleep(500_000)            // server writes into the closed socket meanwhile
        let reply = try ControlClient.send(.status, socketPath: path)
        expectEqual(reply.state, "idle")
    }
}
