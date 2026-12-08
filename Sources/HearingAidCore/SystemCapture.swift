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
    private var writer: RateAdaptingWriter?
    private var startedAt: Date?
    private var fileRate: Double = 0
    private var rateListener: AudioObjectPropertyListenerBlock?
    private let rateQueue = DispatchQueue(label: "com.hearingaid.rate")
    /// The rate the device is running at right now; the IOProc reinterprets
    /// incoming buffers with it so a mid-recording HFP flip converts instead of
    /// corrupting. Guarded by `formatLock` (listener thread vs IO thread).
    private var currentFormat: AVAudioFormat?
    private let formatLock = NSLock()

    private let liveTap: LiveTap?

    public init(url: URL, liveTap: LiveTap? = nil) { self.url = url; self.liveTap = liveTap }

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
        guard AudioObjectGetPropertyData(aggID, &addr, 0, nil, &size, &asbd) == noErr else {
            throw SystemCaptureError.formatUnavailable
        }
        // The stream format can lie about the rate: with a Bluetooth headset in
        // HFP the tap delivers 16/24 kHz frames while the format still claims
        // 48 kHz, so the file plays 2–3× fast. The device's nominal rate is the
        // pace IO actually runs at — trust it when the two disagree.
        var nominal = Float64(0)
        var nomAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var nomSize = UInt32(MemoryLayout<Float64>.size)
        if AudioObjectGetPropertyData(aggID, &nomAddr, 0, nil, &nomSize, &nominal) == noErr,
           (8000...192_000).contains(nominal),
           abs(nominal - asbd.mSampleRate) / asbd.mSampleRate > 0.01 {
            warn("stream format claims \(Int(asbd.mSampleRate)) Hz but device runs at "
                 + "\(Int(nominal)) Hz — recording at \(Int(nominal))")
            asbd.mSampleRate = nominal
        }
        guard let format = AVAudioFormat(streamDescription: &asbd) else {
            throw SystemCaptureError.formatUnavailable
        }
        // Interleaved float32 to match the tap; otherwise the write fails with -50.
        let writer = try RateAdaptingWriter(url: url, format: format)
        self.writer = writer
        self.fileRate = format.sampleRate
        self.currentFormat = format
        listenForRateChanges(startingASBD: asbd)

        // Capture writer + self strongly in the IOProc (the block is not
        // @Sendable). stop() halts the device before these refs are dropped.
        // The buffer is declared at whatever rate the device runs at right now;
        // the writer converts it onto the file's fixed rate, so a headset
        // flipping HFP<->A2DP mid-recording no longer corrupts the track.
        // Fed after the writer with the same `buf`, so it carries the
        // device's current rate too. `feed` only copies when someone listens.
        let liveTap = self.liveTap
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil) { [weak self] _, inData, _, _, _ in
            guard let self else { return }
            self.formatLock.lock()
            let liveFormat = self.currentFormat ?? format
            self.formatLock.unlock()
            guard let buf = AVAudioPCMBuffer(pcmFormat: liveFormat, bufferListNoCopy: inData, deallocator: nil)
            else { return }
            try? writer.write(buf)
            liveTap?.feed(buf)
        }
        AudioDeviceStart(aggID, procID)
        startedAt = Date()
    }

    /// Watches the aggregate's nominal rate. When the clock device changes pace
    /// mid-recording (HFP flip), the tap keeps the same byte layout but delivers
    /// frames at the new rate — swap the interpretation the IOProc uses.
    private func listenForRateChanges(startingASBD: AudioStreamBasicDescription) {
        var nomAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let aggID = self.aggID
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            var rate = Float64(0)
            var addr = nomAddr
            var size = UInt32(MemoryLayout<Float64>.size)
            guard AudioObjectGetPropertyData(aggID, &addr, 0, nil, &size, &rate) == noErr,
                  (8000...192_000).contains(rate) else { return }
            var asbd = startingASBD
            asbd.mSampleRate = rate
            guard let newFormat = AVAudioFormat(streamDescription: &asbd) else { return }
            self.formatLock.lock()
            let changed = self.currentFormat?.sampleRate != rate
            self.currentFormat = newFormat
            self.formatLock.unlock()
            if changed {
                self.warn("device rate changed to \(Int(rate)) Hz — converting to \(Int(self.fileRate)) Hz")
            }
        }
        if AudioObjectAddPropertyListenerBlock(aggID, &nomAddr, rateQueue, listener) == noErr {
            rateListener = listener
        }
    }

    public func stop() {
        if aggID != kAudioObjectUnknown { AudioDeviceStop(aggID, procID) }
        if let procID, aggID != kAudioObjectUnknown { AudioDeviceDestroyIOProcID(aggID, procID) }
        if let rateListener, aggID != kAudioObjectUnknown {
            var nomAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(aggID, &nomAddr, rateQueue, rateListener)
        }
        rateListener = nil
        if aggID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggID) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        aggID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        procID = nil
        fixHeaderIfRateLied()
        startedAt = nil
    }

    /// Backstop for the nominal-rate check in `start()` and the live rate
    /// listener: frames written over wall-clock time is ground truth for the
    /// rate the device really ran at. Runs after capture halts, before the
    /// post-processor reads the file.
    private func fixHeaderIfRateLied() {
        guard let writer, let startedAt else { return }
        let frames = writer.length
        let elapsed = Date().timeIntervalSince(startedAt)
        let headerRate = fileRate
        writer.close()
        self.writer = nil   // close before touching the header
        if let rate = SampleRateFix.inferredRate(frames: frames, elapsed: elapsed,
                                                 headerRate: headerRate) {
            do {
                try SampleRateFix.patchWavSampleRate(url: url, to: rate)
                warn("header said \(Int(headerRate)) Hz but device ran at \(Int(rate)) Hz — "
                     + "patched \(url.lastPathComponent)")
            } catch {
                warn("rate mismatch in \(url.lastPathComponent) but patch failed: \(error)")
            }
        } else if elapsed >= 10, headerRate > 0,
                  abs(Double(frames) / elapsed - headerRate) / headerRate > 0.02 {
            warn("\(url.lastPathComponent) frames don't match wall clock or any standard "
                 + "rate — likely a mid-recording rate change; file may play at wrong speed")
        }
    }

    private func warn(_ message: String) {
        FileHandle.standardError.write(Data("system capture: \(message)\n".utf8))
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
