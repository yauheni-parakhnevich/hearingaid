import Foundation

public enum SampleRateFixError: Error, CustomStringConvertible {
    case notWav(String)

    public var description: String {
        switch self {
        case .notWav(let why): return "not a patchable wav: \(why)"
        }
    }
}

/// Repairs wav files whose header sample rate disagrees with the rate the
/// device actually ran at. A Bluetooth headset dropping to HFP mid-setup makes
/// the tap deliver 16/24 kHz frames under a header claiming 48 kHz, so the
/// track plays 2–3× fast. The frame count over wall-clock time is ground truth
/// for the real rate, whatever Core Audio properties claimed.
public enum SampleRateFix {
    /// Rates a capture device plausibly runs at; a wall-clock measurement is
    /// only trusted when it lands on one of these.
    static let standardRates: [Double] = [8000, 11025, 16000, 22050, 24000,
                                          32000, 44100, 48000, 88200, 96000]

    /// The rate the file should have been written at, or `nil` when the header
    /// needs no fixing. `nil` also when the evidence is too thin (short
    /// recording) or ambiguous (a mid-recording rate change averages between
    /// standard rates — patching one rate over mixed content would be wrong).
    public static func inferredRate(frames: Int64, elapsed: TimeInterval,
                                    headerRate: Double) -> Double? {
        guard frames > 0, elapsed >= 10, headerRate > 0 else { return nil }
        let measured = Double(frames) / elapsed
        guard abs(measured - headerRate) / headerRate > 0.02 else { return nil }
        guard let snapped = standardRates.min(by: { abs($0 - measured) < abs($1 - measured) }),
              abs(snapped - measured) / snapped <= 0.02,
              snapped != headerRate
        else { return nil }
        return snapped
    }

    /// Rewrites the fmt chunk's sample rate (and derived byte rate) in place.
    /// Patches 8 bytes via FileHandle rather than rewriting the file — raw
    /// captures run to gigabytes.
    public static func patchWavSampleRate(url: URL, to rate: Double) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: 1 << 16) ?? Data()
        guard head.count >= 12,
              head[0..<4].elementsEqual("RIFF".utf8),
              head[8..<12].elementsEqual("WAVE".utf8)
        else { throw SampleRateFixError.notWav("missing RIFF/WAVE header") }

        var offset = 12
        while offset + 8 <= head.count {
            let size = Int(readU32(head, offset + 4))
            let payload = offset + 8
            if head[offset..<offset + 4].elementsEqual("fmt ".utf8) {
                guard size >= 16, payload + 16 <= head.count else {
                    throw SampleRateFixError.notWav("fmt chunk too small")
                }
                let blockAlign = UInt32(readU16(head, payload + 12))
                var fields = (UInt32(rate).littleEndian,
                              (UInt32(rate) * blockAlign).littleEndian)
                try handle.seek(toOffset: UInt64(payload + 4))
                try handle.write(contentsOf: withUnsafeBytes(of: &fields) { Data($0) })
                return
            }
            offset = payload + size + (size & 1)   // chunks are word-aligned
        }
        throw SampleRateFixError.notWav("no fmt chunk in the first 64 KB")
    }

    private static func readU16(_ d: Data, _ i: Int) -> UInt16 {
        UInt16(d[i]) | UInt16(d[i + 1]) << 8
    }

    private static func readU32(_ d: Data, _ i: Int) -> UInt32 {
        UInt32(readU16(d, i)) | UInt32(readU16(d, i + 2)) << 16
    }
}
