# Live Audio Stream Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Stream the audio being recorded, live, as framed PCM s16le 16 kHz mono per track over a new Unix socket `audio.sock`, plus `started`/`stopped` events, without changing recording, `stop`, summaries or the CLI.

**Architecture:** Each capture (mic tap, system IOProc) hands its buffer to a `LiveTap`. When the `AudioBroadcaster` has a subscriber, the tap copies the buffer, converts it on its own serial queue with `PCM16Converter`, and publishes a frame. The broadcaster runs its own accept thread on `audio.sock` and gives every subscriber a bounded `FrameQueue` drained by a writer thread, so capture threads never block on a socket. `RecordingSession` publishes `started` after capture starts and `stopped` before post-processing.

**Tech Stack:** Swift 6 (SwiftPM, Command Line Tools only), AVFoundation `AVAudioConverter`, POSIX Unix sockets, dependency-free test runner `swift run HearingAidTests`.

**Spec:** `docs/superpowers/specs/2026-12-08-live-audio-stream-design.md`

**Execution notes:** plan code has not been compiled. Fix compile errors freely. When a test fails, check the expectation before changing the implementation. Never run `start`/`stop`/`install` while `hearingaid status` says `recording`.

**Branch:** before Task 1, run `git checkout -b live-audio-stream` (the repo is on `master`).

---

## File structure

| File | Responsibility |
| --- | --- |
| Create `Sources/HearingAidCore/LiveFrame.swift` | `LiveTrack`, `LiveEvent`, frame encoding, streaming `LiveFrameDecoder` |
| Create `Sources/HearingAidCore/FrameQueue.swift` | Bounded per-subscriber queue: drops oldest audio, never events |
| Create `Sources/HearingAidCore/PCM16Converter.swift` | Any PCM buffer → 16 kHz mono s16le `Data`, converter rebuilt on format change |
| Create `Sources/HearingAidCore/UnixSocket.swift` | `listen(path:)` / `connect(path:)` helpers shared by both servers |
| Create `Sources/HearingAidCore/AudioBroadcaster.swift` | `audio.sock` server, subscribers, writer threads, current-state replay |
| Create `Sources/HearingAidCore/LiveTap.swift` | Copy on capture thread → convert on serial queue → publish |
| Modify `Sources/HearingAidCore/ControlServer.swift` | Use `UnixSocket.listen` (removes duplicated bind code) |
| Modify `Sources/HearingAidCore/Paths.swift` | `audioSocketPath` |
| Modify `Sources/HearingAidCore/MicCapture.swift` | Optional `LiveTap`, fed from the tap closure |
| Modify `Sources/HearingAidCore/SystemCapture.swift` | Optional `LiveTap`, fed from the IOProc |
| Modify `Sources/HearingAidCore/RecordingSession.swift` | Optional broadcaster; taps; `started`/`stopped` events |
| Modify `Sources/hearingaid/HearingAid.swift` | Daemon starts broadcaster, passes it to sessions |
| Create `Sources/HearingAidTests/LiveFrameTests.swift`, `FrameQueueTests.swift`, `PCM16ConverterTests.swift`, `AudioBroadcasterTests.swift` | Tests |
| Modify `Sources/HearingAidTests/main.swift` | Register suites |
| Create `scripts/live-probe.py` | Manual end-to-end probe: per-track seconds + RMS |
| Modify `README.md` | Document `audio.sock` |

---

### Task 1: Frame format and decoder

**Files:**
- Create: `Sources/HearingAidCore/LiveFrame.swift`
- Test: `Sources/HearingAidTests/LiveFrameTests.swift`, `Sources/HearingAidTests/main.swift`

- [ ] **Step 1: Write the failing test**

`Sources/HearingAidTests/LiveFrameTests.swift`:

```swift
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
        expect(started.startedAt?.hasPrefix("2027-01-15T") == true,
               "startedAt is ISO-8601 — got \(started.startedAt ?? "nil")")
        expect(started.startedAt?.contains(".") == true, "fractional seconds present")

        expectEqual(LiveTrack(tag: "room"), .room)
        expectEqual(LiveTrack(tag: "nope"), nil)
    }
}
```

Add `liveFrameTests()` to `Sources/HearingAidTests/main.swift`, just before `finishTests()`.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift run HearingAidTests`
Expected: build error `cannot find 'LiveFrame' in scope`.

- [ ] **Step 3: Implement**

`Sources/HearingAidCore/LiveFrame.swift`:

```swift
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
        encoder.outputFormatting = [.sortedKeys]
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
```

`.sortedKeys` makes `{"event":"state","recording":false}` deterministic ("event" < "recording").

- [ ] **Step 4: Run tests**

Run: `swift run HearingAidTests`
Expected: summary line `N/N checks passed`, exit 0.

- [ ] **Step 5: Commit**

```bash
git add Sources/HearingAidCore/LiveFrame.swift Sources/HearingAidTests/LiveFrameTests.swift Sources/HearingAidTests/main.swift
git commit -m "feat: live audio frame format and decoder"
```

---

### Task 2: Bounded frame queue

**Files:**
- Create: `Sources/HearingAidCore/FrameQueue.swift`
- Test: `Sources/HearingAidTests/FrameQueueTests.swift`, `main.swift`

- [ ] **Step 1: Write the failing test**

```swift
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
```

Register `frameQueueTests()` in `main.swift`.

- [ ] **Step 2: Run** `swift run HearingAidTests`. Expected: build error `cannot find 'FrameQueue'`.

- [ ] **Step 3: Implement** `Sources/HearingAidCore/FrameQueue.swift`:

```swift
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
```

Note: the test reads `q.dropped` *before* `popAll()`; `popAll()` resets it, so the writer thread can log "dropped N" per batch.

- [ ] **Step 4: Run** `swift run HearingAidTests`. Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/HearingAidCore/FrameQueue.swift Sources/HearingAidTests/FrameQueueTests.swift Sources/HearingAidTests/main.swift
git commit -m "feat: bounded frame queue for live subscribers"
```

---

### Task 3: PCM16 converter

**Files:**
- Create: `Sources/HearingAidCore/PCM16Converter.swift`
- Test: `Sources/HearingAidTests/PCM16ConverterTests.swift`, `main.swift`

- [ ] **Step 1: Write the failing test**

```swift
import AVFoundation
import Foundation
import HearingAidCore

/// Sine in the requested layout. Interleaved float32 is what the system tap
/// delivers; non-interleaved is what AVAudioEngine's input tap delivers.
private func sine(rate: Double, channels: AVAudioChannelCount, interleaved: Bool,
                  seconds: Double) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                               channels: channels, interleaved: interleaved)!
    let frames = AVAudioFrameCount(rate * seconds)
    let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buf.frameLength = frames
    let abl = UnsafeMutableAudioBufferListPointer(buf.mutableAudioBufferList)
    for b in abl {
        let p = b.mData!.assumingMemoryBound(to: Float.self)
        let n = Int(b.mDataByteSize) / MemoryLayout<Float>.size
        let stride = interleaved ? Int(channels) : 1
        for i in 0..<n { p[i] = sinf(Float(i / stride) * 2 * .pi * 440 / Float(rate)) * 0.5 }
    }
    return buf
}

private func stats(_ data: Data) -> (samples: Int, peak: Int) {
    data.withUnsafeBytes { raw in
        let s = raw.bindMemory(to: Int16.self)
        return (s.count, Int(s.map { abs(Int($0)) }.max() ?? 0))
    }
}

func pcm16ConverterTests() {
    suite("PCM16Converter") {
        // 1 s of 48 kHz interleaved stereo in 10 buffers → ~16000 mono samples.
        let c = PCM16Converter()
        var out = Data()
        for _ in 0..<10 {
            out.append(c.convert(sine(rate: 48000, channels: 2, interleaved: true, seconds: 0.1)) ?? Data())
        }
        let s = stats(out)
        expect(abs(s.samples - 16000) <= 400, "48k stereo → 16k mono sample count — got \(s.samples)")
        expect(s.peak > 1000, "signal survives conversion — peak \(s.peak)")

        // Format change mid-stream (HFP flip): 24 kHz non-interleaved mono.
        var out2 = Data()
        for _ in 0..<10 {
            out2.append(c.convert(sine(rate: 24000, channels: 1, interleaved: false, seconds: 0.1)) ?? Data())
        }
        let s2 = stats(out2)
        expect(abs(s2.samples - 16000) <= 400, "24k mono → 16k sample count — got \(s2.samples)")
        expect(s2.peak > 1000, "signal survives format change — peak \(s2.peak)")
    }
}
```

Register `pcm16ConverterTests()` in `main.swift`.

- [ ] **Step 2: Run** `swift run HearingAidTests`. Expected: build error `cannot find 'PCM16Converter'`.

- [ ] **Step 3: Implement** `Sources/HearingAidCore/PCM16Converter.swift`:

```swift
// @preconcurrency: see RateAdaptingWriter — convert()'s input block is typed
// @Sendable but runs synchronously.
@preconcurrency import AVFoundation
import Foundation

/// Converts capture buffers of any PCM format to 16 kHz mono s16le bytes, the
/// format WhisperLiveKit's `--pcm-input` expects. Keeps one converter across
/// calls (resampler state keeps the output continuous) and rebuilds it when
/// the incoming format changes. Not thread-safe: use from one serial queue.
public final class PCM16Converter {
    public static let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                                   channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var input: AVAudioFormat?

    public init() {}

    /// Returns nil when the buffer can't be converted or produced no frames
    /// (the resampler may hold back its first few frames).
    public func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
        if converter == nil || input != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: Self.outputFormat)
            converter?.downmix = true
            input = buffer.format
        }
        guard let converter, buffer.frameLength > 0 else { return nil }
        let ratio = Self.outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity)
        else { return nil }
        nonisolated(unsafe) var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buffer
        }
        guard err == nil, out.frameLength > 0, let ch = out.int16ChannelData else { return nil }
        return Data(bytes: ch[0], count: Int(out.frameLength) * MemoryLayout<Int16>.size)
    }
}
```

- [ ] **Step 4: Run** `swift run HearingAidTests`. Expected: all pass. If the stereo sample count misses by more than 400, print `s.samples` and check that `downmix` produced mono (`out.format.channelCount == 1`) before loosening anything.

- [ ] **Step 5: Commit**

```bash
git add Sources/HearingAidCore/PCM16Converter.swift Sources/HearingAidTests/PCM16ConverterTests.swift Sources/HearingAidTests/main.swift
git commit -m "feat: convert capture buffers to 16 kHz mono s16le"
```

---

### Task 4: Unix socket helpers, ControlServer uses them

**Files:**
- Create: `Sources/HearingAidCore/UnixSocket.swift`
- Modify: `Sources/HearingAidCore/ControlServer.swift:13-32`
- Modify: `Sources/HearingAidCore/Paths.swift`

- [ ] **Step 1: Implement** `Sources/HearingAidCore/UnixSocket.swift`:

```swift
import Foundation

public enum UnixSocket {
    private static func address(_ path: String) -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathSize = MemoryLayout.size(ofValue: addr.sun_path)
        _ = withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            path.withCString { cstr in
                strncpy(UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self),
                        cstr, pathSize - 1)
            }
        }
        return addr
    }

    private static func posixError() -> POSIXError { POSIXError(.init(rawValue: errno) ?? .EIO) }

    /// Unlinks any stale socket file, binds and listens. Returns the listening fd.
    public static func listen(path: String, backlog: Int32 = 4) throws -> Int32 {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posixError() }
        var addr = address(path)
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        guard bound == 0 else { let e = posixError(); close(fd); throw e }
        guard Darwin.listen(fd, backlog) == 0 else { let e = posixError(); close(fd); throw e }
        return fd
    }

    /// Connects to a listening socket. Returns the connected fd.
    public static func connect(path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posixError() }
        var addr = address(path)
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, len) }
        }
        guard ok == 0 else { let e = posixError(); close(fd); throw e }
        return fd
    }

    /// A write to a closed peer returns EPIPE instead of killing the process.
    public static func disableSigpipe(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Writes all of `data`, retrying partial writes. False on error.
    public static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard var p = raw.baseAddress else { return true }
            var left = raw.count
            while left > 0 {
                let n = write(fd, p, left)
                if n < 0 { if errno == EINTR { continue }; return false }
                left -= n; p += n
            }
            return true
        }
    }
}
```

- [ ] **Step 2: Replace the bind code in ControlServer.** In `Sources/HearingAidCore/ControlServer.swift`, replace the body of `run()` from `unlink(socketPath)` through the `listen` guard with:

```swift
    public func run() throws {
        fd = try UnixSocket.listen(path: socketPath)

        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { continue }
            handleClient(client)
        }
    }
```

- [ ] **Step 3: Add the path.** In `Sources/HearingAidCore/Paths.swift` add below `socketPath`:

```swift
    public static var audioSocketPath: String { supportDir.appendingPathComponent("audio.sock").path }
```

- [ ] **Step 4: Run** `swift run HearingAidTests`. Expected: all pass (existing ControlServer behaviour is unchanged; nothing tests the socket directly yet).

- [ ] **Step 5: Commit**

```bash
git add Sources/HearingAidCore/UnixSocket.swift Sources/HearingAidCore/ControlServer.swift Sources/HearingAidCore/Paths.swift
git commit -m "refactor: shared Unix socket helpers; audio socket path"
```

---

### Task 5: AudioBroadcaster

**Files:**
- Create: `Sources/HearingAidCore/AudioBroadcaster.swift`
- Test: `Sources/HearingAidTests/AudioBroadcasterTests.swift`, `main.swift`

- [ ] **Step 1: Write the failing test**

```swift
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
}
```

Register `audioBroadcasterTests()` in `main.swift`.

- [ ] **Step 2: Run** `swift run HearingAidTests`. Expected: build error `cannot find 'AudioBroadcaster'`.

- [ ] **Step 3: Implement** `Sources/HearingAidCore/AudioBroadcaster.swift`:

```swift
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
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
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
```

- [ ] **Step 4: Run** `swift run HearingAidTests`. Expected: all pass. If "closed subscriber removed" fails, the first write after the peer closed can succeed into the kernel buffer; the loop of 20 publishes with sleeps is there to surface EPIPE. Increase iterations only after confirming `writeAll` returns false on EPIPE.

- [ ] **Step 5: Commit**

```bash
git add Sources/HearingAidCore/AudioBroadcaster.swift Sources/HearingAidTests/AudioBroadcasterTests.swift Sources/HearingAidTests/main.swift
git commit -m "feat: audio.sock broadcaster with bounded per-subscriber queues"
```

---

### Task 6: LiveTap

**Files:**
- Create: `Sources/HearingAidCore/LiveTap.swift`
- Test: append to `Sources/HearingAidTests/AudioBroadcasterTests.swift`, `main.swift`

- [ ] **Step 1: Write the failing test.** Append to `AudioBroadcasterTests.swift`:

```swift
import AVFoundation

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
}
```

Register `liveTapTests()` in `main.swift`.

- [ ] **Step 2: Run** `swift run HearingAidTests`. Expected: build error `cannot find 'LiveTap'`.

- [ ] **Step 3: Implement** `Sources/HearingAidCore/LiveTap.swift`:

```swift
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
```

- [ ] **Step 4: Run** `swift run HearingAidTests`. Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/HearingAidCore/LiveTap.swift Sources/HearingAidTests/AudioBroadcasterTests.swift Sources/HearingAidTests/main.swift
git commit -m "feat: LiveTap converts and publishes capture buffers"
```

---

### Task 7: Wire taps into captures and the session

**Files:**
- Modify: `Sources/HearingAidCore/MicCapture.swift`
- Modify: `Sources/HearingAidCore/SystemCapture.swift`
- Modify: `Sources/HearingAidCore/RecordingSession.swift`

- [ ] **Step 1: MicCapture.** Add a stored property and init parameter, and feed from the tap:

```swift
    private let liveTap: LiveTap?

    public init(url: URL, liveTap: LiveTap? = nil) { self.url = url; self.liveTap = liveTap }
```

(replacing `public init(url: URL) { self.url = url }`), and in `attachTapAndStart()` replace the tap closure body:

```swift
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buf, _ in
            try? self?.writer?.write(buf)
            self?.liveTap?.feed(buf)
        }
```

- [ ] **Step 2: SystemCapture.** Add:

```swift
    private let liveTap: LiveTap?

    public init(url: URL, liveTap: LiveTap? = nil) { self.url = url; self.liveTap = liveTap }
```

(replacing `public init(url: URL) { self.url = url }`). In `start()`, just before `status = AudioDeviceCreateIOProcIDWithBlock(...)`, add `let liveTap = self.liveTap`, and in the IOProc block replace `try? writer.write(buf)` with:

```swift
            try? writer.write(buf)
            liveTap?.feed(buf)
```

`buf` is already built from `liveFormat`, the device's actual current rate, so HFP flips convert correctly.

- [ ] **Step 3: RecordingSession.** Add a stored `private let broadcaster: AudioBroadcaster?`, an init parameter `broadcaster: AudioBroadcaster? = nil` (assign it in init), and a stored `private let layout: RecordingFolder.Layout` (assign the existing local `layout` to it). Then replace `start()` and `finish()`:

```swift
    public func start() throws {
        let micTap = broadcaster.flatMap { b in LiveTrack(tag: layout.tags[0]).map { LiveTap(track: $0, broadcaster: b) } }
        let sysTap = broadcaster.map { LiveTap(track: .others, broadcaster: $0) }
        let mic = MicCapture(url: micWav, liveTap: micTap)
        let sys = sysWav.map { SystemCapture(url: $0, liveTap: sysTap) }
        try sys?.start()     // start tap first (slower to spin up)
        try mic.start()
        self.mic = mic; self.sys = sys
        isRecording = true
        broadcaster?.publish(event: .started(folder: folder.path, micOnly: micOnly, startedAt: startedAt))
    }

    /// Stops capture, runs the transcription pipeline, returns the recording folder.
    /// `stopped` goes out as soon as capture ends — live subscribers must not
    /// wait for whisper.
    public func finish() async throws -> URL {
        mic?.stop(); sys?.stop()
        isRecording = false
        broadcaster?.publish(event: .stopped(folder: folder.path))
        try await PostProcessor(config: config).process(folder: folder, startedAt: startedAt)
        return folder
    }
```

`startedAt` is the session's `now`, set just before capture starts; it is the wall-clock anchor teleprompter uses to place lines.

- [ ] **Step 4: Build and run tests.** Run: `swift build && swift run HearingAidTests`. Expected: builds without warnings about `Sendable` in the changed files; all checks pass (existing `RecordingSessionTests` use the default `broadcaster: nil`).

- [ ] **Step 5: Commit**

```bash
git add Sources/HearingAidCore/MicCapture.swift Sources/HearingAidCore/SystemCapture.swift Sources/HearingAidCore/RecordingSession.swift
git commit -m "feat: feed live taps from mic and system capture"
```

---

### Task 8: Daemon starts the broadcaster

**Files:**
- Modify: `Sources/hearingaid/HearingAid.swift:16-31,48`

- [ ] **Step 1: Implement.** Replace `Daemon.run()`:

```swift
struct Daemon: ParsableCommand {
    func run() throws {
        let config = Config.load()
        // The live stream is best-effort: if audio.sock can't be served,
        // recording and transcription still work.
        let broadcaster = AudioBroadcaster(socketPath: Paths.audioSocketPath)
        do { try broadcaster.start() } catch {
            FileHandle.standardError.write(Data("live audio disabled: \(error)\n".utf8))
        }
        let state = DaemonState(config: config, broadcaster: broadcaster)
        let server = ControlServer(socketPath: Paths.socketPath) { cmd in state.handle(cmd) }
        try server.run()   // blocks forever (launchd keeps it alive)
    }
}
```

In `DaemonState` add `private let broadcaster: AudioBroadcaster?`, change the init to `init(config: Config, broadcaster: AudioBroadcaster? = nil) { self.config = config; self.broadcaster = broadcaster }`, and change the session creation to:

```swift
                let s = try RecordingSession(config: config, now: Date(), micOnly: micOnly,
                                             broadcaster: broadcaster)
```

- [ ] **Step 2: Build.** Run: `swift build`. Expected: success.

- [ ] **Step 3: Commit**

```bash
git add Sources/hearingaid/HearingAid.swift
git commit -m "feat: daemon serves live audio on audio.sock"
```

---

### Task 9: Live probe and end-to-end check

**Files:**
- Create: `scripts/live-probe.py`

- [ ] **Step 1: Write the probe** (stdlib only):

```python
#!/usr/bin/env python3
"""Subscribe to hearingaid's audio.sock and print per-track seconds and RMS.

Usage: scripts/live-probe.py [seconds]   (default 15)
"""
import json, math, os, socket, struct, sys, time
from array import array

PATH = os.path.expanduser("~/Library/Application Support/hearingaid/audio.sock")
NAMES = {0: "you", 1: "others", 2: "room"}
secs = float(sys.argv[1]) if len(sys.argv) > 1 else 15.0

s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(PATH)
buf, stats, end = b"", {}, time.time() + secs
while time.time() < end:
    s.settimeout(max(0.1, end - time.time()))
    try:
        chunk = s.recv(65536)
    except socket.timeout:
        break
    if not chunk:
        break
    buf += chunk
    while len(buf) >= 5:
        track, n = struct.unpack(">BI", buf[:5])
        if len(buf) < 5 + n:
            break
        payload, buf = buf[5:5 + n], buf[5 + n:]
        if track == 255:
            print("event", json.loads(payload))
            continue
        a = array("h"); a.frombytes(payload)
        st = stats.setdefault(NAMES.get(track, track), [0, 0.0])
        st[0] += len(a); st[1] += sum(x * x for x in a)
for name, (n, sq) in stats.items():
    rms = math.sqrt(sq / n) if n else 0
    print(f"{name}: {n / 16000:.1f}s  rms={rms:.0f}  {'SILENT' if rms < 30 else 'ok'}")
```

`chmod +x scripts/live-probe.py`.

- [ ] **Step 1b: Make sure no real recording is running.** Run `hearingaid status` (or `dist/hearingaid.app/Contents/MacOS/hearingaid status`). If it says `recording`, a real call may be in progress: **stop and ask the user**. Reinstalling restarts the daemon and would cut that recording short.

- [ ] **Step 2: Rebuild and reinstall the daemon.**

```bash
scripts/make-app.sh
dist/hearingaid.app/Contents/MacOS/hearingaid install
```

The bundle is signed ad hoc, so macOS may treat the rebuild as a new app and silently revoke the system-audio grant.

- [ ] **Step 3: Probe while recording.** Play audio (e.g. a video) and speak, then:

```bash
dist/hearingaid.app/Contents/MacOS/hearingaid start
scripts/live-probe.py 15
dist/hearingaid.app/Contents/MacOS/hearingaid stop
```

Expected: `event {'event': 'started', ...}`, then `you: ~15s rms=… ok` and `others: ~15s rms=… ok`. If `others` is `SILENT`, re-grant hearingaid in System Settings → Privacy & Security → Screen & System Audio Recording and retry. Also confirm `stop` still writes `transcript.md` in the folder named in the event.

- [ ] **Step 4: Probe idle and stop events.** Run `scripts/live-probe.py 60` in one terminal; in another, `start`, wait 10 s, `stop`. Expected in the probe: `state recording False`, then `started`, then `stopped` printed **before** the `stop` command returns (whisper is still running).

- [ ] **Step 5: Commit**

```bash
git add scripts/live-probe.py
git commit -m "chore: live-probe script for audio.sock"
```

---

### Task 10: README

**Files:**
- Modify: `README.md`

- [ ] **Step 1: Document.** Add a section after "### Summaries":

```markdown
### Live audio stream

While the daemon runs it also serves `~/Library/Application Support/hearingaid/audio.sock`,
a read-only stream of the audio being recorded, for live tools such as
teleprompter. Frames are `track:UInt8 length:UInt32(BE) payload`: tracks
0/1/2 (`you`/`others`/`room`) carry PCM s16le 16 kHz mono, and track 255 carries
JSON events — `state` (idle on connect), `started` (folder, micOnly, startedAt)
and `stopped`, sent when capture ends, before transcription. A slow subscriber
loses its oldest audio rather than slowing capture. Nothing is converted while
no one is subscribed. `scripts/live-probe.py` prints what is arriving.
```

Add to the "Notable pieces" list: `` - `AudioBroadcaster` / `LiveTap` — the live stream on `audio.sock` ``.

- [ ] **Step 2: Commit**

```bash
git add README.md
git commit -m "docs: document the live audio stream"
```
