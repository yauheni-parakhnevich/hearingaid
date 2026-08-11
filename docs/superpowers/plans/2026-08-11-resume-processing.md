# Resume Processing Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add `hearingaid process` — run the post-capture pipeline against recording folders already on disk, so a recording whose transcription died partway through can be recovered.

**Architecture:** The pipeline that today lives inside `RecordingSession.finish()` moves wholesale into a new `PostProcessor` unit that knows nothing about capture. A new `RecordingFolder` unit owns folder naming in both directions plus the "is this folder incomplete" predicate. The CLI `process` subcommand runs `PostProcessor` in the foreground, and asks the daemon over the control socket which folder (if any) is being recorded into right now so it can skip it.

**Tech Stack:** Swift 6, SwiftPM, swift-argument-parser, AVFoundation, whisper.cpp via subprocess. Tests are a dependency-free executable target — **`swift run HearingAidTests`**, never `swift test` (Command Line Tools ships no XCTest).

**Spec:** `docs/superpowers/specs/2026-08-11-resume-processing-design.md`

---

## File Structure

| File | Responsibility | Status |
|---|---|---|
| `Sources/HearingAidCore/RecordingFolder.swift` | Folder name ↔ date, header stamp, incomplete-folder detection and scanning | Create |
| `Sources/HearingAidCore/PostProcessor.swift` | The whole post-capture pipeline against an existing folder | Create |
| `Sources/HearingAidCore/RecordingSession.swift` | Capture lifecycle only; delegates post-capture work | Modify |
| `Sources/HearingAidCore/ControlProtocol.swift` | `Reply` gains an optional `folder` | Modify |
| `Sources/hearingaid/HearingAid.swift` | `process` subcommand; daemon reports its active folder | Modify |
| `Sources/HearingAidTests/Fixtures.swift` | Temp-dir and wav-writing helpers shared by suites | Create |
| `Sources/HearingAidTests/RecordingFolderTests.swift` | `RecordingFolder` suite | Create |
| `Sources/HearingAidTests/PostProcessorTests.swift` | `PostProcessor` pure-function suites | Create |
| `Sources/HearingAidTests/ControlProtocolTests.swift` | `Reply.folder` wire coverage | Modify |
| `Sources/HearingAidTests/main.swift` | Suite registry | Modify |

---

### Task 1: Test fixtures

Both new suites need temp directories and synthetic wav files. Build the helpers first so later tasks have them.

**Files:**
- Create: `Sources/HearingAidTests/Fixtures.swift`

- [ ] **Step 1: Write the helpers**

```swift
import AVFoundation
import Foundation

// Shared fixture helpers for suites that need real files on disk.

/// A fresh empty directory under the system temp dir. Caller removes it.
func makeTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("hearingaid-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Creates a non-empty placeholder file. Enough for existence checks; not valid audio.
func touch(_ url: URL) throws {
    try Data("x".utf8).write(to: url)
}

/// Creates `name` under `base` containing an empty placeholder for each entry in `files`.
@discardableResult
func makeFolder(in base: URL, named name: String, files: [String]) throws -> URL {
    let dir = base.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for f in files { try touch(dir.appendingPathComponent(f)) }
    return dir
}

/// Writes `seconds` of silence as a mono Int16 wav — a real file AVAudioFile can
/// open, for tests that need a readable duration.
func writeSilentWav(_ url: URL, seconds: Double, sampleRate: Double = 16000) throws {
    let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate,
                            channels: 1, interleaved: true)!
    let file = try AVAudioFile(forWriting: url, settings: fmt.settings,
                               commonFormat: .pcmFormatInt16, interleaved: true)
    let frames = AVAudioFrameCount(seconds * sampleRate)
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
    buf.frameLength = frames   // zero-filled == silence
    try file.write(from: buf)
}
```

- [ ] **Step 2: Verify it compiles**

Run: `swift run HearingAidTests`
Expected: builds and the existing suites still report `N/N checks passed`. (Unused-helper warnings are fine — later tasks consume them.)

- [ ] **Step 3: Commit**

```bash
git add Sources/HearingAidTests/Fixtures.swift
git commit -m "test: add temp-dir and wav fixture helpers"
```

---

### Task 2: `RecordingFolder` — naming and incompleteness

**Files:**
- Create: `Sources/HearingAidCore/RecordingFolder.swift`
- Create: `Sources/HearingAidTests/RecordingFolderTests.swift`
- Modify: `Sources/HearingAidTests/main.swift`

- [ ] **Step 1: Write the failing test**

Create `Sources/HearingAidTests/RecordingFolderTests.swift`:

```swift
import Foundation
import HearingAidCore

func recordingFolderTests() {
    suite("RecordingFolder name/date round-trip") {
        // Whole seconds only — the name has one-second resolution.
        let when = Date(timeIntervalSince1970: 1_770_000_000)
        let name = RecordingFolder.name(when)
        expect(name.range(of: "^\\d{4}-\\d{2}-\\d{2}_\\d{2}-\\d{2}-\\d{2}$",
                          options: .regularExpression) != nil, "name shape, got \(name)")
        expectEqual(RecordingFolder.date(fromName: name), when)
    }

    suite("RecordingFolder rejects bad names") {
        expect(RecordingFolder.date(fromName: "") == nil, "empty")
        expect(RecordingFolder.date(fromName: "not-a-date") == nil, "garbage")
        expect(RecordingFolder.date(fromName: "2026-08-06_11-03-52-extra") == nil, "trailing junk")
        expect(RecordingFolder.date(fromName: "2026-8-6_11-3-52") == nil, "unpadded")
    }

    suite("RecordingFolder.startedAt falls back to creation date") {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }

        let named = try makeFolder(in: base, named: "2026-08-06_11-03-52", files: [])
        expectEqual(RecordingFolder.startedAt(of: named),
                    RecordingFolder.date(fromName: "2026-08-06_11-03-52")!)

        let unnamed = try makeFolder(in: base, named: "scratch", files: [])
        let created = try FileManager.default
            .attributesOfItem(atPath: unnamed.path)[.creationDate] as! Date
        expect(abs(RecordingFolder.startedAt(of: unnamed).timeIntervalSince(created)) < 1,
               "unparseable name falls back to folder creation date")
    }

    suite("RecordingFolder.isIncomplete") {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }

        let raws = try makeFolder(in: base, named: "a", files: ["you.raw.wav", "others.raw.wav"])
        expect(RecordingFolder.isIncomplete(raws), "raw wavs and no transcript")

        let done = try makeFolder(in: base, named: "b",
                                  files: ["you.m4a", "others.m4a", "transcript.md"])
        expect(!RecordingFolder.isIncomplete(done), "transcript present")

        let strays = try makeFolder(in: base, named: "c", files: ["you.16k.wav"])
        expect(!RecordingFolder.isIncomplete(strays), "only intermediates — nothing recoverable")

        let archived = try makeFolder(in: base, named: "d", files: ["others.m4a"])
        expect(RecordingFolder.isIncomplete(archived), "m4a and no transcript")

        let empty = try makeFolder(in: base, named: "e", files: [])
        expect(!RecordingFolder.isIncomplete(empty), "empty folder")
    }

    suite("RecordingFolder.scanIncomplete") {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }

        try makeFolder(in: base, named: "2026-08-10_14-33-27",
                       files: ["you.raw.wav", "others.raw.wav", "you.16k.wav"])
        try makeFolder(in: base, named: "2026-08-06_11-03-52",
                       files: ["you.raw.wav", "others.raw.wav", "others.16k.wav"])
        try makeFolder(in: base, named: "2026-08-05_11-24-41",
                       files: ["you.m4a", "others.m4a", "transcript.md"])
        try touch(base.appendingPathComponent("loose.txt"))

        let found = try RecordingFolder.scanIncomplete(baseDir: base).map(\.lastPathComponent)
        expectEqual(found, ["2026-08-06_11-03-52", "2026-08-10_14-33-27"])
    }
}
```

Register it in `Sources/HearingAidTests/main.swift` — add this line directly above `finishTests()`:

```swift
recordingFolderTests()
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift run HearingAidTests`
Expected: compile error — `cannot find 'RecordingFolder' in scope`.

- [ ] **Step 3: Write the implementation**

Create `Sources/HearingAidCore/RecordingFolder.swift`:

```swift
import Foundation

/// Naming and on-disk state of a recording folder. Split out from
/// `RecordingSession` because `process` needs the inverse mapping (name → date)
/// and the completeness checks without touching capture.
public enum RecordingFolder {
    /// The two tracks every recording holds, in transcript order.
    public static let tags = ["you", "others"]

    private static var stampFormatter: DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f
    }

    public static func name(_ date: Date) -> String {
        stampFormatter.string(from: date)
    }

    /// Inverse of `name(_:)`. The regex guard is load-bearing: `DateFormatter`
    /// happily ignores trailing characters, so "2026-08-06_11-03-52-extra"
    /// would otherwise parse.
    public static func date(fromName name: String) -> Date? {
        guard name.range(of: "^\\d{4}-\\d{2}-\\d{2}_\\d{2}-\\d{2}-\\d{2}$",
                         options: .regularExpression) != nil else { return nil }
        return stampFormatter.date(from: name)
    }

    public static func headerStamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    /// When the recording started, per its folder name; falls back to the
    /// folder's creation date for a folder the user renamed.
    public static func startedAt(of folder: URL) -> Date {
        if let d = date(fromName: folder.lastPathComponent) { return d }
        let attrs = try? FileManager.default.attributesOfItem(atPath: folder.path)
        return (attrs?[.creationDate] as? Date) ?? Date()
    }

    /// True if any track still has audio worth transcribing. Intermediate
    /// `.16k.wav` files don't count — they're derived, and a folder holding
    /// only those has nothing to recover.
    public static func hasAudio(_ folder: URL) -> Bool {
        let fm = FileManager.default
        return tags.contains { tag in
            fm.fileExists(atPath: folder.appendingPathComponent("\(tag).raw.wav").path)
                || fm.fileExists(atPath: folder.appendingPathComponent("\(tag).m4a").path)
        }
    }

    /// A folder that holds audio but never produced a transcript.
    public static func isIncomplete(_ folder: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue
        else { return false }
        guard !fm.fileExists(atPath: folder.appendingPathComponent("transcript.md").path)
        else { return false }
        return hasAudio(folder)
    }

    /// Every incomplete recording under `baseDir`, oldest name first.
    public static func scanIncomplete(baseDir: URL) throws -> [URL] {
        let entries = try FileManager.default.contentsOfDirectory(
            at: baseDir, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])
        return entries
            .filter { isIncomplete($0) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
```

- [ ] **Step 4: Point `RecordingSession` at it**

In `Sources/HearingAidCore/RecordingSession.swift`, replace the body of `folderName` so naming has exactly one implementation:

```swift
    public static func folderName(_ date: Date) -> String {
        RecordingFolder.name(date)
    }
```

- [ ] **Step 5: Run tests to verify they pass**

Run: `swift run HearingAidTests`
Expected: PASS — check count goes up, `0` failures, and the existing `RecordingSession` suite still passes.

- [ ] **Step 6: Commit**

```bash
git add Sources/HearingAidCore/RecordingFolder.swift \
        Sources/HearingAidCore/RecordingSession.swift \
        Sources/HearingAidTests/RecordingFolderTests.swift \
        Sources/HearingAidTests/main.swift
git commit -m "feat: RecordingFolder — folder naming both directions, incomplete-folder scan"
```

---

### Task 3: `PostProcessor` pure parts — source resolution and 16k reuse

The two decisions that make resume idempotent, built and tested before the pipeline that uses them.

**Files:**
- Create: `Sources/HearingAidCore/PostProcessor.swift`
- Create: `Sources/HearingAidTests/PostProcessorTests.swift`
- Modify: `Sources/HearingAidTests/main.swift`

- [ ] **Step 1: Write the failing test**

Create `Sources/HearingAidTests/PostProcessorTests.swift`:

```swift
import Foundation
import HearingAidCore

func postProcessorTests() {
    suite("PostProcessor.resolveSource") {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }

        // The 2026-08-06 layout: both raws, plus a leftover 16k for others.
        let crashed = try makeFolder(in: base, named: "crashed",
                                     files: ["you.raw.wav", "others.raw.wav", "others.16k.wav"])
        expectEqual(PostProcessor.resolveSource(folder: crashed, tag: "you"),
                    .raw(crashed.appendingPathComponent("you.raw.wav")))
        expectEqual(PostProcessor.resolveSource(folder: crashed, tag: "others"),
                    .raw(crashed.appendingPathComponent("others.raw.wav")))

        // Crash after archiving: only the m4a survives.
        let archived = try makeFolder(in: base, named: "archived", files: ["you.m4a"])
        expectEqual(PostProcessor.resolveSource(folder: archived, tag: "you"),
                    .m4a(archived.appendingPathComponent("you.m4a")))
        expect(PostProcessor.resolveSource(folder: archived, tag: "others") == nil,
               "no audio for others")

        // Raw wins over m4a — it's the higher-fidelity source.
        let both = try makeFolder(in: base, named: "both", files: ["you.raw.wav", "you.m4a"])
        expectEqual(PostProcessor.resolveSource(folder: both, tag: "you"),
                    .raw(both.appendingPathComponent("you.raw.wav")))

        let empty = try makeFolder(in: base, named: "empty", files: [])
        expect(PostProcessor.resolveSource(folder: empty, tag: "you") == nil, "empty folder")
    }

    suite("PostProcessor.isUsable16k") {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = dir.appendingPathComponent("others.raw.wav")
        let complete = dir.appendingPathComponent("complete.16k.wav")
        let truncated = dir.appendingPathComponent("truncated.16k.wav")
        try writeSilentWav(source, seconds: 3, sampleRate: 48000)
        try writeSilentWav(complete, seconds: 3)
        try writeSilentWav(truncated, seconds: 1)

        expect(PostProcessor.isUsable16k(complete, matching: source),
               "same duration at a different rate is reusable")
        expect(!PostProcessor.isUsable16k(truncated, matching: source),
               "short 16k means a crash mid-downsample — regenerate")
        expect(!PostProcessor.isUsable16k(dir.appendingPathComponent("missing.wav"),
                                          matching: source),
               "absent 16k — regenerate")
    }

    suite("PostProcessor.duration") {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = dir.appendingPathComponent("two.wav")
        try writeSilentWav(wav, seconds: 2)
        let d = PostProcessor.duration(of: wav)
        expect(d != nil && abs(d! - 2) < 0.01, "2 s wav reads as 2 s, got \(String(describing: d))")
        expect(PostProcessor.duration(of: dir.appendingPathComponent("nope.wav")) == nil,
               "missing file has no duration")
    }
}
```

Register it in `Sources/HearingAidTests/main.swift` — add this line directly above `finishTests()`:

```swift
postProcessorTests()
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift run HearingAidTests`
Expected: compile error — `cannot find 'PostProcessor' in scope`.

- [ ] **Step 3: Write the implementation**

Create `Sources/HearingAidCore/PostProcessor.swift`:

```swift
import AVFoundation
import Foundation

public enum PostProcessorError: Error, CustomStringConvertible {
    case noAudio(String)

    public var description: String {
        switch self {
        case .noAudio(let tag): return "no audio for track \"\(tag)\""
        }
    }
}

/// Runs the post-capture pipeline against a recording folder: transcribe both
/// tracks, merge to markdown, write metadata, archive the raw audio. Knows
/// nothing about capture, so it serves both the end of a live session and the
/// `process` command recovering a folder whose earlier run died.
public struct PostProcessor {
    /// What a track is transcribed from. `.m4a` means an earlier run archived
    /// the audio and then died before writing the transcript.
    public enum Source: Equatable {
        case raw(URL)
        case m4a(URL)

        public var url: URL {
            switch self {
            case .raw(let u), .m4a(let u): return u
            }
        }
    }

    let config: Config
    let log: (String) -> Void

    public init(config: Config, log: @escaping (String) -> Void = { _ in }) {
        self.config = config
        self.log = log
    }

    /// Which file to transcribe for `tag`. Prefers the raw wav; falls back to
    /// the archived m4a; `nil` when the track has no audio at all.
    public static func resolveSource(folder: URL, tag: String) -> Source? {
        let fm = FileManager.default
        let raw = folder.appendingPathComponent("\(tag).raw.wav")
        if fm.fileExists(atPath: raw.path) { return .raw(raw) }
        let m4a = folder.appendingPathComponent("\(tag).m4a")
        if fm.fileExists(atPath: m4a.path) { return .m4a(m4a) }
        return nil
    }

    /// Duration in seconds, or `nil` if the file is missing or unreadable.
    /// Reads only the header — no sample data is loaded.
    public static func duration(of url: URL) -> Double? {
        guard let f = try? AVAudioFile(forReading: url) else { return nil }
        let rate = f.processingFormat.sampleRate
        guard rate > 0 else { return nil }
        return Double(f.length) / rate
    }

    /// Whether a 16 kHz file left behind by an earlier run can be reused.
    /// Only if it covers the whole source: a crash mid-downsample leaves a
    /// short file, and reusing that would silently truncate the transcript.
    /// Worth checking rather than always regenerating — `downsampleToWhisperWav`
    /// reads the entire source into one buffer, several GB for a long meeting.
    public static func isUsable16k(_ wav16: URL, matching source: URL) -> Bool {
        guard let have = duration(of: wav16), let want = duration(of: source) else { return false }
        return abs(have - want) <= 1.0
    }
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `swift run HearingAidTests`
Expected: PASS, `0` failures.

- [ ] **Step 5: Commit**

```bash
git add Sources/HearingAidCore/PostProcessor.swift \
        Sources/HearingAidTests/PostProcessorTests.swift \
        Sources/HearingAidTests/main.swift
git commit -m "feat: PostProcessor source resolution and 16k-reuse check"
```

---

### Task 4: `PostProcessor.process` and the `RecordingSession` refactor

Move the pipeline out of `RecordingSession`. No new tests — this code drives whisper and AVFoundation over multi-GB files, so it's covered by the manual verification in Task 7. The refactor is verified by the existing suites still passing plus a clean build.

**Files:**
- Modify: `Sources/HearingAidCore/PostProcessor.swift`
- Modify: `Sources/HearingAidCore/RecordingSession.swift`

- [ ] **Step 1: Add the pipeline to `PostProcessor`**

Append these methods inside the `PostProcessor` struct in `Sources/HearingAidCore/PostProcessor.swift`, after `isUsable16k`:

```swift
    /// Transcribes both tracks, writes `transcript.md` and `meta.json`, then
    /// archives raw audio to m4a. Safe to re-run: every step either reuses
    /// provably-complete intermediates or regenerates them.
    public func process(folder: URL, startedAt: Date) async throws {
        let transcriber = Transcriber(config: config)
        var sources: [String: Source] = [:]
        var segments: [String: [Segment]] = [:]

        for tag in RecordingFolder.tags {
            guard let source = PostProcessor.resolveSource(folder: folder, tag: tag) else {
                throw PostProcessorError.noAudio(tag)
            }
            sources[tag] = source
            segments[tag] = try transcribe(folder: folder, tag: tag,
                                           source: source, transcriber: transcriber)
        }

        let header = "Recording — " + RecordingFolder.headerStamp(startedAt)
        let md = TranscriptMerger.merge(you: segments["you"] ?? [],
                                        others: segments["others"] ?? [], header: header)
        try md.write(to: folder.appendingPathComponent("transcript.md"),
                     atomically: true, encoding: .utf8)
        log("wrote transcript.md")

        try writeMeta(folder: folder, startedAt: startedAt)

        // Only raw sources need archiving — an m4a source is already the archive.
        for tag in RecordingFolder.tags {
            guard case .raw(let raw) = sources[tag] else { continue }
            log("archiving \(tag).m4a")
            try await AudioProcessing.encodeM4A(
                source: raw, dest: folder.appendingPathComponent("\(tag).m4a"))
            try? FileManager.default.removeItem(at: raw)
        }
    }

    private func transcribe(folder: URL, tag: String, source: Source,
                            transcriber: Transcriber) throws -> [Segment] {
        let wav16 = folder.appendingPathComponent("\(tag).16k.wav")
        if PostProcessor.isUsable16k(wav16, matching: source.url) {
            log("\(tag): reusing \(wav16.lastPathComponent)")
        } else {
            try? FileManager.default.removeItem(at: wav16)
            log("\(tag): downsampling \(source.url.lastPathComponent) → 16 kHz")
            try AudioProcessing.downsampleToWhisperWav(source: source.url, dest: wav16)
        }

        // A half-written JSON from a killed run would parse into a truncated
        // transcript, so it's discarded rather than trusted.
        let json = folder.appendingPathComponent("\(tag).json")
        try? FileManager.default.removeItem(at: json)

        log("\(tag): transcribing \(PostProcessor.durationText(wav16))")
        let segs = try transcriber.transcribe(wav16k: wav16,
                                              outBase: folder.appendingPathComponent(tag))
        try? FileManager.default.removeItem(at: wav16)
        try? FileManager.default.removeItem(at: json)
        return segs
    }

    private func writeMeta(folder: URL, startedAt: Date) throws {
        let meta: [String: Any] = [
            "start": ISO8601DateFormatter().string(from: startedAt),
            "model": config.whisperModel,
            "language": config.language,
        ]
        let data = try JSONSerialization.data(withJSONObject: meta,
                                              options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appendingPathComponent("meta.json"))
    }

    /// `(h:mm:ss)` for logging, empty when the duration can't be read.
    static func durationText(_ url: URL) -> String {
        guard let d = duration(of: url) else { return "" }
        let s = Int(d.rounded())
        return String(format: "(%d:%02d:%02d)", s / 3600, (s % 3600) / 60, s % 60)
    }
```

- [ ] **Step 2: Shrink `RecordingSession` to capture only**

In `Sources/HearingAidCore/RecordingSession.swift`:

Make the folder readable — the daemon reports it so `process` can skip an active recording. Change the stored property declaration from `private let folder: URL` to:

```swift
    public let folder: URL
```

Replace `finish()` and delete `transcribeTrack`, `archive`, `writeMeta`, and the private `headerStamp` entirely — every one of them now lives in `PostProcessor`:

```swift
    /// Stops capture, runs the transcription pipeline, returns the recording folder.
    public func finish() async throws -> URL {
        mic?.stop(); sys?.stop()
        isRecording = false
        try await PostProcessor(config: config).process(folder: folder, startedAt: startedAt)
        return folder
    }
```

After this edit `RecordingSession` should contain only: the stored properties, `init`, `folderName`, `start()`, and `finish()`.

- [ ] **Step 3: Build and run tests**

Run: `swift build 2>&1 | tail -20 && swift run HearingAidTests`
Expected: build succeeds with no errors; tests report `0` failures. If the build complains about an unused `micWav`/`sysWav`, leave them — `start()` still uses both.

- [ ] **Step 4: Commit**

```bash
git add Sources/HearingAidCore/PostProcessor.swift Sources/HearingAidCore/RecordingSession.swift
git commit -m "refactor: move post-capture pipeline into PostProcessor"
```

---

### Task 5: `Reply.folder` — daemon reports the active recording folder

**Files:**
- Modify: `Sources/HearingAidCore/ControlProtocol.swift`
- Modify: `Sources/hearingaid/HearingAid.swift:36-67`
- Modify: `Sources/HearingAidTests/ControlProtocolTests.swift`

- [ ] **Step 1: Write the failing test**

In `Sources/HearingAidTests/ControlProtocolTests.swift`, add these lines inside the existing `suite("ControlProtocol")` block, after the existing `Reply` round-trip:

```swift
        let withFolder = Reply(ok: true, state: "recording", message: "recording 5s",
                               folder: "/Users/me/Recordings/2026-08-11_09-00-00")
        expectEqual(try Wire.decode(Reply.self, from: try Wire.encode(withFolder)), withFolder)

        // A reply from before `folder` existed still decodes.
        let legacy = Data(#"{"ok":true,"state":"idle","message":"idle"}"#.utf8)
        expect(try Wire.decode(Reply.self, from: legacy).folder == nil, "absent folder decodes to nil")
```

- [ ] **Step 2: Run to verify it fails**

Run: `swift run HearingAidTests`
Expected: compile error — `extra argument 'folder' in call`.

- [ ] **Step 3: Add the field**

In `Sources/HearingAidCore/ControlProtocol.swift`, replace the `Reply` struct with:

```swift
public struct Reply: Codable, Equatable {
    public var ok: Bool
    public var state: String     // "idle" | "recording"
    public var message: String
    /// Folder of the active recording, when there is one. Optional so replies
    /// written before this field existed still decode, and so every existing
    /// call site keeps working unchanged.
    public var folder: String?
    public init(ok: Bool, state: String, message: String, folder: String? = nil) {
        self.ok = ok; self.state = state; self.message = message; self.folder = folder
    }
}
```

- [ ] **Step 4: Populate it in the daemon**

In `Sources/hearingaid/HearingAid.swift`, in `DaemonState.handle`, replace the success reply in the `.start` case:

```swift
                return Reply(ok: true, state: "recording", message: "started", folder: s.folder.path)
```

and the recording branch of the `.status` case:

```swift
            if let s = session {
                let elapsed = Int(Date().timeIntervalSince(s.startedAt))
                return Reply(ok: true, state: "recording", message: "recording \(elapsed)s",
                             folder: s.folder.path)
            }
```

- [ ] **Step 5: Run tests to verify they pass**

Run: `swift run HearingAidTests`
Expected: PASS, `0` failures.

- [ ] **Step 6: Commit**

```bash
git add Sources/HearingAidCore/ControlProtocol.swift \
        Sources/hearingaid/HearingAid.swift \
        Sources/HearingAidTests/ControlProtocolTests.swift
git commit -m "feat: daemon reports the active recording folder in Reply"
```

---

### Task 6: The `process` subcommand

**Files:**
- Modify: `Sources/hearingaid/HearingAid.swift`

- [ ] **Step 1: Hoist `runBlocking` to file scope**

`process` needs to await an async pipeline from a synchronous `ParsableCommand.run()`, exactly as `DaemonState` does. In `Sources/hearingaid/HearingAid.swift`, cut `ResultBox` and `runBlocking` (including their comments) out of `DaemonState` and paste them at file scope, right above `clientSend`, changing `private func` to `func` and `private final class` to `final class`:

```swift
/// Box to carry the result out of the `Task` across the semaphore hand-off.
/// `@unchecked Sendable` (rather than a plain `nonisolated(unsafe)` local) is
/// needed under Swift 6.3's stricter "sending" checks: the compiler can't
/// prove `sem.wait()` happens-after the Task's write, so a captured `var`
/// still gets flagged even when marked `nonisolated(unsafe)`. Boxing the
/// result in its own reference type sidesteps that — we accept the same
/// "unsafe" tradeoff, just expressed as a type-level opt-out instead of a
/// variable-level one, since the semaphore *does* establish the ordering
/// we need at runtime, just not one the checker can see.
final class ResultBox<T>: @unchecked Sendable {
    var value: Result<T, Error>?
}

/// Runs an async operation to completion from a synchronous context.
func runBlocking<T>(_ op: sending @escaping () async throws -> T) throws -> T {
    let sem = DispatchSemaphore(value: 0)
    let box = ResultBox<T>()
    Task {
        do { box.value = .success(try await op()) } catch { box.value = .failure(error) }
        sem.signal()
    }
    sem.wait()
    return try box.value!.get()
}
```

`DaemonState.handle`'s existing `try runBlocking { try await s.finish() }` call keeps working — it now resolves to the file-scope function.

- [ ] **Step 2: Register the subcommand**

In `Sources/hearingaid/HearingAid.swift`, change the `subcommands` array:

```swift
        subcommands: [Start.self, Stop.self, Status.self, ProcessCommand.self,
                      Install.self, Uninstall.self, Daemon.self]
```

- [ ] **Step 3: Write the command**

Add to `Sources/hearingaid/HearingAid.swift`, after `struct Status`:

```swift
/// Named `ProcessCommand` rather than `Process` so it doesn't shadow
/// `Foundation.Process`, which `shell()` below relies on.
struct ProcessCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "process",
        abstract: "Transcribe recordings whose processing never finished.")

    @Argument(help: "Recording folders to process. Default: every unfinished recording in the base dir.")
    var folders: [String] = []

    @Flag(name: .long, help: "List what would be processed, then exit.")
    var dryRun = false

    func run() throws {
        let config = Config.load()
        let active = activeFolderPath()
        let targets = try resolveTargets(config: config, active: active)

        guard !targets.isEmpty else {
            print("nothing to process")
            return
        }
        if dryRun {
            for t in targets { print(t.path) }
            return
        }

        // Whisper on a long track runs for minutes, so this stays in the CLI
        // process: routing it through the daemon would hold its lock and hang
        // `status` and `start` for the duration.
        var failed = 0
        for folder in targets {
            print(folder.lastPathComponent)
            do {
                let startedAt = RecordingFolder.startedAt(of: folder)
                try runBlocking {
                    try await PostProcessor(config: config, log: { print("  \($0)") })
                        .process(folder: folder, startedAt: startedAt)
                }
                print("done: \(folder.path)")
            } catch {
                failed += 1
                FileHandle.standardError.write(Data("  failed: \(error)\n".utf8))
            }
        }
        if failed > 0 { throw ExitCode.failure }
    }

    private func resolveTargets(config: Config, active: String?) throws -> [URL] {
        guard !folders.isEmpty else {
            return try RecordingFolder.scanIncomplete(baseDir: config.expandedBaseDir)
                .filter { $0.standardizedFileURL.path != active }
        }
        return try folders.map { arg in
            let url = URL(fileURLWithPath: (arg as NSString).expandingTildeInPath)
                .standardizedFileURL
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ValidationError("no such folder: \(url.path)")
            }
            guard url.path != active else {
                throw ValidationError("\(url.lastPathComponent) is being recorded right now — stop first")
            }
            return url
        }
    }

    /// The folder the daemon is recording into, if any. A daemon that isn't
    /// running means nothing is active, so an unreachable socket is not an error.
    private func activeFolderPath() -> String? {
        guard let reply = try? ControlClient.send(.status, socketPath: Paths.socketPath),
              reply.state == "recording", let folder = reply.folder else { return nil }
        return URL(fileURLWithPath: folder).standardizedFileURL.path
    }
}
```

- [ ] **Step 4: Build and check the help output**

Run: `swift build && swift run hearingaid process --help`
Expected: usage text listing `<folders>` and `--dry-run`.

- [ ] **Step 5: Verify the scan finds the real broken folders**

Run: `swift run hearingaid process --dry-run`
Expected: exactly two lines —

```
/Users/Yauheni_Parakhnevich/Recordings/2026-08-06_11-03-52
/Users/Yauheni_Parakhnevich/Recordings/2026-08-10_14-33-27
```

If a recording is in progress, that folder must be absent from the list.

- [ ] **Step 6: Run tests**

Run: `swift run HearingAidTests`
Expected: `0` failures.

- [ ] **Step 7: Commit**

```bash
git add Sources/hearingaid/HearingAid.swift
git commit -m "feat: hearingaid process — resume transcription for unfinished recordings"
```

---

### Task 7: Manual verification against real audio

Whisper and the AVFoundation conversions can't be unit-tested here, so verify them against the folder that motivated the feature. **This takes many minutes** — `others` is a 2.5 h track.

**Files:** none

- [ ] **Step 1: Snapshot the folder before**

Run: `ls -la /Users/Yauheni_Parakhnevich/Recordings/2026-08-06_11-03-52`
Expected: `you.raw.wav`, `others.raw.wav`, `others.16k.wav`, no `transcript.md`.

- [ ] **Step 2: Process it**

Run: `swift run hearingaid process /Users/Yauheni_Parakhnevich/Recordings/2026-08-06_11-03-52`

Expected log shape — note `others` **reuses** its existing 16k file while `you` regenerates:

```
2026-08-06_11-03-52
  you: downsampling you.raw.wav → 16 kHz
  you: transcribing (2:30:12)
  others: reusing others.16k.wav
  others: transcribing (2:30:20)
  wrote transcript.md
  archiving you.m4a
  archiving others.m4a
done: /Users/Yauheni_Parakhnevich/Recordings/2026-08-06_11-03-52
```

- [ ] **Step 3: Check the output**

Run:
```bash
ls -la /Users/Yauheni_Parakhnevich/Recordings/2026-08-06_11-03-52
head -40 /Users/Yauheni_Parakhnevich/Recordings/2026-08-06_11-03-52/transcript.md
cat /Users/Yauheni_Parakhnevich/Recordings/2026-08-06_11-03-52/meta.json
```

Expected: `transcript.md`, `meta.json`, `you.m4a`, `others.m4a`; no `.raw.wav`, `.16k.wav`, or `.json` left behind. The transcript has a `Recording — 2026-08-06 11:03` header and interleaved `You:` / `Others:` lines with real text. `meta.json` has a `start` of `2026-08-06T11:03:52`.

- [ ] **Step 4: Verify idempotence**

Run: `swift run hearingaid process --dry-run`
Expected: only `2026-08-10_14-33-27` remains — the processed folder now has a transcript and is no longer reported.

- [ ] **Step 5: Process the second folder**

Run: `swift run hearingaid process`
Expected: processes `2026-08-10_14-33-27`, reusing `you.16k.wav` and downsampling `others.raw.wav`. Then `swift run hearingaid process --dry-run` prints `nothing to process`.

- [ ] **Step 6: Rebuild the app bundle**

The installed daemon runs from the `.app` bundle, so it needs the rebuilt binary.

Run: `./scripts/make-app.sh`
Expected: succeeds, writing `dist/hearingaid.app`.

---

## Notes for the implementer

- **Never run `swift test`** — this package has no XCTest target. The only test command is `swift run HearingAidTests`.
- `expect`/`expectEqual`/`suite` come from `Sources/HearingAidTests/Expect.swift`. A suite body may `throw`; the harness records it as a failure instead of crashing the run.
- Tests are single-threaded by design. Don't add concurrency to them.
- `PostProcessor.process` deliberately fails the whole folder when one track has no audio. That surfaces the problem instead of silently writing a one-sided transcript.
