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
