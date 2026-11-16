import Foundation

public enum Command: String, Codable { case start, startMicOnly, stop, status }

public struct Reply: Codable, Equatable {
    public var ok: Bool
    public var state: String     // "idle" | "recording"
    public var message: String
    /// Folder of the active recording, when there is one. Optional so replies
    /// written before this field existed still decode, and so every existing
    /// call site keeps working unchanged.
    public var folder: String?
    public init(ok: Bool, state: String, message: String, folder: String? = nil) {
        self.ok = ok; self.state = state; self.message = message; self.folder = folder
    }
}

public enum Wire {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        var data = try JSONEncoder().encode(value)
        data.append(UInt8(ascii: "\n"))
        return data
    }
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let trimmed = data.last == UInt8(ascii: "\n") ? data.dropLast() : data[...]
        return try JSONDecoder().decode(T.self, from: Data(trimmed))
    }
}
