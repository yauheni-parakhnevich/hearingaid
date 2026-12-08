import Foundation

/// A subscriber's outgoing frames. Audio is bounded by `maxAudioBytes`: when
/// over, the oldest *audio* frames are dropped (a live view would rather skip
/// ahead than lag). Event frames are never dropped. Not thread-safe; the owner
/// locks around it.
public struct FrameQueue {
    public let maxAudioBytes: Int
    private var items: [(data: Data, isAudio: Bool)] = []
    public private(set) var audioBytes = 0
    /// Audio frames dropped since the last `popAll()`.
    public private(set) var dropped = 0

    public init(maxAudioBytes: Int) { self.maxAudioBytes = maxAudioBytes }

    public var isEmpty: Bool { items.isEmpty }

    public mutating func push(_ data: Data, isAudio: Bool) {
        items.append((data, isAudio))
        guard isAudio else { return }
        audioBytes += data.count
        // Keep the newest audio frame even if it alone exceeds the limit.
        while audioBytes > maxAudioBytes,
              let i = items.firstIndex(where: { $0.isAudio }),
              i != items.count - 1 {
            audioBytes -= items[i].data.count
            items.remove(at: i)
            dropped += 1
        }
    }

    /// Takes everything queued, in order, and resets the drop counter.
    public mutating func popAll() -> [Data] {
        let out = items.map(\.data)
        items.removeAll(keepingCapacity: true)
        audioBytes = 0
        dropped = 0
        return out
    }
}
