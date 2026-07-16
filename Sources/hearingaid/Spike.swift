import ArgumentParser
import AVFoundation
import CoreAudio
import Foundation

// System-audio capture authorization via the private TCC SPI (same approach as
// insidegui/AudioCap). Core Audio taps return silent buffers when unauthorized
// without any error, so we must check/request explicitly. Service string is
// "kTCCServiceAudioCapture" (tccutil alias: SystemAudioCaptureRequests).
enum SystemAudioPermission {
    nonisolated(unsafe) private static let handle = dlopen(
        "/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    private typealias PreflightFn = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias RequestFn = @convention(c) (CFString, CFDictionary?, @escaping (Bool) -> Void) -> Void
    nonisolated(unsafe) private static let service = "kTCCServiceAudioCapture" as CFString

    /// 0 = authorized, 1 = denied, 2 = not determined, negative = SPI unavailable.
    static func preflight() -> Int {
        guard let handle, let sym = dlsym(handle, "TCCAccessPreflight") else { return -1 }
        return unsafeBitCast(sym, to: PreflightFn.self)(service, nil)
    }

    /// Triggers the system prompt (if a responsible identity exists). Blocks for the answer.
    static func request() -> Bool {
        guard let handle, let sym = dlsym(handle, "TCCAccessRequest") else { return false }
        let fn = unsafeBitCast(sym, to: RequestFn.self)
        let sem = DispatchSemaphore(value: 0)
        var granted = false
        fn(service, nil) { g in granted = g; sem.signal() }
        sem.wait()
        return granted
    }
}

// Reference-counted holder so the realtime IOProc block can accumulate
// diagnostics + write to the file without tripping Swift's value-capture rules.
final class TapBox {
    var callbacks = 0
    var frames: Int64 = 0
    var peak: Float = 0
    var lastError = ""
    let file: AVAudioFile
    let format: AVAudioFormat
    init(file: AVAudioFile, format: AVAudioFormat) { self.file = file; self.format = format }
}

struct Spike: ParsableCommand {
    func run() throws {
        // When launched via LaunchServices (`open`), stdout is detached. Redirect
        // both stdout and stderr to a log file so results are observable.
        let logPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("hearingaid-spike.log").path
        freopen(logPath, "w", stdout)
        dup2(fileno(stdout), fileno(stderr))
        setvbuf(stdout, nil, _IONBF, 0)

        // System-audio authorization: measure, then request (fires the prompt).
        print("audioCapture preflight(before)=\(SystemAudioPermission.preflight())  (0=authorized 1=denied 2=notDetermined)")
        let granted = SystemAudioPermission.request()
        print("audioCapture request granted=\(granted)")
        print("audioCapture preflight(after)=\(SystemAudioPermission.preflight())")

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
        // The aggregate device needs a running clock. Give it the default output
        // device as its main sub-device (per Apple's tap sample / AudioCap) so the
        // IOProc actually fires.
        let outputUID = Self.defaultOutputDeviceUID()
        print("defaultOutputDeviceUID=\(outputUID ?? "nil")")

        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted
        var tapID = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(tapDesc, &tapID)
        print("CreateProcessTap status=\(status) tapID=\(tapID)")

        var aggDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "hearingaid-spike-agg",
            kAudioAggregateDeviceUIDKey: "com.hearingaid.spike.agg",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [ kAudioSubTapDriftCompensationKey: true,
                  kAudioSubTapUIDKey: tapDesc.uuid.uuidString ],
            ],
        ]
        if let outputUID {
            aggDict[kAudioAggregateDeviceMainSubDeviceKey] = outputUID
            aggDict[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputUID]]
        }
        var aggID = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &aggID)
        print("CreateAggregateDevice status=\(status) aggID=\(aggID)")

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput, mElement: 0)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let fmtStatus = AudioObjectGetPropertyData(aggID, &addr, 0, nil, &size, &asbd)
        print("streamFormat status=\(fmtStatus) sampleRate=\(asbd.mSampleRate) channels=\(asbd.mChannelsPerFrame) formatFlags=\(asbd.mFormatFlags)")

        guard let sysFormat = AVAudioFormat(streamDescription: &asbd) else {
            print("ERROR: could not build AVAudioFormat from tap ASBD")
            return
        }
        // Force the file's processing format to match the tap's interleaved float32
        // layout; otherwise ExtAudioFileWrite rejects the buffer with paramErr (-50).
        let sysFile = try AVAudioFile(
            forWriting: sysURL,
            settings: sysFormat.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: true)
        let box = TapBox(file: sysFile, format: sysFormat)

        var procID: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil) { _, inInputData, _, _, _ in
            box.callbacks += 1
            guard let buf = AVAudioPCMBuffer(pcmFormat: box.format, bufferListNoCopy: inInputData, deallocator: nil) else {
                box.lastError = "buffer init nil"
                return
            }
            box.frames += Int64(buf.frameLength)
            if let ptr = buf.audioBufferList.pointee.mBuffers.mData {
                let count = Int(buf.audioBufferList.pointee.mBuffers.mDataByteSize) / MemoryLayout<Float>.size
                let samples = ptr.assumingMemoryBound(to: Float.self)
                var localMax: Float = 0
                for i in 0..<count { localMax = max(localMax, abs(samples[i])) }
                box.peak = max(box.peak, localMax)
            }
            do { try box.file.write(from: buf) } catch { box.lastError = "\(error)" }
        }
        print("CreateIOProcID status=\(status)")
        let startStatus = AudioDeviceStart(aggID, procID)
        print("AudioDeviceStart status=\(startStatus)")

        print("Recording 10s — SPEAK into the mic and PLAY audio now...")
        Thread.sleep(forTimeInterval: 10)

        AudioDeviceStop(aggID, procID)
        if let procID { AudioDeviceDestroyIOProcID(aggID, procID) }
        AudioHardwareDestroyAggregateDevice(aggID)
        AudioHardwareDestroyProcessTap(tapID)
        input.removeTap(onBus: 0)
        engine.stop()

        print("--- DIAGNOSTICS ---")
        print("IOProc callbacks=\(box.callbacks) framesReceived=\(box.frames) peakAmplitude=\(box.peak) lastError=\(box.lastError.isEmpty ? "none" : box.lastError)")
        print("sysFile framesWritten=\(sysFile.length)")
        print("Wrote:\n  \(micURL.path)\n  \(sysURL.path)")
    }

    /// UID of the current default system output device, used as the aggregate's clock.
    static func defaultOutputDeviceUID() -> String? {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }

        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var uid: CFString = "" as CFString
        var uidSize = UInt32(MemoryLayout<CFString>.size)
        status = withUnsafeMutablePointer(to: &uid) {
            AudioObjectGetPropertyData(deviceID, &uidAddr, 0, nil, &uidSize, $0)
        }
        guard status == noErr else { return nil }
        return uid as String
    }
}
