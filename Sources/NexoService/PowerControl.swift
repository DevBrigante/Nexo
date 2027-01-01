import Dispatch
import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import notify

/// What the service asks of the power management of the Mac.
protocol PowerSystem: Sendable {
    /// Tells on `queue` whether the Mac is plugged in: first right away, then when the source changes.
    func monitorSource(on queue: DispatchQueue, onChange: @escaping @Sendable (_ isPluggedIn: Bool) -> Void)
    /// `nil` when the system refuses.
    func preventIdleSleep() -> IOPMAssertionID?
    func allowIdleSleep(_ assertion: IOPMAssertionID)
}

/// Keeps the Mac from sleeping for lack of use while it is plugged in and a program is in the foreground or a chat
/// works.
/// Only used on the `ServiceCore` queue.
final class PowerControl {
    var isPluggedIn = false
    private let system: any PowerSystem
    private var assertion: IOPMAssertionID?

    init(system: any PowerSystem) {
        self.system = system
    }

    /// Called at every check, so one the system refused is asked for again at the next.
    func update(isBusy: Bool) {
        if isBusy, isPluggedIn {
            if assertion == nil { assertion = system.preventIdleSleep() }
        } else if let held = assertion {
            system.allowIdleSleep(held)
            assertion = nil
        }
    }
}

struct MacPower: PowerSystem {
    /// Any program on the Mac can read it: no program name, folder or terminal text here.
    static let assertionName = "Nexo: programa em uso"

    /// For the tests, which cannot depend on where the Mac is plugged.
    var assumesPluggedIn = false

    func monitorSource(on queue: DispatchQueue, onChange: @escaping @Sendable (_ isPluggedIn: Bool) -> Void) {
        if assumesPluggedIn { return queue.async { onChange(true) } }
        // Registers before the first reading, so that no change is lost between the two.
        var registration: Int32 = 0
        let status = notify_register_dispatch(kIOPSNotifyPowerSource, &registration, queue) { _ in
            onChange(Self.isPluggedIn(Self.readSources()))
        }
        // Without the notice, the Mac would be kept awake after going to battery.
        guard status == NOTIFY_STATUS_OK else { return }
        queue.async { onChange(Self.isPluggedIn(Self.readSources())) }
    }

    /// No source at all is a Mac without a battery. A UPS feeding the Mac is a source on battery.
    static func isPluggedIn(_ sources: [[String: Any]]?) -> Bool {
        sources?.allSatisfy { $0[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue } ?? false
    }

    /// `nil` when the system does not allow reading.
    private static func readSources() -> [[String: Any]]? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        // One that cannot be read has no state, and so does not count as plugged in.
        return list.map { IOPSGetPowerSourceDescription(snapshot, $0)?.takeUnretainedValue() as? [String: Any] ?? [:] }
    }

    func preventIdleSleep() -> IOPMAssertionID? {
        var assertion = IOPMAssertionID(kIOPMNullAssertionID)
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
            Self.assertionName as CFString, &assertion
        )
        return status == kIOReturnSuccess ? assertion : nil
    }

    func allowIdleSleep(_ assertion: IOPMAssertionID) {
        IOPMAssertionRelease(assertion)
    }
}
