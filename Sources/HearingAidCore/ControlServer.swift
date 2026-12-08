import Foundation

public final class ControlServer: @unchecked Sendable {
    private let socketPath: String
    private let handler: (Command) -> Reply
    private var fd: Int32 = -1

    public init(socketPath: String, handler: @escaping (Command) -> Reply) {
        self.socketPath = socketPath
        self.handler = handler
    }

    public func run() throws {
        fd = try UnixSocket.listen(path: socketPath)

        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { continue }
            handleClient(client)
        }
    }

    private func handleClient(_ client: Int32) {
        defer { close(client) }
        // A client may give up before a slow command (stop) replies; writing to
        // the closed socket must return EPIPE, not kill the daemon.
        UnixSocket.disableSigpipe(client)
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = read(client, &buf, buf.count)
        guard n > 0 else { return }
        let data = Data(buf[0..<n])
        guard let cmd = try? Wire.decode(Command.self, from: data) else { return }
        let reply = handler(cmd)
        if let out = try? Wire.encode(reply) {
            out.withUnsafeBytes { _ = write(client, $0.baseAddress, out.count) }
        }
    }
}
