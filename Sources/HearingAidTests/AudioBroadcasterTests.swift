import AVFoundation
import Foundation
import HearingAidCore

/// Reads until `count` items arrived or `timeout` passed.
func readLiveItems(_ fd: Int32, count: Int, timeout: TimeInterval = 2) throws -> [LiveFrameDecoder.Item] {
    var decoder = LiveFrameDecoder()
    var items: [LiveFrameDecoder.Item] = []
    let deadline = Date().addingTimeInterval(timeout)
    var buf = [UInt8](repeating: 0, count: 65536)
    while items.count < count, Date() < deadline {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, 100) > 0 else { continue }
        let n = read(fd, &buf, buf.count)
        if n <= 0 { break }
        items += try decoder.feed(Data(buf[0..<n]))
    }
    return items
}

func audioBroadcasterTests() {
    suite("AudioBroadcaster") {
        // Short path: sockaddr_un.sun_path is 104 bytes.
        let path = NSTemporaryDirectory() + "hab-\(getpid()).sock"
        let b = AudioBroadcaster(socketPath: path)
        try b.start()
        defer { b.stop() }
        expect(!b.hasSubscribers, "no subscribers yet")

        // Idle connect → state event.
        let c1 = try UnixSocket.connect(path: path)
        defer { close(c1) }
        expectEqual(try readLiveItems(c1, count: 1), [.event(.idle)], "idle subscriber gets state")
        expect(b.hasSubscribers, "subscriber registered")

        // Started + audio reach the subscriber in order.
        let started = LiveEvent.started(folder: "/r/x", micOnly: false, startedAt: Date())
        b.publish(event: started)
        b.publish(track: .others, pcm: Data([1, 2, 3, 4]))
        expectEqual(try readLiveItems(c1, count: 2), [.event(started), .audio(.others, Data([1, 2, 3, 4]))])

        // A late subscriber is told a recording is in progress.
        let c2 = try UnixSocket.connect(path: path)
        expectEqual(try readLiveItems(c2, count: 1), [.event(started)], "late subscriber gets started")

        // A subscriber that goes away is dropped without crashing the server.
        close(c2)
        for _ in 0..<20 { b.publish(track: .you, pcm: Data(repeating: 0, count: 3200)); usleep(10_000) }
        b.publish(track: .you, pcm: Data([0, 0]))
        expectEqual(b.subscriberCount, 1, "closed subscriber removed")

        // Stopped returns the replay state to idle.
        b.publish(event: .stopped(folder: "/r/x"))
        let c3 = try UnixSocket.connect(path: path)
        defer { close(c3) }
        expectEqual(try readLiveItems(c3, count: 1), [.event(.idle)], "after stop, new subscriber sees idle")
    }

    suite("AudioBroadcaster stop") {
        let path = NSTemporaryDirectory() + "habs-\(getpid()).sock"
        let b = AudioBroadcaster(socketPath: path)
        try b.start()
        let c = try UnixSocket.connect(path: path)
        defer { close(c) }
        expectEqual(try readLiveItems(c, count: 1), [.event(.idle)])
        b.stop()
        expect(!b.hasSubscribers, "no subscribers after stop")
        // The server side is shut down: the client reads EOF within the timeout.
        var pfd = pollfd(fd: c, events: Int16(POLLIN), revents: 0)
        var buf = [UInt8](repeating: 0, count: 64)
        let ready = poll(&pfd, 1, 2000)
        expect(ready > 0 && read(c, &buf, buf.count) == 0, "existing client reads EOF after stop")
    }

    suite("AudioBroadcaster slow subscriber") {
        let path = NSTemporaryDirectory() + "habw-\(getpid()).sock"
        let b = AudioBroadcaster(socketPath: path)
        try b.start()
        defer { b.stop() }
        let c = try UnixSocket.connect(path: path)
        defer { close(c) }
        expectEqual(try readLiveItems(c, count: 1), [.event(.idle)])
        // Far more audio than the queue and socket buffers hold, unread.
        let chunk = Data(repeating: 0, count: 3200)
        let total = 2_000_000
        for _ in 0..<(total / chunk.count) { b.publish(track: .you, pcm: chunk) }
        let started = LiveEvent.started(folder: "/r/slow", micOnly: true, startedAt: Date())
        b.publish(event: started)
        // Drain until the event shows up; audio is dropped, events never are.
        var decoder = LiveFrameDecoder()
        var audioBytes = 0
        var sawEvent = false
        let deadline = Date().addingTimeInterval(5)
        var rbuf = [UInt8](repeating: 0, count: 65536)
        while !sawEvent, Date() < deadline {
            var pfd = pollfd(fd: c, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 100) > 0 else { continue }
            let n = read(c, &rbuf, rbuf.count)
            if n <= 0 { break }
            for item in try decoder.feed(Data(rbuf[0..<n])) {
                switch item {
                case .event(let e): sawEvent = sawEvent || e == started
                case .audio(_, let pcm): audioBytes += pcm.count
                }
            }
        }
        expect(sawEvent, "slow subscriber still receives the event")
        expect(audioBytes < total, "audio was dropped for the slow subscriber — got \(audioBytes) of \(total)")
        expectEqual(b.subscriberCount, 1, "slow subscriber is kept")
    }
}

func liveTapTests() {
    suite("LiveTap") {
        let path = NSTemporaryDirectory() + "hlt-\(getpid()).sock"
        let b = AudioBroadcaster(socketPath: path)
        try b.start()
        defer { b.stop() }
        let tap = LiveTap(track: .you, broadcaster: b)

        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                   channels: 1, interleaved: false)!
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
        buf.frameLength = 4800
        for i in 0..<4800 { buf.floatChannelData![0][i] = sinf(Float(i) * 0.0575) * 0.5 }

        tap.feed(buf)          // no subscriber: nothing to do, must not crash

        let c = try UnixSocket.connect(path: path)
        defer { close(c) }
        _ = try readLiveItems(c, count: 1)               // idle state event
        for _ in 0..<3 { tap.feed(buf) }
        let items = try readLiveItems(c, count: 2)
        expect(items.count >= 2, "converted audio reaches the subscriber — got \(items.count)")
        if case .audio(let track, let pcm) = items.first {
            expectEqual(track, .you)
            expect(pcm.count > 1000, "0.1 s at 16 kHz s16 ≈ 3200 bytes — got \(pcm.count)")
        } else {
            expect(false, "first item is audio")
        }
    }

    suite("LiveTap flush") {
        let path = NSTemporaryDirectory() + "hltf-\(getpid()).sock"
        let b = AudioBroadcaster(socketPath: path)
        try b.start()
        defer { b.stop() }
        let tap = LiveTap(track: .others, broadcaster: b)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                   channels: 1, interleaved: false)!
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
        buf.frameLength = 4800
        for i in 0..<4800 { buf.floatChannelData![0][i] = sinf(Float(i) * 0.0575) * 0.5 }

        let c = try UnixSocket.connect(path: path)
        defer { close(c) }
        _ = try readLiveItems(c, count: 1)               // idle state event
        for _ in 0..<20 { tap.feed(buf) }
        tap.flush()
        let stopped = LiveEvent.stopped(folder: "/r/x")
        b.publish(event: stopped)
        // Read everything that arrives; the event must come after all audio.
        let items = try readLiveItems(c, count: 1000, timeout: 0.5)
        let audio = items.filter { if case .audio = $0 { return true }; return false }
        expect(audio.count >= 15, "flushed audio reaches the subscriber — got \(audio.count)")
        expectEqual(items.last, .event(stopped), "stopped is the last item, after all audio")
        expectEqual(items.filter { $0 == .event(stopped) }.count, 1, "stopped sent once")
    }
}
