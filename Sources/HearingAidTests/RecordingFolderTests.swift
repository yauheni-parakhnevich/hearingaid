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
