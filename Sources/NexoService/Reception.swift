import Foundation
import NexoProtocol
import Synchronization

/// Where every connection goes first. Only a window of the same build reaches the terminals.
final class Reception: Sendable {
    /// Each one holds a thread until it is over.
    static let maxChecks = 8

    private let core: ServiceCore
    private let gate: StrangerGate
    private let check: PeerCheck
    private let checking = Mutex(0)

    init(core: ServiceCore, gate: StrangerGate, check: PeerCheck) {
        self.core = core
        self.gate = gate
        self.check = check
    }

    /// Takes ownership of the descriptor. Returns when the connection is over.
    func receive(_ descriptor: Int32) async {
        let hasRoom = checking.withLock { count in
            guard count < Self.maxChecks else { return false }
            count += 1
            return true
        }
        guard hasRoom else {
            close(descriptor)
            return
        }
        let result = try? await check.confirmAsService(descriptor)
        checking.withLock { $0 -= 1 }

        guard let result else {
            close(descriptor)
            return
        }
        let channel = Channel(descriptor: descriptor, inputLimit: Frame.windowToServiceLimit)
        switch result {
        case .sameBuild: await core.serve(channel)
        case .other: await gate.serve(channel, at: core)
        }
    }

    /// What a window of another build asks for with `SIGUSR1`, since the socket takes no requests from it. The signal does not
    /// say who sent it, so it ends only what every connection still open found here when it said hello.
    ///
    /// When nothing ended, the window hears why: to look again at what is open is not the same as to make room in the disk.
    func endForReplacement() async -> ServiceCore.ReplacementResult {
        let result = await core.endForReplacement(authorizedBy: { [gate] in gate.snapshots() })
        switch result {
        case .ended: break
        case .notAuthorized: gate.endRefused()
        case .notSaved: gate.endFailed()
        }
        return result
    }
}
