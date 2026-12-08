import Foundation
import HearingAidCore

func liveFrameTests() {
    suite("LiveFrame") {
        // Header: track byte + big-endian UInt32 length.
        let pcm = Data([1, 2, 3, 4])
        let frame = LiveFrame.encode(track: LiveTrack.others.rawValue, payload: pcm)
        expectEqual([UInt8](frame), [1, 0, 0, 0, 4, 1, 2, 3, 4], "audio frame bytes")

        // Round trip, fed one byte at a time — the decoder must buffer partial frames.
        let started = LiveEvent.started(folder: "/r/2026-12-08_10-00-00", micOnly: false,
                                        startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        var stream = Data()
        stream.append(try LiveFrame.encodeEvent(started))
        stream.append(LiveFrame.encode(track: LiveTrack.you.rawValue, payload: pcm))
        stream.append(LiveFrame.encode(track: 7, payload: Data([9])))      // unknown track: skipped
        stream.append(try LiveFrame.encodeEvent(.stopped(folder: "/r/2026-12-08_10-00-00")))
        var decoder = LiveFrameDecoder()
        var items: [LiveFrameDecoder.Item] = []
        for byte in stream { items += try decoder.feed(Data([byte])) }
        expectEqual(items.count, 3, "two events + one audio frame, unknown track skipped")
        expectEqual(items.first, .event(started))
        expectEqual(items.dropFirst().first, .audio(.you, pcm))
        expectEqual(items.last, .event(.stopped(folder: "/r/2026-12-08_10-00-00")))

        // Event JSON omits absent fields and uses ISO-8601 with fractional seconds.
        let json = String(decoding: try LiveFrame.encodeEvent(.idle).dropFirst(5), as: UTF8.self)
        expectEqual(json, #"{"event":"state","recording":false}"#)
        // Field names are the client contract.
        let startedJSON = String(decoding: try LiveFrame.encodeEvent(started).dropFirst(5), as: UTF8.self)
        expectEqual(startedJSON,
                    #"{"event":"started","folder":"/r/2026-12-08_10-00-00","micOnly":false,"startedAt":"2027-01-15T08:00:00.000Z"}"#)
        expect(started.startedAt?.hasPrefix("2027-01-15T") == true,
               "startedAt is ISO-8601 — got \(started.startedAt ?? "nil")")
        expect(started.startedAt?.contains(".") == true, "fractional seconds present")

        expectEqual(LiveTrack(tag: "room"), .room)
        expectEqual(LiveTrack(tag: "nope"), nil)
    }
}
