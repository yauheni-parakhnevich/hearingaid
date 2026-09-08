import Foundation

public enum WavRepairError: Error, CustomStringConvertible {
    case notWav(String)
    case tooLarge(Int64)

    public var description: String {
        switch self {
        case .notWav(let why): return "not a repairable wav: \(why)"
        case .tooLarge(let bytes):
            return "\(bytes) bytes of audio overflow the 32-bit wav size fields"
        }
    }
}

/// Repairs wav files whose RIFF and `data` sizes were never filled in.
/// `AVAudioFile` writes both as zero when it creates the file and patches them
/// only on close, so a capture whose process dies — crash, logout, SIGKILL —
/// leaves gigabytes of samples behind a header claiming the file is empty.
/// Core Audio then reports zero frames and every read of it fails with -50.
/// `process` exists to recover exactly those folders, so it has to put the
/// sizes back before anything tries to read the audio.
public enum WavRepair {
    /// Fills the size fields in from the bytes actually on disk. Returns the
    /// audio byte count recovered, or `nil` when the header is already complete
    /// or holds no samples — in both of those cases nothing is written.
    /// Patches 8 bytes via `FileHandle` rather than rewriting the file — raw
    /// captures run to gigabytes.
    @discardableResult
    public static func repairIfUnfinalized(url: URL) throws -> Int64? {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: 1 << 16) ?? Data()
        guard head.count >= 12,
              head[0..<4].elementsEqual("RIFF".utf8),
              head[8..<12].elementsEqual("WAVE".utf8)
        else { throw WavRepairError.notWav("missing RIFF/WAVE header") }

        // Frames are only whole at multiples of the fmt chunk's block align, so
        // the walk has to pass fmt before it reaches data — which it does, wav
        // requires that order.
        var blockAlign = 0
        var offset = 12
        while offset + 8 <= head.count {
            let size = Int(readU32(head, offset + 4))
            let payload = offset + 8
            if head[offset..<offset + 4].elementsEqual("fmt ".utf8) {
                guard size >= 16, payload + 16 <= head.count else {
                    throw WavRepairError.notWav("fmt chunk too small")
                }
                blockAlign = Int(readU16(head, payload + 12))
            }
            if head[offset..<offset + 4].elementsEqual("data".utf8) {
                guard size == 0 else { return nil }   // already finalized
                return try fillSizes(handle: handle, payload: payload, blockAlign: blockAlign)
            }
            offset = payload + size + (size & 1)   // chunks are word-aligned
        }
        throw WavRepairError.notWav("no data chunk in the first 64 KB")
    }

    /// Writes the recovered `data` size and the matching RIFF size.
    private static func fillSizes(handle: FileHandle, payload: Int,
                                  blockAlign: Int) throws -> Int64? {
        let available = Int64(try handle.seekToEnd()) - Int64(payload)
        // A partial trailing frame is whatever the kernel flushed mid-write;
        // rounding down drops it rather than letting it read as a click.
        let align = Int64(max(blockAlign, 1))
        let usable = available - available % align
        guard usable > 0 else { return nil }   // died before the first frame
        guard usable <= Int64(UInt32.max) - Int64(payload) else {
            throw WavRepairError.tooLarge(usable)
        }
        try write(handle, u32: UInt32(usable), at: UInt64(payload - 4))
        try write(handle, u32: UInt32(Int64(payload) + usable - 8), at: 4)
        return usable
    }

    private static func write(_ handle: FileHandle, u32: UInt32, at offset: UInt64) throws {
        var value = u32.littleEndian
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: withUnsafeBytes(of: &value) { Data($0) })
    }

    private static func readU16(_ d: Data, _ i: Int) -> UInt16 {
        UInt16(d[i]) | UInt16(d[i + 1]) << 8
    }

    private static func readU32(_ d: Data, _ i: Int) -> UInt32 {
        UInt32(readU16(d, i)) | UInt32(readU16(d, i + 2)) << 16
    }
}
