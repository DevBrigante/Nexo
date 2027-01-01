import CNexoPosix
import Foundation
import NexoProtocol

/// The shells and the chats of a service as the system lists them, for a window that is of another build: the service tells it
/// nothing.
public enum RunningShells {
    /// Above the most terminals a service opens.
    private static let capacity: Int32 = 1024

    /// The same `hello` would answer, from the oldest to the newest. Throws when the system does not tell, which is never the
    /// same as nothing open: without shells the service ends with no question.
    public static func of(service: pid_t) throws(NexoError) -> [HelloResponse.Summary] {
        try of(service: service, parent: nexo_parent)
    }

    /// `parent` is only for tests.
    static func of(service: pid_t, parent: (pid_t) -> pid_t) throws(NexoError) -> [HelloResponse.Summary] {
        var children = [pid_t](repeating: 0, count: Int(capacity))
        let count = nexo_children(service, &children, capacity)
        guard count >= 0 else { throw .serviceUnavailable }
        let name = accountShell()
        var shells: [HelloResponse.Summary] = []
        for shell in children.prefix(Int(count)).sorted() where !isHelper(shell, of: service) {
            let chat = chat(keptBy: shell)
            var foreground = Foreground.shell
            if chat == nil {
                foreground = Foreground.read(shell: shell, openedAs: name) { nexo_foreground_group_of(shell) }
                if foreground == .shell { foreground = .background(of: shell, waiting: true) }
            }
            let folder = folder(of: shell)
            let parent = parent(shell)
            if parent < 0, errno != ESRCH { throw .serviceUnavailable }
            // It has just exited, and is not open anymore.
            guard parent == service else { continue }
            if let chat {
                shells.append(chat)
                continue
            }
            switch foreground {
            case .shell: shells.append(.init(program: nil, folder: folder))
            case .unknown where nexo_foreground_group_of(shell) <= 0: throw .serviceUnavailable
            case .program(let name, _): shells.append(.init(program: name ?? "", folder: folder))
            }
        }
        return shells
    }

    /// The CLI of a chat has no terminal, and a program of Nexo holds it. Whether it is working only the service knows, so it
    /// always counts as something that the end of the service stops. `nil` when this is not that program.
    static func chat(keptBy keeper: pid_t) -> HelloResponse.Summary? {
        guard ProcessRecord.program(of: keeper)?.hasSuffix("/nexo-cli") == true, ProgramName.firstArgument(keeper) == "keep-chat"
        else { return nil }
        var children = [pid_t](repeating: 0, count: 8)
        // It is starting or ending when there is none.
        guard nexo_children(keeper, &children, Int32(children.count)) > 0 else { return .init(program: "", folder: folder(of: keeper)) }
        let name = AgentRecognizer.agent(in: children[0])?.displayName ?? ProgramName.read(children[0])
        return .init(program: name ?? "", folder: folder(of: children[0]))
    }

    /// A program the service runs for itself, such as `git`. Each shell opens a session of its own, and this one stays in the
    /// session of the service. A shell that is still being born also does, but only while it runs the program of the service.
    private static func isHelper(_ child: pid_t, of service: pid_t) -> Bool {
        let session = getsid(service)
        guard session > 0, getsid(child) == session, let name = ProgramName.systemName(child),
              let serviceName = ProgramName.systemName(service)
        else { return false }
        return name != serviceName
    }

    /// The system does not tell the folder of a process of another user, as the one `exec sudo` leaves in the place of the
    /// shell. That one is still there to be ended.
    private static func folder(of shell: pid_t) -> String {
        var folder = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard nexo_process_folder(shell, &folder, folder.count) == 0 else { return "/" }
        return CleanName.withoutControls(
            String(decoding: folder.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        )
    }

    /// What the service opens. One known shell in the place of another still counts as a shell.
    private static func accountShell() -> String {
        guard let shell = getpwuid(getuid())?.pointee.pw_shell else { return "" }
        return URL(filePath: String(cString: shell)).lastPathComponent
    }
}
