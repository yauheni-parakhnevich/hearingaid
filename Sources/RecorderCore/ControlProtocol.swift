import Foundation

public enum Command: String, Codable { case start, stop, status }

public struct Reply: Codable, Equatable {
    public var ok: Bool
    public var state: String     // "idle" | "recording"
    public var message: String
    public init(ok: Bool, state: String, message: String) {
        self.ok = ok; self.state = state; self.message = message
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
