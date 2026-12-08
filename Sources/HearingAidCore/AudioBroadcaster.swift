import Foundation
import os

/// Serves live audio on a Unix socket (`audio.sock`). Independent of the
/// control socket, which `stop` holds for minutes. Publishing never blocks:
/// each subscriber has a bounded queue drained by its own writer thread.
public final class AudioBroadcaster: @unchecked Sendable {
    /// ~5 s of two 16 kHz s16 mono tracks.
    public static let maxQueuedAudioBytes = 320_000

    private let socketPath: String
    private let lock = NSLock()
    private var subscribers: [Subscriber] = []
    private static let idleFrame = (try? LiveFrame.encodeEvent(.idle)) ?? Data()
    /// Replayed to each new subscriber: encoded `idle`, or the `started` event
    /// in force. Guarded by `lock`.
    private var currentFrame = AudioBroadcaster.idleFrame
    /// Mirrors `!subscribers.isEmpty` (updated while holding `lock`) so the
    /// real-time capture thread can check it without the broadcaster lock.
    private let anySubscribers = OSAllocatedUnfairLock(initialState: false)
    private var listenFD: Int32 = -1
    private var running = false

    public init(socketPath: String) { self.socketPath = socketPath }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    /// Darwin's close() does not wake a thread blocked in accept(), and the fd
    /// number could be reused by a later socket. So the accept loop polls with a
    /// timeout and re-checks `running` before every accept.
    public func start() throws {
        listenFD = try UnixSocket.listen(path: socketPath)
        lock.lock(); running = true; lock.unlock()
        let fd = listenFD
        let t = Thread { [weak self] in
            while true {
                guard let self, self.isRunning else { return }
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&pfd, 1, 200) > 0, self.isRunning else { continue }
                let client = accept(fd, nil, nil)
                if client >= 0 { self.add(client) }
            }
        }
        t.name = "hearingaid.audio.accept"
        t.start()
    }

    /// Stops accepting, closes the listening socket and every subscriber. Used
    /// by tests; the daemon keeps the broadcaster for its whole life.
    public func stop() {
        lock.lock()
        running = false
        let subs = subscribers
        subscribers = []
        syncSubscriberFlag()
        lock.unlock()
        if listenFD >= 0 { Darwin.close(listenFD); listenFD = -1 }
        unlink(socketPath)
        subs.forEach { $0.close() }
    }

    /// Cheap enough for the real-time capture thread: one unfair lock, no
    /// pruning. A closed subscriber is pruned on the next publish.
    public var hasSubscribers: Bool { anySubscribers.withLock { $0 } }

    public var subscriberCount: Int {
        lock.lock(); defer { lock.unlock() }
        subscribers.removeAll { $0.isClosed }
        syncSubscriberFlag()
        return subscribers.count
    }

    /// Call while holding `lock`.
    private func syncSubscriberFlag() {
        let any = !subscribers.isEmpty
        anySubscribers.withLock { $0 = any }
    }

    public func publish(track: LiveTrack, pcm: Data) {
        let frame = LiveFrame.encode(track: track.rawValue, payload: pcm)
        broadcast(frame, isAudio: true)
    }

    public func publish(event: LiveEvent) {
        guard let frame = try? LiveFrame.encodeEvent(event) else { return }
        // Replay state and delivery change together, so a subscriber joining
        // concurrently sees either the old state plus this event, or the new state.
        lock.lock(); defer { lock.unlock() }
        currentFrame = event.event == "started" ? frame : Self.idleFrame
        enqueueLocked(frame, isAudio: false)
    }

    private func broadcast(_ frame: Data, isAudio: Bool) {
        lock.lock(); defer { lock.unlock() }
        enqueueLocked(frame, isAudio: isAudio)
    }

    /// Call while holding `lock`.
    private func enqueueLocked(_ frame: Data, isAudio: Bool) {
        subscribers.removeAll { !$0.enqueue(frame, isAudio: isAudio) }
        syncSubscriberFlag()
    }

    private func add(_ fd: Int32) {
        UnixSocket.disableSigpipe(fd)
        let sub = Subscriber(fd: fd, maxAudioBytes: Self.maxQueuedAudioBytes)
        lock.lock()
        // Accepted just as stop() ran: don't keep a subscriber nobody will close.
        guard running else { lock.unlock(); sub.close(); return }
        // Enqueue the replay under the lock so no publish can slip in before it.
        _ = sub.enqueue(currentFrame, isAudio: false)
        subscribers.append(sub)
        syncSubscriberFlag()
        lock.unlock()
    }
}

/// One connected client: a queue and the thread that drains it to the socket.
final class Subscriber: @unchecked Sendable {
    private let fd: Int32
    private let cond = NSCondition()
    private var queue: FrameQueue
    private var closed = false

    init(fd: Int32, maxAudioBytes: Int) {
        self.fd = fd
        self.queue = FrameQueue(maxAudioBytes: maxAudioBytes)
        let t = Thread { [self] in self.drain() }
        t.name = "hearingaid.audio.subscriber"
        t.start()
    }

    var isClosed: Bool { cond.lock(); defer { cond.unlock() }; return closed }

    /// False once the subscriber is closed, so the broadcaster can drop it.
    func enqueue(_ frame: Data, isAudio: Bool) -> Bool {
        cond.lock(); defer { cond.unlock() }
        guard !closed else { return false }
        queue.push(frame, isAudio: isAudio)
        cond.signal()
        return true
    }

    func close() {
        cond.lock()
        guard !closed else { cond.unlock(); return }
        closed = true
        cond.signal()
        // Before unlocking: once the writer sees `closed` it closes the fd,
        // and the number could be reused.
        shutdown(fd, SHUT_RDWR)
        cond.unlock()
    }

    private func drain() {
        while true {
            cond.lock()
            while queue.isEmpty && !closed { cond.wait() }
            if closed { cond.unlock(); break }
            let dropped = queue.dropped
            let batch = queue.popAll()
            cond.unlock()
            if dropped > 0 {
                FileHandle.standardError.write(Data("live audio: slow subscriber, dropped \(dropped) frames\n".utf8))
            }
            for frame in batch where !UnixSocket.writeAll(fd, frame) {
                close()
                break
            }
        }
        Darwin.close(fd)
    }
}
