import Foundation
import HearingAidCore

func frameQueueTests() {
    suite("FrameQueue") {
        var q = FrameQueue(maxAudioBytes: 10)
        q.push(Data([0xE0]), isAudio: false)               // event
        q.push(Data(repeating: 1, count: 4), isAudio: true)
        q.push(Data(repeating: 2, count: 4), isAudio: true)
        expectEqual(q.dropped, 0)
        q.push(Data(repeating: 3, count: 4), isAudio: true)  // 12 > 10: oldest audio goes
        expectEqual(q.dropped, 1, "one audio frame dropped")
        expectEqual(q.audioBytes, 8)
        let all = q.popAll()
        expectEqual(all.map { $0.first! }, [0xE0, 2, 3], "event kept, oldest audio dropped, order kept")
        expect(q.isEmpty, "popAll empties the queue")
        expectEqual(q.audioBytes, 0)

        // Events are never dropped, even past the limit.
        var e = FrameQueue(maxAudioBytes: 2)
        for i in 0..<5 { e.push(Data([UInt8(i)]), isAudio: false) }
        expectEqual(e.popAll().count, 5)

        // An audio frame larger than the limit on its own is still delivered.
        var big = FrameQueue(maxAudioBytes: 2)
        big.push(Data(repeating: 9, count: 5), isAudio: true)
        expectEqual(big.popAll().count, 1)
    }
}
