import ArgumentParser
import AVFoundation
import CoreAudio
import Foundation

struct Spike: ParsableCommand {
    func run() throws {
        let dir = FileManager.default.temporaryDirectory
        let micURL = dir.appendingPathComponent("spike-mic.wav")
        let sysURL = dir.appendingPathComponent("spike-sys.wav")

        // --- Mic via AVAudioEngine ---
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let micFormat = input.outputFormat(forBus: 0)
        let micFile = try AVAudioFile(forWriting: micURL, settings: micFormat.settings)
        input.installTap(onBus: 0, bufferSize: 4096, format: micFormat) { buf, _ in
            try? micFile.write(from: buf)
        }
        try engine.start()

        // --- System audio via Core Audio process tap ---
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted
        var tapID = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(tapDesc, &tapID)
        print("AudioHardwareCreateProcessTap status=\(status) tapID=\(tapID)")

        let aggDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "recorder-spike-agg",
            kAudioAggregateDeviceUIDKey: "com.recorder.spike.agg",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapListKey: [
                [ kAudioSubTapUIDKey: tapDesc.uuid.uuidString ]
            ],
        ]
        var aggID = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &aggID)
        print("AudioHardwareCreateAggregateDevice status=\(status) aggID=\(aggID)")

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput, mElement: 0)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioObjectGetPropertyData(aggID, &addr, 0, nil, &size, &asbd)
        print("tap ASBD sampleRate=\(asbd.mSampleRate) channels=\(asbd.mChannelsPerFrame)")

        let sysFormat = AVAudioFormat(streamDescription: &asbd)!
        let sysFile = try AVAudioFile(forWriting: sysURL, settings: sysFormat.settings)

        var procID: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil) {
            _, inInputData, _, _, _ in
            guard let buf = AVAudioPCMBuffer(pcmFormat: sysFormat, bufferListNoCopy: inInputData, deallocator: nil) else { return }
            try? sysFile.write(from: buf)
        }
        print("AudioDeviceCreateIOProcIDWithBlock status=\(status)")
        AudioDeviceStart(aggID, procID)

        print("Recording 10s — SPEAK into the mic and PLAY audio now...")
        Thread.sleep(forTimeInterval: 10)

        AudioDeviceStop(aggID, procID)
        if let procID { AudioDeviceDestroyIOProcID(aggID, procID) }
        AudioHardwareDestroyAggregateDevice(aggID)
        AudioHardwareDestroyProcessTap(tapID)
        input.removeTap(onBus: 0)
        engine.stop()

        print("Wrote:\n  \(micURL.path)\n  \(sysURL.path)")
    }
}
