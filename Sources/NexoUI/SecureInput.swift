import Carbon.HIToolbox

/// What macOS offers to keep the keys from the other apps. It counts: each enable needs one disable.
@MainActor
protocol SecureInputSystem {
    /// False when macOS refused, and then nothing was counted.
    func enable() -> Bool
    func disable() -> Bool
}

struct MacSecureInput: SecureInputSystem {
    func enable() -> Bool { EnableSecureEventInput() == noErr }
    func disable() -> Bool { DisableSecureEventInput() == noErr }
}

/// On while a password is being typed here, and never for what is typed in another app. If Nexo dies, macOS turns it off.
@MainActor
final class SecureInput {
    private let system: any SecureInputSystem
    private(set) var isOn = false

    init(system: any SecureInputSystem) {
        self.system = system
    }

    /// Only a change reaches macOS. One it refuses is tried again at the next call.
    func set(_ wanted: Bool) {
        guard wanted != isOn, wanted ? system.enable() : system.disable() else { return }
        isOn = wanted
    }
}
