import Foundation

/// The track a live audio frame belongs to. Raw values are the wire byte.
public enum LiveTrack: UInt8, Sendable, Codable {
    case you = 0, others = 1, room = 2

    /// Maps a recording-folder track tag (`you`, `others`, `room`) to a track.
    public init?(tag: String) {
        switch tag {
        case "you": self = .you
        case "others": self = .others
        case "room": self = .room
        default: return nil
        }
    }
}

/// A control event on `audio.sock`, sent as JSON in a frame with track 255.
/// Absent fields are omitted from the JSON.
public struct LiveEvent: Codable, Equatable, Sendable {
    public var event: String          // "state" | "started" | "stopped"
    public var recording: Bool?
    public var folder: String?
    public var micOnly: Bool?
    public var startedAt: String?     // ISO-8601 with fractional seconds

    public init(event: String, recording: Bool? = nil, folder: String? = nil,
                micOnly: Bool? = nil, startedAt: String? = nil) {
        self.event = event; self.recording = recording; self.folder = folder
        self.micOnly = micOnly; self.startedAt = startedAt
    }

    /// Sent on connect when nothing is being recorded.
    public static let idle = LiveEvent(event: "state", recording: false)

    public static func started(folder: String, micOnly: Bool, startedAt: Date) -> LiveEvent {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return LiveEvent(event: "started", folder: folder, micOnly: micOnly,
                         startedAt: f.string(from: startedAt))
    }

    public static func stopped(folder: String) -> LiveEvent {
        LiveEvent(event: "stopped", folder: folder)
    }
}

/// `frame := track:UInt8 length:UInt32(BE) payload`. Audio payload is PCM
/// s16le 16 kHz mono; track 255 carries a `LiveEvent` as JSON.
public enum LiveFrame {
    public static let eventTrack: UInt8 = 255
    public static let headerSize = 5

    public static func encode(track: UInt8, payload: Data) -> Data {
        var out = Data(capacity: headerSize + payload.count)
        out.append(track)
        let n = UInt32(payload.count)
        out.append(contentsOf: [UInt8(n >> 24 & 0xff), UInt8(n >> 16 & 0xff),
                                UInt8(n >> 8 & 0xff), UInt8(n & 0xff)])
        out.append(payload)
        return out
    }

    public static func encodeEvent(_ event: LiveEvent) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encode(track: eventTrack, payload: try encoder.encode(event))
    }
}

/// Incremental decoder: feed it whatever `read` returned, get complete items back.
public struct LiveFrameDecoder {
    public enum Item: Equatable, Sendable {
        case audio(LiveTrack, Data)
        case event(LiveEvent)
    }

    private var buffer = Data()
    public init() {}

    public mutating func feed(_ data: Data) throws -> [Item] {
        buffer.append(data)
        var items: [Item] = []
        while buffer.count >= LiveFrame.headerSize {
            let h = [UInt8](buffer.prefix(LiveFrame.headerSize))
            let len = Int(h[1]) << 24 | Int(h[2]) << 16 | Int(h[3]) << 8 | Int(h[4])
            guard buffer.count >= LiveFrame.headerSize + len else { break }
            let payload = Data(buffer.dropFirst(LiveFrame.headerSize).prefix(len))
            buffer = Data(buffer.dropFirst(LiveFrame.headerSize + len))
            if h[0] == LiveFrame.eventTrack {
                items.append(.event(try JSONDecoder().decode(LiveEvent.self, from: payload)))
            } else if let track = LiveTrack(rawValue: h[0]) {
                items.append(.audio(track, payload))
            }   // unknown track: skip, so old clients survive new tracks
        }
        return items
    }
}
