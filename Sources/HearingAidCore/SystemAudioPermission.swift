import Foundation

/// System-audio capture authorization via the private TCC SPI (same approach as
/// insidegui/AudioCap). Core Audio process taps return silent (all-zero) buffers
/// when unauthorized, without surfacing any error, so authorization must be
/// checked/requested explicitly. TCC service: "kTCCServiceAudioCapture"
/// (tccutil alias: SystemAudioCaptureRequests).
///
/// The prompt only appears when the process has a responsible-code identity:
/// a signed .app bundle launched via LaunchServices or a per-user launchd agent.
public enum SystemAudioPermission {
    nonisolated(unsafe) private static let handle = dlopen(
        "/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    private typealias PreflightFn = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias RequestFn = @convention(c) (CFString, CFDictionary?, @escaping (Bool) -> Void) -> Void
    nonisolated(unsafe) private static let service = "kTCCServiceAudioCapture" as CFString

    /// 0 = authorized, 1 = denied, 2 = not determined, negative = SPI unavailable.
    public static func preflight() -> Int {
        guard let handle, let sym = dlsym(handle, "TCCAccessPreflight") else { return -1 }
        return unsafeBitCast(sym, to: PreflightFn.self)(service, nil)
    }

    public static var isAuthorized: Bool { preflight() == 0 }

    /// Triggers the system prompt if a responsible identity exists. Blocks for the answer.
    @discardableResult
    public static func request() -> Bool {
        guard let handle, let sym = dlsym(handle, "TCCAccessRequest") else { return false }
        let fn = unsafeBitCast(sym, to: RequestFn.self)
        let sem = DispatchSemaphore(value: 0)
        var granted = false
        fn(service, nil) { g in granted = g; sem.signal() }
        sem.wait()
        return granted
    }
}
