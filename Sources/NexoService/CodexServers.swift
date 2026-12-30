import CNexoPosix
import Dispatch
import Foundation
import NexoProcess
import NexoProtocol
import Synchronization

/// A Codex that `nexo codex` opened in a terminal, for as long as the terminal is open. Only in memory, and nothing that was said.
struct CodexLink: Equatable, Sendable {
    let name: String
    let terminal: TerminalID
    let interface: ProcessRun
    /// Who watches over the server.
    var keeper: ProcessRun?
    /// Only of one that answered.
    var server: ProcessRun?
    /// How to read its conversations after it leaves.
    var home: CodexHome?
    /// Its server does not answer what Nexo asks, and it opened without it.
    var isUnchecked = false
    /// The start of the conversation on the screen, as the title says.
    var titleStart: String?
    /// The one that was confirmed to be it.
    var current: Conversation?
    /// All that were on the screen.
    var conversations: Set<String> = []

    struct Conversation: Equatable, Sendable {
        let id: String
        let folder: String?
        var hasStarted: Bool
    }

    /// 29 of the 36 letters of an id, and then dots. `nil` for any other title.
    static func start(inTitle title: String) -> String? {
        let start = title.hasSuffix("...") ? title.dropLast(3) : title[...]
        guard start.utf8.count == (title.utf8.count == start.utf8.count ? 36 : 29) else { return nil }
        for (index, letter) in start.utf8.enumerated() {
            let isDash = [8, 13, 18, 23].contains(index)
            guard isDash ? letter == 0x2D : (0x30...0x39).contains(letter) || (0x61...0x66).contains(letter) else { return nil }
        }
        return String(start)
    }
}

/// The program and the folder of a Codex, as they were when it answered. Anything else in their place is not read.
struct CodexHome: Equatable, Sendable {
    struct Place: Equatable, Sendable {
        let path: String
        private let device: dev_t
        private let number: ino_t
        /// Of a file. A folder changes all the time.
        private let size: off_t
        private let changed: Int

        /// `nil` when it is not there, or is not what is behind the path itself: a link could lead anywhere later.
        init?(_ path: String, _ kind: mode_t) {
            var info = stat()
            guard let real = realpath(path, nil) else { return nil }
            defer { free(real) }
            guard String(cString: real) == path, lstat(path, &info) == 0, info.st_mode & S_IFMT == kind else { return nil }
            self.path = path
            device = info.st_dev
            number = info.st_ino
            size = kind == S_IFREG ? info.st_size : 0
            changed = kind == S_IFREG ? Int(info.st_mtimespec.tv_sec) : 0
        }
    }

    let program: Place
    let folder: Place

    init?(program: String, folder: String) {
        guard let program = Place(program, S_IFREG), let folder = Place(folder, S_IFDIR) else { return nil }
        self.program = program
        self.folder = folder
    }

    /// Many keep the folder of Codex somewhere else, with a link in its place. What counts is where it leads now.
    static func realFolder(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }

    /// Whether both are still the same ones.
    var isStill: Bool { CodexHome(program: program.path, folder: folder.path) == self }
}

/// Talks to the servers of Codex: the one of each terminal while it is there and, after that, one that only reads and leaves.
/// Everything here blocks its thread until a deadline, and is never called on the queue of the terminals.
struct CodexServers: Sendable {
    typealias Deadline = GitCommand.Deadline
    typealias Stop = GitCommand.Stop

    /// Of one page of a conversation. What is asked for gets smaller when it does not fit.
    static let largestPage = 16 << 20
    private static let turnsInPage = [20, 4, 1]

    /// Where the sockets are.
    let folder: URL
    /// The other side of the socket of this server, as the system tells.
    var connect: @Sendable (CodexSocket) -> Int32? = { socket in
        socket.find().flatMap { try? ServiceAddress.connect(toPath: $0) }
    }
    var peer: @Sendable (Int32) -> pid_t? = { ProcessToken(peerOf: $0)?.pid }
    /// Starts the one that only reads. The descriptor becomes its input and output.
    var startReader: @Sendable (CodexHome, Int32) -> ProcessRun? = Self.startReader

    init(folder: URL) { self.folder = folder }

    /// Creates the folder, which nobody else gets to.
    func prepare() -> Bool {
        let path = folder.path(percentEncoded: false)
        var info = stat()
        if mkdir(path, 0o700) != 0, errno != EEXIST { return false }
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid() && info.st_mode & 0o077 == 0
    }

    /// What the servers of an earlier service left behind. One that still answers has who takes care of it.
    func cleanAbandoned() {
        for socket in CodexSocket.all(in: folder) {
            if let descriptor = connect(socket) { close(descriptor) } else { socket.clean() }
        }
    }

    // MARK: The one of a terminal

    enum Check: Equatable, Sendable {
        case works(CodexHome)
        case unchecked
        /// It did not answer in time, which says nothing of what it is.
        case late
        /// Something else answered, or the server is gone.
        case lost
    }

    /// Waits for the server to open and finds out whether it answers what Nexo asks of it.
    func check(_ name: String, server: ProcessRun, until deadline: Deadline, stop: Stop) -> Check {
        guard let socket = CodexSocket(folder: folder, name: name) else { return .lost }
        while deadline.remaining() > 0, !stop.isAsked, server.isAlive {
            guard let descriptor = connect(socket) else {
                usleep(20_000)
                continue
            }
            do throws(CodexConnection.Failure) {
                let connection = try CodexConnection(descriptor, .webSocket, until: deadline, stop: stop)
                let found = try connection.hello()
                guard let pid = peer(descriptor), ProcessRecord.descends(pid, from: server), let program = ProcessRecord.program(of: pid)
                else { return .lost }
                guard found.isChecked, try connection.hasWhatIsNeeded(), let folder = CodexHome.realFolder(found.home),
                      let home = CodexHome(program: program, folder: folder)
                else { return .unchecked }
                return .works(home)
            } catch {
                return error == .late ? .late : .unchecked
            }
        }
        return server.isAlive ? .late : .lost
    }

    /// The server of this link, and no other that took its place.
    private func open(_ link: CodexLink, until deadline: Deadline, stop: Stop) throws(CodexConnection.Failure) -> CodexConnection {
        guard let server = link.server, server.isAlive, let socket = CodexSocket(folder: folder, name: link.name),
              let descriptor = connect(socket) else { throw .lost }
        let connection = try CodexConnection(descriptor, .webSocket, until: deadline, stop: stop)
        let found = try connection.hello()
        guard let pid = peer(descriptor), ProcessRecord.descends(pid, from: server), let home = link.home,
              CodexHome.realFolder(found.home) == home.folder.path else {
            throw .invalid
        }
        return connection
    }

    /// Which conversation is on the screen: the only one open in that server that starts like this. `nil` when the server does not
    /// tell, and `.doubtful` when what it tells does not do.
    func find(_ start: String, in link: CodexLink, until deadline: Deadline) -> AgentTrail.Reading {
        do throws(CodexConnection.Failure) {
            let connection = try open(link, until: deadline, stop: Stop())
            let ids = try connection.loaded().filter { $0.hasPrefix(start) }
            guard let id = ids.first else { return .nothing }
            guard ids.count == 1, CodexLink.start(inTitle: id) == id else { return .doubtful }
            let about = try connection.about(id)
            // It is not written anywhere, and nothing of it could be read later.
            guard !about.isEphemeral else { return .doubtful }
            return .found(id: id, folder: about.folder, hasStarted: try connection.hasStarted(id))
        } catch {
            return error == .invalid ? .doubtful : .nothing
        }
    }

    // MARK: What was said

    /// Reads one conversation, part by part. Ends what it started with the last part, and in any case with this content.
    func content(of id: String, in link: CodexLink) -> ConversationSource.Content {
        let reading = Reading(servers: self, id: id, link: link)
        return .parts { cursor, deadline, stop in try reading.page(after: cursor, until: deadline, stop: stop) }
    }

    /// One part at a time, always for the same package.
    private final class Reading: Sendable {
        private struct Open: @unchecked Sendable {
            let connection: CodexConnection
            /// Only of one that was started for this.
            let reader: ProcessRun?
        }

        private let servers: CodexServers
        private let id: String
        private let link: CodexLink
        private let current = Mutex<Open?>(nil)

        init(servers: CodexServers, id: String, link: CodexLink) {
            self.servers = servers
            self.id = id
            self.link = link
        }

        deinit { end() }

        func page(after cursor: String?, until deadline: Deadline, stop: Stop) throws -> Data {
            for (attempt, turns) in CodexServers.turnsInPage.enumerated() {
                do throws(CodexConnection.Failure) {
                    let connection = try open(until: deadline, stop: stop)
                    let (page, isLast) = try connection.turns(
                        of: id, after: cursor, limit: turns, bytes: CodexServers.largestPage
                    )
                    if isLast { end() }
                    return page
                } catch {
                    // The rest of the answer is still on its way, and nothing else fits there.
                    end()
                    guard error == .tooLarge, attempt + 1 < CodexServers.turnsInPage.count else { throw error }
                }
            }
            throw CodexConnection.Failure.tooLarge
        }

        /// The deadline and the stop are the same for all the parts.
        private func open(until deadline: Deadline, stop: Stop) throws(CodexConnection.Failure) -> CodexConnection {
            if let open = current.withLock({ $0 }) { return open.connection }
            let found: Open
            if link.interface.isAlive {
                found = Open(connection: try servers.open(link, until: deadline, stop: stop), reader: nil)
            } else {
                let (connection, reader) = try servers.openReader(link, until: deadline, stop: stop)
                found = Open(connection: connection, reader: reader)
            }
            current.withLock { $0 = found }
            guard try found.connection.about(id).isEphemeral == false else { throw .invalid }
            return found.connection
        }

        /// The one that only reads leaves by itself when nobody talks to it, and is not waited for here.
        private func end() {
            guard let open = current.withLock({ open in
                defer { open = nil }
                return open
            }), let reader = open.reader else { return }
            CodexServers.end(reader)
        }
    }

    private static let ending = DispatchQueue(label: "nexo.codex-ending", attributes: .concurrent)

    /// A child of this service.
    private static func end(_ reader: ProcessRun) {
        ending.async { ProcessEnding().end(reader) { waitpid(reader.pid, nil, WNOHANG) } }
    }

    /// The one of a terminal whose keeper is gone too.
    func endAbandoned(_ link: CodexLink) {
        guard let server = link.server else { return }
        Self.ending.async { [folder] in
            ProcessEnding().end(server)
            CodexSocket(folder: folder, name: link.name)?.clean()
        }
    }

    private func openReader(
        _ link: CodexLink, until deadline: Deadline, stop: Stop
    ) throws(CodexConnection.Failure) -> (CodexConnection, ProcessRun) {
        guard let home = link.home, home.isStill else { throw .invalid }
        var ends: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, Int32(SOCK_STREAM), 0, &ends) == 0 else { throw .lost }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        let reader = startReader(home, ends[1])
        close(ends[1])
        guard let reader else {
            close(ends[0])
            throw .lost
        }
        do throws(CodexConnection.Failure) {
            let connection = try CodexConnection(ends[0], .lines, until: deadline, stop: stop)
            guard CodexHome.realFolder(try connection.hello(as: "nexo").home) == home.folder.path, home.isStill else { throw .invalid }
            return (connection, reader)
        } catch {
            Self.end(reader)
            throw error
        }
    }

    /// It reads what is on the disk, and has no reason for anything else: no network, nothing written but what the database of
    /// Codex needs to be opened, and no way to have another app do something. The program was named by something that ran in a
    /// terminal, maybe with less than what this service can do.
    static let sandbox = """
        (version 1)
        (allow default)
        (deny network*)
        (deny lsopen)
        (deny appleevent-send)
        (deny job-creation)
        (deny file-write*)
        (allow file-write*
            (literal "/dev/null")
            (literal (string-append (param "HOME") "/installation_id"))
            (subpath (string-append (param "HOME") "/tmp"))
            (require-all (subpath (param "HOME")) (regex #"/[^/]+\\.sqlite(-wal|-shm|-journal)?$")))
        """

    private static func startReader(_ home: CodexHome, _ descriptor: Int32) -> ProcessRun? {
        let command = ["sandbox-exec", "-p", sandbox, "-D", "HOME=\(home.folder.path)", home.program.path, "app-server", "--stdio"]
        var environment = UserShell.fromAccount().environment
        environment["SSH_AUTH_SOCK"] = nil
        environment["CODEX_HOME"] = home.folder.path
        var arguments = command.map { strdup($0) } + [nil], variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (arguments + variables).forEach { free($0) } }
        var pid: pid_t = 0
        guard nexo_spawn_answering("/usr/bin/sandbox-exec", &arguments, &variables, descriptor, &pid) == 0 else { return nil }
        guard let run = ProcessRecord.read(pid)?.run else {
            // It has already exited.
            waitpid(pid, nil, WNOHANG)
            return nil
        }
        return run
    }
}
