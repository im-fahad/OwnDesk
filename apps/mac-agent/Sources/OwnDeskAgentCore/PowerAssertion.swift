import Foundation
import IOKit.pwr_mgt

/// What a session needs of this Mac's power management. Injected so tests leave it alone.
public protocol PowerControl: AnyObject, Sendable {
    /// Wakes the display if it is off, and keeps it on until `release`.
    func acquire()
    func release()
}

/// Keeps the display and system awake while a remote session is active (spec section 18).
public final class PowerAssertion: PowerControl, @unchecked Sendable {
    private var id: IOPMAssertionID = 0
    private var wakeId: IOPMAssertionID = 0
    private var active = false
    private let lock = NSLock()

    public init() {}

    public func acquire() {
        lock.lock(); defer { lock.unlock() }
        guard !active else { return }
        let reason = "OwnDesk remote session"
        // Keeping a display awake does not wake one that is already off, and one that is off has
        // nothing to capture. Someone taking control is someone using this Mac, so say that.
        let woke = IOPMAssertionDeclareUserActivity(reason as CFString, kIOPMUserActiveLocal, &wakeId)
        if woke != kIOReturnSuccess { Log.agent.warning("could not wake the display: \(woke)") }
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &id
        )
        active = result == kIOReturnSuccess
        if !active { Log.agent.warning("power assertion failed: \(result)") }
    }

    public func release() {
        lock.lock(); defer { lock.unlock() }
        if wakeId != 0 { IOPMAssertionRelease(wakeId); wakeId = 0 }
        guard active else { return }
        IOPMAssertionRelease(id)
        active = false
    }

    deinit { release() }
}
