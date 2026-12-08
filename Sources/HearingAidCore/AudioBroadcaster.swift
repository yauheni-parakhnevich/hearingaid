import Foundation

/// Serves live audio on a Unix socket (`audio.sock`). Independent of the
/// control socket, which `stop` holds for minutes. Publishing never blocks:
/// each subscriber has a bounded queue drained by its own writer thread.
public final class AudioBroadcaster: @unchecked Sendable {
    /// ~5 s of two 16 kHz s16 mono tracks.
    public static let maxQueuedAudioBytes = 320_000

    private let socketPath: String
    private let lock = NSLock()
    private var subscribers: [Subscriber] = []
    /// Replayed to each new subscriber: `idle`, or the `started` event in force.
    private var current: LiveEvent = .idle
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
        lock.lock(); running = false; lock.unlock()
        if listenFD >= 0 { Darwin.close(listenFD); listenFD = -1 }
        unlink(socketPath)
        lock.lock(); let subs = subscribers; subscribers = []; lock.unlock()
        subs.forEach { $0.close() }
    }

    public var hasSubscribers: Bool { subscriberCount > 0 }

    public var subscriberCount: Int {
        lock.lock(); defer { lock.unlock() }
        subscribers.removeAll { $0.isClosed }
        return subscribers.count
    }

    public func publish(track: LiveTrack, pcm: Data) {
        let frame = LiveFrame.encode(track: track.rawValue, payload: pcm)
        broadcast(frame, isAudio: true)
    }

    public func publish(event: LiveEvent) {
        guard let frame = try? LiveFrame.encodeEvent(event) else { return }
        lock.lock()
        current = event.event == "started" ? event : .idle
        lock.unlock()
        broadcast(frame, isAudio: false)
    }

    private func broadcast(_ frame: Data, isAudio: Bool) {
        lock.lock(); defer { lock.unlock() }
        subscribers.removeAll { !$0.enqueue(frame, isAudio: isAudio) }
    }

    private func add(_ fd: Int32) {
        UnixSocket.disableSigpipe(fd)
        let sub = Subscriber(fd: fd, maxAudioBytes: Self.maxQueuedAudioBytes)
        lock.lock(); defer { lock.unlock() }
        // Enqueue the replay under the lock so no publish can slip in before it.
        if let frame = try? LiveFrame.encodeEvent(current) { _ = sub.enqueue(frame, isAudio: false) }
        subscribers.append(sub)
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
        cond.unlock()
        shutdown(fd, SHUT_RDWR)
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
