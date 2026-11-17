# Language Detection Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Before transcribing, detect the recording's language and pick the model and `-l` flag from it, so non-English meetings come out right the first time.

**Architecture:** A new `LanguageDetector` cuts up to five 30 s windows from each track's 16 kHz wav, runs `whisper-cli -dl` on each with the multilingual model, drops answers with `p < 0.5`, and votes. `PostProcessor.process` is reordered: prepare every 16 kHz wav, detect, then transcribe all tracks with the chosen config. Every failure falls back to today's English path.

**Tech Stack:** Swift 6, AVFoundation, whisper.cpp `whisper-cli`. Tests: dependency-free runner, `swift run HearingAidTests` (NOT `swift test`).

**Spec:** `docs/superpowers/specs/2026-11-17-language-detection-design.md`

**Test harness notes:**
- Suites are plain functions `func xxxTests()` calling `suite("name") { ... }`, registered in `Sources/HearingAidTests/main.swift` before `finishTests()`.
- Assertions: `expect(cond, "msg")`, `expectEqual(actual, expected, "msg")`.
- Fixtures (`Sources/HearingAidTests/Fixtures.swift`): `makeTempDir()`, `writeSilentWav(_:seconds:sampleRate:)` (mono Int16, default 16 kHz).
- A failed check prints `FAIL [file:line] ...` to stderr; summary `N/M checks passed`; non-zero exit on any failure.

**Facts measured on the local whisper-cli** (see spec): `-l auto -dl -f x.wav` prints `whisper_full_with_state: auto-detected language: en (p = 0.961002)` to stderr and exits 0; silence answers `en` with `p ≈ 0.37`; `-ot` is ignored by `-dl`, so windows must be cut out of the audio.

---

## File map

| File | Change |
| --- | --- |
| `Sources/HearingAidCore/AudioProcessing.swift` | `extractWindow(source:start:seconds:dest:)` |
| `Sources/HearingAidCore/LanguageDetector.swift` | **new** — `Detection`, `windowStarts`, `parse`, `decide`, `detect(wavs:)` |
| `Sources/HearingAidCore/PostProcessor.swift` | `detectedConfig`, three-phase `process`, `detectedLanguage` in meta |
| `Sources/HearingAidTests/LanguageDetectorTests.swift` | **new** |
| `Sources/HearingAidTests/PostProcessorTests.swift` | `detectedConfig` suite |
| `Sources/HearingAidTests/main.swift` | register `languageDetectorTests()` |
| `README.md` | document detection |

---

### Task 1: `AudioProcessing.extractWindow`

**Files:**
- Modify: `Sources/HearingAidCore/AudioProcessing.swift`
- Create: `Sources/HearingAidTests/LanguageDetectorTests.swift`
- Modify: `Sources/HearingAidTests/main.swift`

- [ ] **Step 1: Write the failing test**

Create `Sources/HearingAidTests/LanguageDetectorTests.swift`:

```swift
import Foundation
import HearingAidCore

func languageDetectorTests() {
    suite("AudioProcessing.extractWindow") {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }

        let source = base.appendingPathComponent("track.16k.wav")
        try writeSilentWav(source, seconds: 100)

        let mid = base.appendingPathComponent("mid.wav")
        try AudioProcessing.extractWindow(source: source, start: 10, seconds: 30, dest: mid)
        let midLen = PostProcessor.duration(of: mid)
        expect(midLen != nil && abs(midLen! - 30) < 0.01,
               "30 s window from the middle, got \(String(describing: midLen))")

        let tail = base.appendingPathComponent("tail.wav")
        try AudioProcessing.extractWindow(source: source, start: 90, seconds: 30, dest: tail)
        let tailLen = PostProcessor.duration(of: tail)
        expect(tailLen != nil && abs(tailLen! - 10) < 0.01,
               "window past the end is clamped, got \(String(describing: tailLen))")
    }
}
```

In `Sources/HearingAidTests/main.swift`, add `languageDetectorTests()` on its own line directly before `finishTests()`.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift run HearingAidTests`
Expected: compile error `type 'AudioProcessing' has no member 'extractWindow'`.

- [ ] **Step 3: Implement**

Add inside `public enum AudioProcessing { ... }` in `Sources/HearingAidCore/AudioProcessing.swift`, after `downsampleToWhisperWav`:

```swift
    /// Copies `seconds` of audio starting at `start` from a 16 kHz whisper wav
    /// into `dest`, clamped at end of file. Language detection needs this
    /// because `whisper-cli -dl` ignores `-ot` and always reads the first 30 s.
    public static func extractWindow(source: URL, start: Double, seconds: Double,
                                     dest: URL) throws {
        // Int16 interleaved on both sides, for the reason given in
        // downsampleToWhisperWav: a mismatched processingFormat crashes the writer.
        let src = try AVAudioFile(forReading: source, commonFormat: .pcmFormatInt16,
                                  interleaved: true)
        let format = src.processingFormat
        let rate = format.sampleRate
        let first = min(AVAudioFramePosition(start * rate), src.length)
        let count = AVAudioFrameCount(min(AVAudioFramePosition(seconds * rate),
                                          src.length - first))
        let dst = try AVAudioFile(forWriting: dest, settings: format.settings,
                                  commonFormat: .pcmFormatInt16, interleaved: true)
        guard count > 0 else { return }
        src.framePosition = first
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
        try src.read(into: buf, frameCount: count)
        try dst.write(from: buf)
    }
```

- [ ] **Step 4: Run tests**

Run: `swift build && swift run HearingAidTests`
Expected: `N/N checks passed`, no `FAIL` lines.

- [ ] **Step 5: Commit**

```bash
git add Sources/HearingAidCore/AudioProcessing.swift Sources/HearingAidTests/LanguageDetectorTests.swift Sources/HearingAidTests/main.swift
git commit -m "feat: cut a time window out of a whisper wav"
```

---

### Task 2: `LanguageDetector` pure logic

**Files:**
- Create: `Sources/HearingAidCore/LanguageDetector.swift`
- Modify: `Sources/HearingAidTests/LanguageDetectorTests.swift`

- [ ] **Step 1: Write the failing tests**

Append inside `languageDetectorTests()` in `LanguageDetectorTests.swift`, after the `extractWindow` suite:

```swift
    suite("LanguageDetector.windowStarts") {
        expectEqual(LanguageDetector.windowStarts(duration: 10), [0],
                    "short track: one window over all of it")
        expectEqual(LanguageDetector.windowStarts(duration: 30), [0])
        expectEqual(LanguageDetector.windowStarts(duration: 100), [10, 30, 50, 70],
                    "90 clamps to 70 and is deduplicated")
        expectEqual(LanguageDetector.windowStarts(duration: 1000), [100, 300, 500, 700, 900])
    }

    suite("LanguageDetector.parse") {
        let real = """
        whisper_model_load: n_langs       = 100
        whisper_full_with_state: auto-detected language: en (p = 0.961002)
        """
        expectEqual(LanguageDetector.parse(stderr: real),
                    LanguageDetector.Detection(code: "en", confidence: 0.961002))
        expectEqual(LanguageDetector.parse(stderr: "whisper_model_load: n_langs = 100"), nil,
                    "no detection line")
        expectEqual(LanguageDetector.parse(stderr: ""), nil)
    }

    suite("LanguageDetector.decide") {
        typealias D = LanguageDetector.Detection
        expectEqual(LanguageDetector.decide([]), nil, "no windows")
        expectEqual(LanguageDetector.decide([D(code: "en", confidence: 0.37),
                                             D(code: "en", confidence: 0.32)]), nil,
                    "silence-level confidence never wins")

        // ru: 0.75 + 0.5 = 1.25 beats en: 1.0; en 0.25 is dropped outright.
        // Binary-exact fractions so the mean compares exactly.
        let mixed = [D(code: "ru", confidence: 0.75), D(code: "en", confidence: 1.0),
                     D(code: "ru", confidence: 0.5), D(code: "en", confidence: 0.25)]
        expectEqual(LanguageDetector.decide(mixed), D(code: "ru", confidence: 0.625),
                    "highest summed p wins; confidence is the winner's mean")

        expectEqual(LanguageDetector.decide([D(code: "ru", confidence: 0.75),
                                             D(code: "de", confidence: 0.75)]),
                    D(code: "de", confidence: 0.75), "tie goes to the alphabetically first")
    }
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift run HearingAidTests`
Expected: compile error `cannot find 'LanguageDetector' in scope`.

- [ ] **Step 3: Implement**

Create `Sources/HearingAidCore/LanguageDetector.swift`:

```swift
import Foundation

/// Decides which language a recording is in, before it is transcribed, so a
/// non-English meeting is not run through the English-only default model.
///
/// whisper-cli's `-dl` reads only the first 30 s of a file and ignores `-ot`,
/// and it answers silence with a confident-looking "en" at p ≈ 0.37. So this
/// samples windows from across each track itself and only trusts answers
/// above `minConfidence`.
public struct LanguageDetector {
    public struct Detection: Equatable, Sendable {
        public let code: String
        public let confidence: Double
        public init(code: String, confidence: Double) {
            self.code = code; self.confidence = confidence
        }
    }

    /// Length of one detection window — what whisper reads per call.
    public static let windowSeconds = 30.0
    /// Answers below this are discarded; silence measured at 0.32–0.37.
    public static let minConfidence = 0.5
    private static let fractions = [0.1, 0.3, 0.5, 0.7, 0.9]

    /// Window start times, in whole seconds, spread across a track of
    /// `duration` seconds. A track no longer than one window gets one window.
    public static func windowStarts(duration: Double) -> [Double] {
        guard duration > windowSeconds else { return [0] }
        var starts: [Double] = []
        for f in fractions {
            let s = min((f * duration).rounded(.down), duration - windowSeconds)
            if !starts.contains(s) { starts.append(s) }
        }
        return starts
    }

    /// The `auto-detected language: xx (p = 0.97)` line from whisper's stderr.
    public static func parse(stderr: String) -> Detection? {
        let pattern = try! Regex(#"auto-detected language: ([a-z]{2,3}) \(p = ([0-9]*\.?[0-9]+)\)"#)
        guard let m = stderr.firstMatch(of: pattern),
              let code = m.output[1].substring,
              let pText = m.output[2].substring,
              let p = Double(pText) else { return nil }
        return Detection(code: String(code), confidence: p)
    }

    /// Pools window results: drops low-confidence ones, sums p per language,
    /// highest sum wins (ties: alphabetically first). The returned confidence
    /// is the winner's mean p. `nil` when nothing is confident.
    public static func decide(_ results: [Detection]) -> Detection? {
        let confident = results.filter { $0.confidence >= minConfidence }
        let byCode = Dictionary(grouping: confident, by: \.code)
        func total(_ hits: [Detection]) -> Double { hits.reduce(0) { $0 + $1.confidence } }
        let best = byCode.max { a, b in
            let ta = total(a.value), tb = total(b.value)
            return ta != tb ? ta < tb : a.key > b.key
        }
        guard let best else { return nil }
        return Detection(code: best.key, confidence: total(best.value) / Double(best.value.count))
    }

    let config: Config
    let log: (String) -> Void

    public init(config: Config, log: @escaping (String) -> Void = { _ in }) {
        self.config = config
        self.log = log
    }
}
```

- [ ] **Step 4: Run tests**

Run: `swift build && swift run HearingAidTests`
Expected: `N/N checks passed`, no `FAIL` lines.

- [ ] **Step 5: Commit**

```bash
git add Sources/HearingAidCore/LanguageDetector.swift Sources/HearingAidTests/LanguageDetectorTests.swift
git commit -m "feat: window, parse and vote logic for language detection"
```

---

### Task 3: `LanguageDetector.detect(wavs:)`

Runs whisper; no unit test (whisper is not unit-tested in this repo). Verified by build here and against real whisper in Task 6.

**Files:**
- Modify: `Sources/HearingAidCore/LanguageDetector.swift`

- [ ] **Step 1: Implement**

Append inside `public struct LanguageDetector { ... }`, after `init`:

```swift
    /// Samples windows from every wav, asks whisper for each one's language,
    /// and votes. Never throws: any failure only costs that window's vote, and
    /// `nil` sends the caller down the English path it took before detection.
    public func detect(wavs: [URL]) -> Detection? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: config.multilingualModel) else {
            log("language detection skipped: no multilingual model at \(config.multilingualModel)")
            return nil
        }
        let dir = fm.temporaryDirectory
            .appendingPathComponent("hearingaid-lang-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            log("language detection skipped: \(error)")
            return nil
        }
        defer { try? fm.removeItem(at: dir) }

        var results: [Detection] = []
        for (i, wav) in wavs.enumerated() {
            guard let duration = PostProcessor.duration(of: wav) else { continue }
            for (j, start) in LanguageDetector.windowStarts(duration: duration).enumerated() {
                let window = dir.appendingPathComponent("\(i)-\(j).wav")
                do {
                    try AudioProcessing.extractWindow(source: wav, start: start,
                                                      seconds: LanguageDetector.windowSeconds,
                                                      dest: window)
                    if let r = LanguageDetector.parse(stderr: try runDetect(window)) {
                        results.append(r)
                    }
                } catch {
                    log("language detection: \(wav.lastPathComponent) at \(Int(start))s failed: \(error)")
                }
                try? fm.removeItem(at: window)
            }
        }
        return LanguageDetector.decide(results)
    }

    /// One `whisper-cli -dl` call; returns its stderr. stderr goes to a temp
    /// file rather than a Pipe for the same reason as in `Transcriber`.
    private func runDetect(_ wav: URL) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: config.whisperBinary)
        proc.arguments = ["-m", config.multilingualModel, "-l", "auto", "-dl", "-f", wav.path]
        let errLog = FileManager.default.temporaryDirectory
            .appendingPathComponent("hearingaid-dl-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: errLog.path, contents: nil)
        let errHandle = try FileHandle(forWritingTo: errLog)
        defer {
            try? errHandle.close()
            try? FileManager.default.removeItem(at: errLog)
        }
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errHandle
        try proc.run()
        proc.waitUntilExit()
        let text = (try? String(contentsOf: errLog, encoding: .utf8)) ?? ""
        guard proc.terminationStatus == 0 else {
            throw TranscriberError.whisperFailed(proc.terminationStatus, text)
        }
        return text
    }
```

- [ ] **Step 2: Build and run tests**

Run: `swift build && swift run HearingAidTests`
Expected: build succeeds; `N/N checks passed`.

- [ ] **Step 3: Commit**

```bash
git add Sources/HearingAidCore/LanguageDetector.swift
git commit -m "feat: run whisper language detection over sampled windows"
```

---

### Task 4: Detection in `PostProcessor`

**Files:**
- Modify: `Sources/HearingAidCore/PostProcessor.swift` (`process`, `transcribe`, `writeMeta`; new `detectedConfig`)
- Test: `Sources/HearingAidTests/PostProcessorTests.swift`

- [ ] **Step 1: Write the failing test**

Append inside `postProcessorTests()` in `PostProcessorTests.swift`:

```swift
    suite("PostProcessor.detectedConfig") {
        let c = Config.default
        let none = PostProcessor.detectedConfig(c, detected: nil)
        expectEqual(none.whisperModel, c.whisperModel, "nothing detected → English model")
        expectEqual(none.language, "en")

        let en = PostProcessor.detectedConfig(
            c, detected: LanguageDetector.Detection(code: "en", confidence: 0.9))
        expectEqual(en.whisperModel, c.whisperModel, "English stays on the fast .en model")
        expectEqual(en.language, "en")

        let ru = PostProcessor.detectedConfig(
            c, detected: LanguageDetector.Detection(code: "ru", confidence: 0.9))
        expectEqual(ru.whisperModel, c.multilingualModel, "other languages need the multilingual model")
        expectEqual(ru.language, "ru")
    }
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift run HearingAidTests`
Expected: compile error `type 'PostProcessor' has no member 'detectedConfig'`.

- [ ] **Step 3: Add `detectedConfig`**

Add to `PostProcessor`, directly after `effectiveConfig(_:language:)`:

```swift
    /// The config a detection result calls for. English — or no confident
    /// answer — keeps the fast `.en` model; anything else gets the
    /// multilingual model in that language, exactly as a `--language` override.
    public static func detectedConfig(_ config: Config,
                                      detected: LanguageDetector.Detection?) -> Config {
        guard let detected, detected.code != "en" else {
            var c = config
            c.language = "en"
            return c
        }
        return effectiveConfig(config, language: detected.code)
    }
```

- [ ] **Step 4: Split `transcribe` into prepare + transcribe**

Replace the whole `private func transcribe(folder:tag:source:transcriber:)` with these two functions:

```swift
    /// The track's 16 kHz whisper input: reused when an earlier run left a
    /// complete one, regenerated otherwise.
    private func prepare16k(folder: URL, tag: String, source: Source) throws -> URL {
        let wav16 = folder.appendingPathComponent("\(tag).16k.wav")
        if PostProcessor.isUsable16k(wav16, matching: source.url) {
            log("\(tag): reusing \(wav16.lastPathComponent)")
        } else {
            try? FileManager.default.removeItem(at: wav16)
            log("\(tag): downsampling \(source.url.lastPathComponent) → 16 kHz")
            try AudioProcessing.downsampleToWhisperWav(source: source.url, dest: wav16)
        }
        return wav16
    }

    private func transcribe(folder: URL, tag: String, wav16: URL,
                            transcriber: Transcriber) throws -> [Segment] {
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
```

- [ ] **Step 5: Reorder `process`**

In `process(folder:startedAt:)`, replace everything from `let transcriber = Transcriber(` through the closing `}` of the `for tag in layout.tags { ... transcribe ... }` loop (i.e. up to but not including `let header = ...`) with:

```swift
        // Phase 1: every track's 16 kHz wav — detection needs them all before
        // any transcription starts.
        var sources: [String: Source] = [:]
        var wavs16: [String: URL] = [:]
        for tag in layout.tags {
            guard let source = PostProcessor.resolveSource(folder: folder, tag: tag) else {
                throw PostProcessorError.noAudio(tag)
            }
            sources[tag] = source
            wavs16[tag] = try prepare16k(folder: folder, tag: tag, source: source)
        }

        // Phase 2: the language. Only when nothing chose one explicitly.
        let detectionRan = language == nil && config.language == "auto"
        var detected: LanguageDetector.Detection?
        let used: Config
        if detectionRan {
            log("detecting language")
            detected = LanguageDetector(config: config, log: log)
                .detect(wavs: layout.tags.compactMap { wavs16[$0] })
            if let detected {
                log("language: \(detected.code) (confidence "
                    + String(format: "%.2f", detected.confidence) + ")")
            } else {
                log("language: none detected — transcribing as English")
            }
            used = PostProcessor.detectedConfig(config, detected: detected)
        } else {
            used = PostProcessor.effectiveConfig(config, language: language)
        }

        // Phase 3: transcribe every track in that language.
        let transcriber = Transcriber(config: used)
        var segments: [String: [Segment]] = [:]
        for tag in layout.tags {
            segments[tag] = try transcribe(folder: folder, tag: tag, wav16: wavs16[tag]!,
                                           transcriber: transcriber)
        }
```

Then change the `writeMeta` call further down to:

```swift
        try writeMeta(folder: folder, startedAt: startedAt, layout: layout, used: used,
                      detectionRan: detectionRan, detected: detected)
```

- [ ] **Step 6: Record detection in meta**

Replace the whole `private func writeMeta(...)` with:

```swift
    private func writeMeta(folder: URL, startedAt: Date, layout: RecordingFolder.Layout,
                           used: Config, detectionRan: Bool,
                           detected: LanguageDetector.Detection?) throws {
        // Records what the run actually used, not what the config holds — the
        // two differ whenever an override or a detection swapped the model.
        var meta: [String: Any] = [
            "start": ISO8601DateFormatter().string(from: startedAt),
            "model": used.whisperModel,
            "language": used.language,
            "tracks": layout.tags,
        ]
        if detectionRan {
            meta["detectedLanguage"] = detected.map {
                ["code": $0.code, "confidence": ($0.confidence * 100).rounded() / 100] as [String: Any]
            } ?? ["code": NSNull()]
        }
        let data = try JSONSerialization.data(withJSONObject: meta,
                                              options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appendingPathComponent(
            PostProcessor.metaName(language: language)))
    }
```

- [ ] **Step 7: Run tests**

Run: `swift build && swift run HearingAidTests`
Expected: `N/N checks passed`, no `FAIL` lines.

- [ ] **Step 8: Commit**

```bash
git add Sources/HearingAidCore/PostProcessor.swift Sources/HearingAidTests/PostProcessorTests.swift
git commit -m "feat: detect the recording's language before transcribing"
```

---

### Task 5: README

**Files:**
- Modify: `README.md`

- [ ] **Step 1: Requirements paragraph**

Replace

```markdown
The default config expects an English-only model (`ggml-base.en.bin`). The
`--language` flag additionally needs a multilingual model
(`ggml-large-v3-turbo.bin`); an `.en` model would silently transcribe other
languages as English.
```

with

```markdown
The default config expects an English-only model (`ggml-base.en.bin`) plus a
multilingual model (`ggml-large-v3-turbo.bin`), used for language detection,
non-English recordings, and the `--language` flag. Without the multilingual
model everything is transcribed as English — an `.en` model silently turns
other languages into English.
```

- [ ] **Step 2: New section before "### Transcribing in another language"**

Insert directly above the `### Transcribing in another language` heading:

```markdown
### Language detection

With `"language": "auto"` (the default), each recording's language is detected
before transcription. Up to five 30-second windows are sampled from each track
and checked with the multilingual model; answers below 50% confidence (silence
lands around 35%) are ignored, and the language with the most confidence
overall wins. English stays on the fast `.en` model; anything else is
transcribed with the multilingual model in that language. If nothing is
confident, or the multilingual model is missing, it falls back to English.

Detection adds roughly 15–20 seconds. `meta.json` records the result under
`detectedLanguage`. Set `language` to a code such as `"en"` to skip it.

```

- [ ] **Step 3: Commit**

```bash
git add README.md
git commit -m "docs: document language detection"
```

---

### Task 6: Manual verification with real whisper

Never re-process an original recording folder in place: `process` on an explicit folder overwrites its `transcript.md`. Work on copies.

- [ ] **Step 1: Pick and copy recordings**

```bash
ls ~/Recordings
S=<scratchpad>/lang-check && mkdir -p "$S"
cp -R ~/Recordings/<english-folder> "$S/en"
cp -R ~/Recordings/<russian-folder> "$S/ru"      # if one exists
rm "$S"/*/transcript*.md "$S"/*/meta*.json
```

If no non-English recording exists, stop and ask the user for one — `whisper.cpp/samples` only has English.

- [ ] **Step 2: Run**

```bash
swift run hearingaid process "$S/en" "$S/ru"
```

Expected log lines: `detecting language`, then `language: en (confidence 0.9x)` for the English folder and `language: ru (confidence 0.xx)` for the Russian one.

- [ ] **Step 3: Check outputs**

```bash
cat "$S/en/meta.json"   # model …ggml-base.en.bin, language en, detectedLanguage.code en
cat "$S/ru/meta.json"   # model …ggml-large-v3-turbo.bin, language ru, detectedLanguage.code ru
head "$S/ru/transcript.md"   # Cyrillic text
```
