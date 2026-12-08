@preconcurrency import AVFoundation
import Foundation

/// Carries a non-Sendable value onto the conversion queue. Safe here because
/// the copied buffer is owned by exactly one closure.
private struct Box<T>: @unchecked Sendable { let value: T }

/// One per track. `feed` is called on the capture thread (the IOProc is
/// real-time): it only checks for subscribers and copies the buffer — the
/// system tap's buffer is only valid during the callback. Conversion and
/// publishing happen on a serial queue.
public final class LiveTap: @unchecked Sendable {
    private let track: LiveTrack
    private let broadcaster: AudioBroadcaster
    private let queue: DispatchQueue
    private let converter = PCM16Converter()   // touched only on `queue`

    public init(track: LiveTrack, broadcaster: AudioBroadcaster) {
        self.track = track
        self.broadcaster = broadcaster
        self.queue = DispatchQueue(label: "com.hearingaid.live.\(track)")
    }

    public func feed(_ buffer: AVAudioPCMBuffer) {
        guard broadcaster.hasSubscribers, let copy = Self.copy(buffer) else { return }
        let box = Box(value: copy)
        queue.async { [self] in
            if let pcm = converter.convert(box.value) {
                broadcaster.publish(track: track, pcm: pcm)
            }
        }
    }

    /// Waits until every buffer fed so far has been converted and published,
    /// so an event published next (`stopped`) follows all of this track's audio.
    /// Call only after capture has stopped feeding.
    public func flush() { queue.sync {} }

    static func copy(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard b.frameLength > 0,
              let c = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: b.frameLength) else { return nil }
        c.frameLength = b.frameLength
        let src = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: b.audioBufferList))
        let dst = UnsafeMutableAudioBufferListPointer(c.mutableAudioBufferList)
        for (s, d) in zip(src, dst) {
            guard let sp = s.mData, let dp = d.mData else { continue }
            memcpy(dp, sp, Int(min(s.mDataByteSize, d.mDataByteSize)))
        }
        return c
    }
}
