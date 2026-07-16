import Foundation

public enum ControlClientError: Error { case connectFailed, noReply }

public enum ControlClient {
    public static func send(_ cmd: Command, socketPath: String) throws -> Reply {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ControlClientError.connectFailed }
        defer { close(fd) }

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
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) }
        }
        guard ok == 0 else { throw ControlClientError.connectFailed }

        let out = try Wire.encode(cmd)
        out.withUnsafeBytes { _ = write(fd, $0.baseAddress, out.count) }

        var buf = [UInt8](repeating: 0, count: 4096)
        let n = read(fd, &buf, buf.count)
        guard n > 0 else { throw ControlClientError.noReply }
        return try Wire.decode(Reply.self, from: Data(buf[0..<n]))
    }
}
