import AVFoundation
import CoreAudio
import Foundation

public enum SystemCaptureError: Error {
    case tapCreationFailed(OSStatus)
    case aggregateFailed(OSStatus)
    case formatUnavailable
}

/// Records all system audio output to a WAV file via a Core Audio process tap.
/// Requires system-audio authorization (see `SystemAudioPermission`); an
/// unauthorized tap silently yields all-zero buffers. The aggregate device
/// includes the default output device as its clock, and the output file is
/// interleaved float32 to match the tap's format (validated in the spike).
public final class SystemCapture {
    private let url: URL
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var file: AVAudioFile?

    public init(url: URL) { self.url = url }

    public func start() throws {
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted
        var status = AudioHardwareCreateProcessTap(tapDesc, &tapID)
        guard status == noErr else { throw SystemCaptureError.tapCreationFailed(status) }

        var aggDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "hearingaid-agg",
            kAudioAggregateDeviceUIDKey: "com.hearingaid.agg",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [ kAudioSubTapDriftCompensationKey: true,
                  kAudioSubTapUIDKey: tapDesc.uuid.uuidString ],
            ],
        ]
        if let outputUID = Self.defaultOutputDeviceUID() {
            aggDict[kAudioAggregateDeviceMainSubDeviceKey] = outputUID
            aggDict[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputUID]]
        }
        status = AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &aggID)
        guard status == noErr else { throw SystemCaptureError.aggregateFailed(status) }

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput, mElement: 0)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(aggID, &addr, 0, nil, &size, &asbd) == noErr,
              let format = AVAudioFormat(streamDescription: &asbd) else {
            throw SystemCaptureError.formatUnavailable
        }
        // Interleaved float32 to match the tap; otherwise ExtAudioFileWrite → -50.
        let file = try AVAudioFile(
            forWriting: url, settings: format.settings,
            commonFormat: .pcmFormatFloat32, interleaved: true)
        self.file = file

        // Capture file + format strongly in the realtime IOProc (the block is not
        // @Sendable). stop() halts the device before these refs are dropped.
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil) { _, inData, _, _, _ in
            guard let buf = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: inData, deallocator: nil)
            else { return }
            try? file.write(from: buf)
        }
        AudioDeviceStart(aggID, procID)
    }

    public func stop() {
        if aggID != kAudioObjectUnknown { AudioDeviceStop(aggID, procID) }
        if let procID, aggID != kAudioObjectUnknown { AudioDeviceDestroyIOProcID(aggID, procID) }
        if aggID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggID) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        aggID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        procID = nil
        file = nil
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
