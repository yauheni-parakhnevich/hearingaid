import AVFoundation
import Foundation
import HearingAidCore

func wavRepairTests() {
    suite("WavRepair.repairIfUnfinalized") {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // A capture killed mid-recording: samples on disk, sizes still zero.
        let killed = dir.appendingPathComponent("killed.wav")
        try writeSilentWav(killed, seconds: 3, sampleRate: 48000)
        let (_, audioBytes) = try unfinalizeWav(killed)
        expectEqual(PostProcessor.duration(of: killed), 0,
                    "precondition: an unfinalized wav reads as empty")

        let recovered = try WavRepair.repairIfUnfinalized(url: killed)
        expect(recovered == audioBytes,
               "recovers every audio byte on disk — got \(String(describing: recovered)), "
               + "expected \(audioBytes)")
        let f = try AVAudioFile(forReading: killed)
        let dur = Double(f.length) / f.processingFormat.sampleRate
        expect(abs(dur - 3) < 0.01, "3 s of samples readable again, got \(dur)")

        // Re-running `process` on a folder must not touch an already-good header.
        let second = try WavRepair.repairIfUnfinalized(url: killed)
        expect(second == nil, "a finalized header is left alone")

        // A properly closed file is never rewritten.
        let healthy = dir.appendingPathComponent("healthy.wav")
        try writeSilentWav(healthy, seconds: 1, sampleRate: 48000)
        let before = try Data(contentsOf: healthy)
        let untouched = try WavRepair.repairIfUnfinalized(url: healthy)
        expect(untouched == nil, "healthy wav needs no repair")
        expect(try Data(contentsOf: healthy) == before, "healthy wav left byte-identical")

        // Died between opening the file and the first frame: nothing to recover.
        let empty = dir.appendingPathComponent("empty.wav")
        try writeSilentWav(empty, seconds: 1, sampleRate: 48000)
        let (payload, _) = try unfinalizeWav(empty)
        let eh = try FileHandle(forUpdating: empty)
        try eh.truncate(atOffset: UInt64(payload))
        try eh.close()
        let nothing = try WavRepair.repairIfUnfinalized(url: empty)
        expect(nothing == nil, "no samples on disk — nothing to recover")

        // Killed mid-frame: the trailing partial frame is dropped, not kept as noise.
        let partial = dir.appendingPathComponent("partial.wav")
        try writeSilentWav(partial, seconds: 1, sampleRate: 48000)
        let (_, wholeBytes) = try unfinalizeWav(partial)
        let ph = try FileHandle(forUpdating: partial)
        try ph.seekToEnd()
        try ph.write(contentsOf: Data([0x7f]))   // half an Int16 frame
        try ph.close()
        let aligned = try WavRepair.repairIfUnfinalized(url: partial)
        expect(aligned == wholeBytes,
               "trailing partial frame dropped — got \(String(describing: aligned)), "
               + "expected \(wholeBytes)")

        // Not a wav — must throw rather than write sizes into an unknown format.
        let junk = dir.appendingPathComponent("junk.wav")
        try Data("this is not a riff file at all".utf8).write(to: junk)
        do {
            _ = try WavRepair.repairIfUnfinalized(url: junk)
            expect(false, "repairing junk should throw")
        } catch {}

        do {
            _ = try WavRepair.repairIfUnfinalized(url: dir.appendingPathComponent("missing.wav"))
            expect(false, "repairing a missing file should throw")
        } catch {}
    }
}
