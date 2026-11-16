# Mic-only Recording Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `hearingaid start --mic-only` records only the microphone, for in-person meetings, and produces an unlabelled transcript.

**Architecture:** A mic-only recording stores its one track under the tag `room` (`room.raw.wav` → `room.m4a`). `RecordingFolder.layout(of:)` derives the layout (`.dual` or `.room`) from the files on disk, so `process` recovers mic-only folders with no extra state. `PostProcessor` iterates the layout's tags and renders through a pure `render(layout:segments:header:)`.

**Tech Stack:** Swift 6, swift-argument-parser, AVFoundation. Tests: dependency-free runner, `swift run HearingAidTests` (NOT `swift test` — no XCTest on Command Line Tools).

**Spec:** `docs/superpowers/specs/2026-11-16-mic-only-recording-design.md`

**Test harness notes:**
- Suites are plain functions `func xxxTests()` calling `suite("name") { ... }`, registered in `Sources/HearingAidTests/main.swift` before `finishTests()`.
- Assertions: `expect(cond, "msg")`, `expectEqual(actual, expected, "msg")`.
- Fixtures (`Sources/HearingAidTests/Fixtures.swift`): `makeTempDir()`, `makeFolder(in:named:files:)` (placeholder files, not valid audio), `writeSilentWav(_:seconds:sampleRate:)`, `unfinalizeWav(_:)`.
- A failed check prints `FAIL [file:line] ...` to stderr; the summary line is `N/M checks passed`; exit code non-zero on any failure.

---

## File map

| File | Change |
| --- | --- |
| `Sources/HearingAidCore/ControlProtocol.swift` | `Command.startMicOnly` |
| `Sources/HearingAidCore/TranscriptMerger.swift` | `unlabeled(_:header:)` |
| `Sources/HearingAidCore/RecordingFolder.swift` | `Layout`, `layout(of:)`, `hasAudio` over all tags; drop static `tags` |
| `Sources/HearingAidCore/PostProcessor.swift` | `mixedLayout` error, `render`, layout-driven loops, `tracks` in meta |
| `Sources/HearingAidCore/RecordingSession.swift` | `micOnly` init param, skip `SystemCapture` |
| `Sources/hearingaid/HearingAid.swift` | `--mic-only` flag, daemon handling, status suffix |
| `README.md` | usage, output, permissions |
| Tests | `ControlProtocolTests`, `TranscriptMergerTests`, `RecordingFolderTests`, `PostProcessorTests` |

---

### Task 1: `Command.startMicOnly`

**Files:**
- Modify: `Sources/HearingAidCore/ControlProtocol.swift:3`
- Test: `Sources/HearingAidTests/ControlProtocolTests.swift`

- [ ] **Step 1: Write the failing test**

In `ControlProtocolTests.swift`, inside the `suite("ControlProtocol")` closure, after the `expectEqual(try Wire.decode(Command.self, from: data), .start)` line, add:

```swift
        let micOnly = try Wire.encode(Command.startMicOnly)
        expectEqual(try Wire.decode(Command.self, from: micOnly), .startMicOnly,
                    "mic-only start round-trips")
        expectEqual(String(decoding: micOnly, as: UTF8.self), "\"startMicOnly\"\n",
                    "wire form is the bare case name")
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift run HearingAidTests`
Expected: compile error `type 'Command' has no member 'startMicOnly'`.

- [ ] **Step 3: Implement**

`Sources/HearingAidCore/ControlProtocol.swift` line 3 becomes:

```swift
public enum Command: String, Codable { case start, startMicOnly, stop, status }
```

The daemon's `switch cmd` in `Sources/hearingaid/HearingAid.swift` is now non-exhaustive and the `hearingaid` target will not compile. Make it compile without changing behaviour yet — change `case .start:` to:

```swift
        case .start, .startMicOnly:
```

(Task 5 gives `.startMicOnly` its real behaviour.)

- [ ] **Step 4: Run tests**

Run: `swift build && swift run HearingAidTests`
Expected: build succeeds; summary `N/N checks passed`, no `FAIL` lines.

- [ ] **Step 5: Commit**

```bash
git add Sources/HearingAidCore/ControlProtocol.swift Sources/HearingAidTests/ControlProtocolTests.swift Sources/hearingaid/HearingAid.swift
git commit -m "feat: add startMicOnly control command"
```

---

### Task 2: `TranscriptMerger.unlabeled`

**Files:**
- Modify: `Sources/HearingAidCore/TranscriptMerger.swift`
- Test: `Sources/HearingAidTests/TranscriptMergerTests.swift`

- [ ] **Step 1: Write the failing test**

Append to `transcriptMergerTests()` in `TranscriptMergerTests.swift`, after the existing suite:

```swift
    suite("TranscriptMerger.unlabeled") {
        // Out of order on purpose: output must be sorted by start.
        let room = [Segment(start: 6, end: 8, text: "let's start with the budget"),
                    Segment(start: 3, end: 5, text: "morning everyone")]
        let md = TranscriptMerger.unlabeled(room, header: "Recording — 2026-11-16 10:00")
        let expected = """
        # Recording — 2026-11-16 10:00

        **[00:00:03]** morning everyone
        **[00:00:06]** let's start with the budget
        """
        expectEqual(md, expected)

        expectEqual(TranscriptMerger.unlabeled([], header: "H"), "# H\n",
                    "no segments leaves just the header block")
    }
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift run HearingAidTests`
Expected: compile error `type 'TranscriptMerger' has no member 'unlabeled'`.

- [ ] **Step 3: Implement**

Add inside `public enum TranscriptMerger { ... }`, after `merge`:

```swift
    /// One track with no speaker attribution — a mic-only recording hears the
    /// whole room, so a label would claim more than the audio can tell.
    public static func unlabeled(_ segments: [Segment], header: String) -> String {
        var lines = ["# \(header)", ""]
        for s in segments.sorted(by: { $0.start < $1.start }) {
            lines.append("**[\(formatClock(s.start))]** \(s.text)")
        }
        return lines.joined(separator: "\n")
    }
```

- [ ] **Step 4: Run tests**

Run: `swift run HearingAidTests`
Expected: `N/N checks passed`, no `FAIL` lines.

- [ ] **Step 5: Commit**

```bash
git add Sources/HearingAidCore/TranscriptMerger.swift Sources/HearingAidTests/TranscriptMergerTests.swift
git commit -m "feat: render a single track without speaker labels"
```

---

### Task 3: `RecordingFolder.Layout` and detection

**Files:**
- Modify: `Sources/HearingAidCore/RecordingFolder.swift` (the `tags` constant at line 7, `hasAudio` at lines 50-57)
- Modify: `Sources/HearingAidCore/PostProcessor.swift` (error enum lines 4-21)
- Test: `Sources/HearingAidTests/RecordingFolderTests.swift`

- [ ] **Step 1: Write the failing tests**

Append inside `recordingFolderTests()` in `RecordingFolderTests.swift`:

```swift
    suite("RecordingFolder.layout") {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }

        expectEqual(RecordingFolder.Layout.dual.tags, ["you", "others"])
        expectEqual(RecordingFolder.Layout.room.tags, ["room"])

        let dual = try makeFolder(in: base, named: "dual", files: ["you.raw.wav", "others.raw.wav"])
        expectEqual(try RecordingFolder.layout(of: dual), .dual)

        let empty = try makeFolder(in: base, named: "empty", files: [])
        expectEqual(try RecordingFolder.layout(of: empty), .dual,
                    "no room track → dual, so a missing track still fails loudly")

        let roomRaw = try makeFolder(in: base, named: "roomRaw", files: ["room.raw.wav"])
        expectEqual(try RecordingFolder.layout(of: roomRaw), .room)

        let roomM4a = try makeFolder(in: base, named: "roomM4a", files: ["room.m4a"])
        expectEqual(try RecordingFolder.layout(of: roomM4a), .room)

        let mixed = try makeFolder(in: base, named: "mixed", files: ["room.m4a", "you.m4a"])
        var threw = false
        do { _ = try RecordingFolder.layout(of: mixed) } catch PostProcessorError.mixedLayout {
            threw = true
        }
        expect(threw, "room + you files is ambiguous and must throw mixedLayout")
    }

    suite("RecordingFolder.isIncomplete mic-only") {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }

        let raw = try makeFolder(in: base, named: "a", files: ["room.raw.wav"])
        expect(RecordingFolder.hasAudio(raw), "room.raw.wav is audio")
        expect(RecordingFolder.isIncomplete(raw), "crashed mic-only recording is picked up")

        let done = try makeFolder(in: base, named: "b", files: ["room.m4a", "transcript.md"])
        expect(!RecordingFolder.isIncomplete(done), "finished mic-only recording")
    }
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift run HearingAidTests`
Expected: compile errors — no `Layout`, no `layout(of:)`, no `mixedLayout`.

- [ ] **Step 3: Add the error case**

In `Sources/HearingAidCore/PostProcessor.swift`, add a case to `PostProcessorError`:

```swift
    case mixedLayout(String)
```

and to its `description` switch:

```swift
        case .mixedLayout(let path):
            return "\(path) holds both a mic-only track (room.*) and dual-track audio "
                + "(you.* / others.*) — move one set out and re-run"
```

- [ ] **Step 4: Implement the layout**

In `Sources/HearingAidCore/RecordingFolder.swift`, replace

```swift
    /// The two tracks every recording holds, in transcript order.
    public static let tags = ["you", "others"]
```

with

```swift
    /// Which tracks a recording holds. A mic-only recording hears the whole
    /// room, so its one track is `room`, not `you` — and the file name alone
    /// records the mode, which is what lets `process` recover it later.
    public enum Layout: Equatable, Sendable {
        case dual, room

        /// The layout's tracks, in transcript order.
        public var tags: [String] {
            switch self {
            case .dual: return ["you", "others"]
            case .room: return ["room"]
            }
        }
    }

    private static let allTags = Layout.dual.tags + Layout.room.tags

    /// A raw wav or archived m4a exists for `tag`. Intermediates don't count.
    private static func hasTrack(_ folder: URL, _ tag: String) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: folder.appendingPathComponent("\(tag).raw.wav").path)
            || fm.fileExists(atPath: folder.appendingPathComponent("\(tag).m4a").path)
    }

    /// `.room` when a room track exists, `.dual` otherwise. Deliberately not
    /// inferred from a missing `others` track: that would turn a failed system
    /// capture into a silently one-sided transcript.
    public static func layout(of folder: URL) throws -> Layout {
        guard hasTrack(folder, "room") else { return .dual }
        if Layout.dual.tags.contains(where: { hasTrack(folder, $0) }) {
            throw PostProcessorError.mixedLayout(folder.path)
        }
        return .room
    }
```

Replace the body of `hasAudio`:

```swift
    public static func hasAudio(_ folder: URL) -> Bool {
        allTags.contains { hasTrack(folder, $0) }
    }
```

(Keep its existing doc comment.)

`PostProcessor.swift` still references `RecordingFolder.tags` at three places. Keep it compiling until Task 4 by temporarily replacing each `RecordingFolder.tags` with `RecordingFolder.Layout.dual.tags` — behaviour unchanged.

- [ ] **Step 5: Run tests**

Run: `swift build && swift run HearingAidTests`
Expected: `N/N checks passed`, no `FAIL` lines. The existing `RecordingFolder.isIncomplete` suite must still pass unchanged.

- [ ] **Step 6: Commit**

```bash
git add Sources/HearingAidCore/RecordingFolder.swift Sources/HearingAidCore/PostProcessor.swift Sources/HearingAidTests/RecordingFolderTests.swift
git commit -m "feat: detect mic-only recording folders by their room track"
```

---

### Task 4: Layout-driven `PostProcessor`

**Files:**
- Modify: `Sources/HearingAidCore/PostProcessor.swift` (`repairUnfinalizedAudio`, `process`, `writeMeta`)
- Test: `Sources/HearingAidTests/PostProcessorTests.swift`

- [ ] **Step 1: Write the failing tests**

Append inside `postProcessorTests()` in `PostProcessorTests.swift`:

```swift
    suite("PostProcessor.render") {
        let segs: [String: [Segment]] = [
            "room": [Segment(start: 4, end: 5, text: "second"),
                     Segment(start: 1, end: 2, text: "first")],
        ]
        expectEqual(PostProcessor.render(layout: .room, segments: segs, header: "H"),
                    "# H\n\n**[00:00:01]** first\n**[00:00:04]** second",
                    "room layout renders unlabelled, in start order")

        let you = [Segment(start: 0, end: 1, text: "hi")]
        let others = [Segment(start: 2, end: 3, text: "hello")]
        expectEqual(PostProcessor.render(layout: .dual,
                                         segments: ["you": you, "others": others], header: "H"),
                    TranscriptMerger.merge(you: you, others: others, header: "H"),
                    "dual layout is exactly the existing merge")
    }

    suite("PostProcessor.repairUnfinalizedAudio mic-only") {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }

        let folder = base.appendingPathComponent("2026-11-16_10-00-00", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let room = folder.appendingPathComponent("room.raw.wav")
        try writeSilentWav(room, seconds: 2, sampleRate: 48000)
        try unfinalizeWav(room)

        expectEqual(try PostProcessor.repairUnfinalizedAudio(folder: folder), ["room"])
        let d = PostProcessor.duration(of: room)
        expect(d != nil && abs(d! - 2) < 0.01,
               "room.raw.wav readable again, got \(String(describing: d))")
    }
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift run HearingAidTests`
Expected: compile error `type 'PostProcessor' has no member 'render'`.

- [ ] **Step 3: Implement `render`**

Add to `PostProcessor`, after `header(startedAt:language:)`:

```swift
    /// Transcript text for a layout. Pure, so the one place the two layouts
    /// differ in output is testable without running whisper.
    public static func render(layout: RecordingFolder.Layout,
                              segments: [String: [Segment]], header: String) -> String {
        switch layout {
        case .dual:
            return TranscriptMerger.merge(you: segments["you"] ?? [],
                                          others: segments["others"] ?? [], header: header)
        case .room:
            return TranscriptMerger.unlabeled(segments["room"] ?? [], header: header)
        }
    }
```

- [ ] **Step 4: Make repair follow the layout**

In `repairUnfinalizedAudio(folder:)`, replace `try RecordingFolder.Layout.dual.tags.filter { tag in` with:

```swift
        try RecordingFolder.layout(of: folder).tags.filter { tag in
```

- [ ] **Step 5: Make `process` follow the layout**

Replace the body of `process(folder:startedAt:)` with:

```swift
        let layout = try RecordingFolder.layout(of: folder)
        for tag in try PostProcessor.repairUnfinalizedAudio(folder: folder) {
            log("\(tag): recovered an unfinalized wav header — capture was killed mid-recording")
        }

        let transcriber = Transcriber(
            config: PostProcessor.effectiveConfig(config, language: language))
        var sources: [String: Source] = [:]
        var segments: [String: [Segment]] = [:]

        for tag in layout.tags {
            guard let source = PostProcessor.resolveSource(folder: folder, tag: tag) else {
                throw PostProcessorError.noAudio(tag)
            }
            sources[tag] = source
            segments[tag] = try transcribe(folder: folder, tag: tag,
                                           source: source, transcriber: transcriber)
        }

        let header = PostProcessor.header(startedAt: startedAt, language: language)
        let md = PostProcessor.render(layout: layout, segments: segments, header: header)
        let name = PostProcessor.transcriptName(language: language)
        try md.write(to: folder.appendingPathComponent(name),
                     atomically: true, encoding: .utf8)
        log("wrote \(name)")

        try writeMeta(folder: folder, startedAt: startedAt, layout: layout)

        // Only raw sources need archiving — an m4a source is already the archive.
        for tag in layout.tags {
            guard case .raw(let raw) = sources[tag] else { continue }
            log("archiving \(tag).m4a")
            try await AudioProcessing.encodeM4A(
                source: raw, dest: folder.appendingPathComponent("\(tag).m4a"))
            try? FileManager.default.removeItem(at: raw)
        }
```

- [ ] **Step 6: Record tracks in meta**

Change `writeMeta`'s signature to `private func writeMeta(folder: URL, startedAt: Date, layout: RecordingFolder.Layout) throws` and add to the `meta` dictionary:

```swift
            "tracks": layout.tags,
```

- [ ] **Step 7: Confirm no static `tags` references remain**

Run: `grep -rn "RecordingFolder.tags\|Layout.dual.tags" Sources/HearingAidCore/PostProcessor.swift`
Expected: no output.

- [ ] **Step 8: Run tests**

Run: `swift build && swift run HearingAidTests`
Expected: `N/N checks passed`, no `FAIL` lines. The existing `PostProcessor.repairUnfinalizedAudio` suite still passes (`["you"]`, then `[]`, then `[]` for the bare folder).

- [ ] **Step 9: Commit**

```bash
git add Sources/HearingAidCore/PostProcessor.swift Sources/HearingAidTests/PostProcessorTests.swift
git commit -m "feat: post-process mic-only recordings as a single room track"
```

---

### Task 5: Capture, daemon and CLI

No unit tests: this is capture and socket wiring, which the suite does not exercise today. Verified by build here and manually in Task 7.

**Files:**
- Modify: `Sources/HearingAidCore/RecordingSession.swift`
- Modify: `Sources/hearingaid/HearingAid.swift` (`DaemonState.handle`, `Start`)

- [ ] **Step 1: `RecordingSession` mic-only mode**

Replace `Sources/HearingAidCore/RecordingSession.swift` stored properties, `init`, and `start()` so the file reads:

```swift
import Foundation

/// Orchestrates a single recording: captures mic + system audio (or the mic
/// alone), then on `finish()` hands the folder to `PostProcessor` for
/// transcription, merging, and archival.
public final class RecordingSession {
    private let config: Config
    public let startedAt: Date
    /// Readable so the daemon can report which folder it is recording into —
    /// `process` needs that to leave an in-flight recording alone.
    public let folder: URL
    /// Mic only, for in-person meetings: no system capture, and the track is
    /// `room` rather than `you` since the mic hears everyone present.
    public let micOnly: Bool
    private let micWav: URL
    private let sysWav: URL?
    private var mic: MicCapture?
    private var sys: SystemCapture?
    public private(set) var isRecording = false

    public init(config: Config, now: Date, micOnly: Bool = false) throws {
        self.config = config
        self.startedAt = now
        self.micOnly = micOnly
        let stamp = RecordingSession.folderName(now)
        self.folder = config.expandedBaseDir.appendingPathComponent(stamp, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let layout: RecordingFolder.Layout = micOnly ? .room : .dual
        self.micWav = folder.appendingPathComponent("\(layout.tags[0]).raw.wav")
        self.sysWav = micOnly ? nil : folder.appendingPathComponent("others.raw.wav")
    }

    public static func folderName(_ date: Date) -> String {
        RecordingFolder.name(date)
    }

    public func start() throws {
        let mic = MicCapture(url: micWav)
        let sys = sysWav.map { SystemCapture(url: $0) }
        try sys?.start()     // start tap first (slower to spin up)
        try mic.start()
        self.mic = mic; self.sys = sys
        isRecording = true
    }
```

`finish()` is unchanged — `sys?.stop()` already tolerates `nil`.

- [ ] **Step 2: Daemon handling**

In `DaemonState.handle`, replace the whole `case .start, .startMicOnly:` branch with:

```swift
        case .start, .startMicOnly:
            let micOnly = cmd == .startMicOnly
            guard session == nil else { return Reply(ok: false, state: "recording", message: "already recording") }
            // Mic-only never touches system audio, so it never needs that permission.
            if !micOnly && !HearingAidCore.SystemAudioPermission.isAuthorized {
                HearingAidCore.SystemAudioPermission.request()
                guard HearingAidCore.SystemAudioPermission.isAuthorized else {
                    return Reply(ok: false, state: "idle",
                                 message: "system audio not authorized — grant hearingaid in System Settings > Privacy > Screen & System Audio Recording")
                }
            }
            do {
                let s = try RecordingSession(config: config, now: Date(), micOnly: micOnly)
                try s.start()
                session = s
                return Reply(ok: true, state: "recording",
                             message: micOnly ? "started (mic only)" : "started",
                             folder: s.folder.path)
            } catch {
                return Reply(ok: false, state: "idle", message: "start failed: \(error)")
            }
```

In the `.status` branch, change the message to:

```swift
                return Reply(ok: true, state: "recording",
                             message: "recording \(elapsed)s\(s.micOnly ? " (mic only)" : "")",
                             folder: s.folder.path)
```

- [ ] **Step 3: CLI flag**

Replace `struct Start`:

```swift
struct Start: ParsableCommand {
    @Flag(name: .long, help: "Record the microphone only, for in-person meetings. "
        + "Skips system audio and its permission; the transcript has no speaker labels.")
    var micOnly = false

    func run() throws { try clientSend(micOnly ? .startMicOnly : .start) }
}
```

- [ ] **Step 4: Build and run tests**

Run: `swift build && swift run HearingAidTests && swift run hearingaid start --help`
Expected: build succeeds; `N/N checks passed`; help output lists `--mic-only` with the help text above.

- [ ] **Step 5: Commit**

```bash
git add Sources/HearingAidCore/RecordingSession.swift Sources/hearingaid/HearingAid.swift
git commit -m "feat: hearingaid start --mic-only"
```

---

### Task 6: README

**Files:**
- Modify: `README.md`

- [ ] **Step 1: Usage**

In the `## Usage` code block, after `hearingaid start                 # begin recording`, add:

```sh
hearingaid start --mic-only      # microphone only, for in-person meetings
```

After that code block (before "`stop` blocks until..."), add:

~~~~markdown
`--mic-only` skips system audio. The single track is saved as `room`, not
`you` — the mic hears everyone in the room — and the transcript has no speaker
labels:

```markdown
**[00:00:03]** morning everyone
**[00:00:06]** let's start with the budget
```
~~~~

- [ ] **Step 2: Permissions**

At the end of the `### Permissions` section, add:

```markdown
`start --mic-only` needs only the Microphone permission.
```

- [ ] **Step 3: Output**

After the `~/Recordings/...` tree block in `## Output`, add:

```markdown
A mic-only recording holds `room.m4a` instead of `you.m4a` + `others.m4a`;
`meta.json` lists the tracks under `"tracks"`.
```

- [ ] **Step 4: Known limitations**

In the last bullet ("Speaker labels are per-track…"), append: ` A mic-only recording has no labels at all.`

- [ ] **Step 5: Commit**

```bash
git add README.md
git commit -m "docs: document mic-only recording"
```

---

### Task 7: Manual verification on the deployed app

The daemon runs from `dist/hearingaid.app`, not from `swift build` output — rebuild and reinstall, or the running daemon is the old binary.

- [ ] **Step 1: Rebuild and reinstall**

```bash
scripts/make-app.sh
dist/hearingaid.app/Contents/MacOS/hearingaid install
```

- [ ] **Step 2: Record**

```bash
dist/hearingaid.app/Contents/MacOS/hearingaid start --mic-only   # → "started (mic only)"
dist/hearingaid.app/Contents/MacOS/hearingaid status             # → "recording Ns (mic only)"
# speak for ~15 seconds
dist/hearingaid.app/Contents/MacOS/hearingaid stop               # → "saved: <folder>"
```

- [ ] **Step 3: Check the folder**

```bash
ls <folder>                       # room.m4a, transcript.md, meta.json — no you.*/others.*
cat <folder>/transcript.md        # lines like **[00:00:03]** text, no "You:"
cat <folder>/meta.json            # "tracks" : [ "room" ]
```

- [ ] **Step 4: Regression — dual-track still works**

```bash
dist/hearingaid.app/Contents/MacOS/hearingaid start              # → "started"
# ~10 seconds, play some system audio
dist/hearingaid.app/Contents/MacOS/hearingaid stop
cat <folder>/transcript.md        # You:/Others: labels as before; meta.json "tracks": ["you","others"]
```
