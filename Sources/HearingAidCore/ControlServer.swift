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
        unlink(socketPath)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathSize = MemoryLayout.size(ofValue: addr.sun_path)
        _ = withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            socketPath.withCString { cstr in
                strncpy(UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self),
                        cstr, pathSize - 1)
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        guard bindResult == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard listen(fd, 4) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }

        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { continue }
            handleClient(client)
        }
    }

    private func handleClient(_ client: Int32) {
        defer { close(client) }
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
