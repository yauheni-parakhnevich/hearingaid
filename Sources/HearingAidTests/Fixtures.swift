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

/// Creates `name` under `base` containing a placeholder for each entry in `files`.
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

/// Rewinds a wav's RIFF and `data` sizes to zero, reproducing the header
/// `AVAudioFile` leaves behind when its process is killed before the file is
/// closed. Returns the data chunk's payload offset and the audio bytes on disk.
@discardableResult
func unfinalizeWav(_ url: URL) throws -> (payload: Int, audioBytes: Int64) {
    struct NoDataChunk: Error {}
    let handle = try FileHandle(forUpdating: url)
    defer { try? handle.close() }
    let head = try handle.read(upToCount: 1 << 16) ?? Data()
    var offset = 12
    while offset + 8 <= head.count {
        let size = Int(UInt32(head[offset + 4]) | UInt32(head[offset + 5]) << 8
                       | UInt32(head[offset + 6]) << 16 | UInt32(head[offset + 7]) << 24)
        let payload = offset + 8
        if head[offset..<offset + 4].elementsEqual("data".utf8) {
            let end = Int64(try handle.seekToEnd())
            var zero = UInt32(0).littleEndian
            try handle.seek(toOffset: UInt64(payload - 4))
            try handle.write(contentsOf: withUnsafeBytes(of: &zero) { Data($0) })
            var riff = UInt32(payload - 8).littleEndian
            try handle.seek(toOffset: 4)
            try handle.write(contentsOf: withUnsafeBytes(of: &riff) { Data($0) })
            return (payload, end - Int64(payload))
        }
        offset = payload + size + (size & 1)
    }
    throw NoDataChunk()
}
