import AVFoundation
import Foundation
import HearingAidCore

/// A tone buffer in the given format — real signal, so conversion output can be
/// distinguished from silence.
private func toneBuffer(rate: Double, channels: AVAudioChannelCount,
                        seconds: Double) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                               channels: channels, interleaved: false)!
    let frames = AVAudioFrameCount(rate * seconds)
    let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buf.frameLength = frames
    for ch in 0..<Int(channels) {
        let data = buf.floatChannelData![ch]
        for i in 0..<Int(frames) {
            data[i] = sinf(Float(i) * 2 * .pi * 440 / Float(rate)) * 0.5
        }
    }
    return buf
}

private func fileSeconds(_ url: URL) throws -> (rate: Double, channels: AVAudioChannelCount, seconds: Double) {
    let read = try AVAudioFile(forReading: url)
    let rate = read.processingFormat.sampleRate
    return (rate, read.processingFormat.channelCount, Double(read.length) / rate)
}

func rateAdaptingWriterTests() {
    suite("RateAdaptingWriter") {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Same-format buffers pass straight through.
        let sameURL = dir.appendingPathComponent("same.wav")
        let mono16k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000,
                                    channels: 1, interleaved: false)!
        let same = try RateAdaptingWriter(url: sameURL, format: mono16k)
        try same.write(toneBuffer(rate: 16000, channels: 1, seconds: 1))
        same.close()
        let sameInfo = try fileSeconds(sameURL)
        expectEqual(sameInfo.rate, 16000, "file stays 16 kHz")
        expect(abs(sameInfo.seconds - 1.0) < 0.01, "1 s in, 1 s out — got \(sameInfo.seconds)")

        // A mid-recording rate change (16 kHz HFP → 48 kHz built-in) keeps
        // wall-clock duration: 1 s at each rate = that many seconds in the file.
        let changeURL = dir.appendingPathComponent("ratechange.wav")
        let change = try RateAdaptingWriter(url: changeURL, format: mono16k)
        try change.write(toneBuffer(rate: 16000, channels: 1, seconds: 1))
        try change.write(toneBuffer(rate: 48000, channels: 1, seconds: 1))
        try change.write(toneBuffer(rate: 48000, channels: 1, seconds: 1))
        change.close()
        let changeInfo = try fileSeconds(changeURL)
        expectEqual(changeInfo.rate, 16000, "file keeps its original rate")
        expect(abs(changeInfo.seconds - 3.0) < 0.05,
               "durations add up across the rate change — got \(changeInfo.seconds)")

        // Channel-count change too (mono headset mic → stereo device).
        let chURL = dir.appendingPathComponent("channels.wav")
        let mono48k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                    channels: 1, interleaved: false)!
        let chWriter = try RateAdaptingWriter(url: chURL, format: mono48k)
        try chWriter.write(toneBuffer(rate: 48000, channels: 2, seconds: 1))
        chWriter.close()
        let chInfo = try fileSeconds(chURL)
        expectEqual(chInfo.channels, 1, "file keeps mono")
        expect(abs(chInfo.seconds - 1.0) < 0.05,
               "stereo buffer lands as 1 s of mono — got \(chInfo.seconds)")
    }
}
