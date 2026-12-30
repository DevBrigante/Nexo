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
    /// Which one it is of all that were opened.
    var order = 0
    /// Who watches over the server.
    var keeper: ProcessRun?
    /// Only of one that answered.
    var server: ProcessRun?
    /// What the server runs.
    var program: CodexHome.Place?
    /// The screen wrote its title after this server was linked, and so it had already connected to it.
    var hasTitle = false
    /// How to read its conversations after it leaves. The server says it once the screen is there.
    var home: CodexHome?
    /// Its server does not answer what Nexo asks, and it opened without it.
    var isUnchecked = false
    /// Whether Nexo may say something to the server. Codex takes the first one that does as the origin of all that the person asks,
    /// and tells OpenAI: that has to be the screen, also with a server that takes the place of another.
    var hasScreen: Bool { hasTitle && server?.isAlive == true }
    /// The one that is not linked yet, and may never be. It says nothing of what is on the screen: it is only here to be ended if
    /// who watches over it is killed.
    var starting: Starting?

    struct Starting: Equatable, Sendable {
        let server: ProcessRun, keeper: ProcessRun
    }

    /// What there is to end when nobody else does it.
    var servers: [ProcessRun] { [server, starting?.server].compactMap(\.self) }
    var isWatched: Bool { keeper?.isAlive == true || starting?.keeper.isAlive == true }
    /// The start of the conversation on the screen, as the title says.
    var titleStart: String?
    /// The one that was confirmed to be it.
    var current: Conversation?
    /// All that were on the screen.
    var conversations: Set<String> = []

    /// What one look depends on.
    struct Look: Hashable, Sendable {
        let name: String, start: String, server: ProcessRun?
    }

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
    struct Place: Hashable, Sendable {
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
            changed = kind == S_IFREG ? Int(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int(info.st_mtimespec.tv_nsec) : 0
        }

        static func program(_ path: String) -> Place? { Place(path, S_IFREG) }
        var isStill: Bool { Place(path, S_IFREG) == self }
    }

    let program: Place
    let folder: Place

    init?(program: Place, folder: String) {
        guard let folder = Place(folder, S_IFDIR) else { return nil }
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
    var isStill: Bool { program.isStill && Place(folder.path, S_IFDIR) == folder }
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
    /// Starts one that nobody else talks to. The descriptor becomes its input and output.
    var startReader: @Sendable (CodexHome, Reader, Int32) -> ProcessRun? = Self.startReader
    /// Whether this process is the one that watches over a server.
    var isKeeper: @Sendable (pid_t) -> Bool = { ProcessRecord.program(of: $0)?.hasSuffix("/nexo-cli") == true }
    /// Where a Codex that is running, linked or not, keeps its conversations.
    var folderOf: @Sendable (ProcessRun) -> String? = { CodexFolder.read(of: $0) }
    private let checked = Checked()
    /// For the tests, which have to know when the terminal keeps this conversation, and whether something was said in it.
    var isKept: @Sendable (_ id: String, _ hasStarted: Bool) -> Void = { _, _ in }

    enum Reader: Equatable, Sendable {
        /// Reads the folder of the person.
        case conversations
        /// Only says what it knows how to do, in an empty folder that is ours.
        case trial
    }

    /// The programs that were tried, and whether they have what Nexo asks for. It only depends on the program.
    private final class Checked: Sendable {
        private let known = Mutex<[CodexHome.Place: Bool]>([:])
        subscript(program: CodexHome.Place) -> Bool? {
            get { known.withLock { $0[program] } }
            set { known.withLock { $0[program] = newValue } }
        }
    }

    init(folder: URL) { self.folder = folder }

    /// Creates the folder, which nobody else gets to.
    func prepare() -> Bool {
        let path = folder.path(percentEncoded: false)
        var info = stat()
        if mkdir(path, 0o700) != 0, errno != EEXIST { return false }
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid() && info.st_mode & 0o077 == 0
    }

    /// What an earlier service left behind. One that still answers may have who takes care of it, or be there for nobody.
    func cleanAbandoned() {
        for socket in CodexSocket.all(in: folder) {
            if let descriptor = connect(socket) {
                // It has to use the socket itself, for the system to tell who it is.
                let connection = try? CodexConnection(descriptor, .webSocket, until: .init(awakeFor: .seconds(2)), stop: Stop())
                guard let connection, let server = peer(connection.descriptor).flatMap(orphan) else { continue }
                ProcessEnding().end(server)
            }
            socket.clean()
        }
        let path = folder.path(percentEncoded: false), files = FileManager.default
        for name in (try? files.contentsOfDirectory(atPath: path)) ?? [] where name.hasPrefix(Self.trialPrefix) {
            try? files.removeItem(atPath: "\(path)/\(name)")
        }
    }

    /// The server that this process is, or is of, when who watched over it is gone: the system is then its parent.
    private func orphan(_ pid: pid_t) -> ProcessRun? {
        var next = pid
        for _ in 0..<AgentCaller.maxDepth {
            guard let record = ProcessRecord.read(next), record.terminal == nil, !isKeeper(next) else { return nil }
            if record.parent <= 1 { return record.run }
            next = record.parent
        }
        return nil
    }

    // MARK: The one of a terminal

    enum Check: Equatable, Sendable {
        case works(CodexHome.Place)
        case unchecked
        /// It did not answer in time, which says nothing of what it is.
        case late
        /// Something else answered, or the server is gone.
        case lost
    }

    /// Waits for the server to open, and finds out whether its program answers what Nexo asks for. Nothing is said to this server:
    /// the screen has to be the first.
    func check(_ name: String, server: ProcessRun, until deadline: Deadline, stop: Stop) -> Check {
        let found = look(name, server: server, until: deadline, stop: stop)
        // Past the deadline, whatever went wrong may be because of it.
        return deadline.remaining() > 0 && !stop.isAsked ? found : .late
    }

    private func look(_ name: String, server: ProcessRun, until deadline: Deadline, stop: Stop) -> Check {
        guard let socket = CodexSocket(folder: folder, name: name) else { return .lost }
        while deadline.remaining() > 0, !stop.isAsked, server.isAlive {
            guard let descriptor = connect(socket) else {
                usleep(20_000)
                continue
            }
            do throws(CodexConnection.Failure) {
                // Only the way in, which it has to open itself.
                let connection = try CodexConnection(descriptor, .webSocket, until: deadline, stop: stop)
                guard let pid = peer(connection.descriptor), ProcessRecord.descends(pid, from: server),
                      let program = ProcessRecord.program(of: pid).flatMap(CodexHome.Place.program) else { return .lost }
                return try hasWhatIsNeeded(program, until: deadline, stop: stop) ? .works(program) : .unchecked
            } catch {
                return error == .late ? .late : .unchecked
            }
        }
        return server.isAlive ? .late : .lost
    }

    private static let trialPrefix = "trial-"

    /// Asks another one of the same program, which has nothing of the person and leaves right after.
    private func hasWhatIsNeeded(
        _ program: CodexHome.Place, until deadline: Deadline, stop: Stop
    ) throws(CodexConnection.Failure) -> Bool {
        if let known = checked[program] { return known }
        let trial = folder.appending(path: Self.trialPrefix + UUID().uuidString).path(percentEncoded: false)
        guard mkdir(trial, 0o700) == 0, mkdir(trial + "/tmp", 0o700) == 0, let path = CodexHome.realFolder(trial),
              let home = CodexHome(program: program, folder: path) else {
            try? FileManager.default.removeItem(atPath: trial)
            throw .lost
        }
        // It may still write there until it is gone.
        let clean: @Sendable () -> Void = { try? FileManager.default.removeItem(atPath: trial) }
        let (connection, version, reader) = try start(.trial, home, until: deadline, stop: stop, clean)
        defer { Self.end(reader, clean) }
        let answer = version.isChecked ? try connection.hasWhatIsNeeded() : false
        // Another one in its place was not the one that answered.
        guard program.isStill else { throw .lost }
        guard deadline.remaining() > 0, !stop.isAsked else { throw .late }
        checked[program] = answer
        return answer
    }

    /// The server of this link, and no other that took its place.
    func open(
        _ link: CodexLink, until deadline: Deadline, stop: Stop
    ) throws(CodexConnection.Failure) -> (CodexConnection, CodexHome) {
        guard link.hasScreen, let server = link.server, let program = link.program,
              let socket = CodexSocket(folder: folder, name: link.name), let descriptor = connect(socket) else { throw .lost }
        let connection = try CodexConnection(descriptor, .webSocket, until: deadline, stop: stop)
        // Nothing is said to another one.
        guard let pid = peer(connection.descriptor), ProcessRecord.descends(pid, from: server) else { throw .invalid }
        let found = try connection.hello()
        // The folder of the first time, if it is not the first.
        guard let home = CodexHome.realFolder(found.home).flatMap({ CodexHome(program: program, folder: $0) }),
              link.home == nil || link.home == home else {
            throw .invalid
        }
        return (connection, home)
    }

    struct Found: Equatable, Sendable {
        let reading: AgentTrail.Reading
        /// Only with a conversation.
        var home: CodexHome?
    }

    /// Which conversation is on the screen: the only one open in that server that starts like this. `.nothing` when the server does
    /// not tell, and `.doubtful` when what it tells does not do.
    func find(_ start: String, in link: CodexLink, until deadline: Deadline) -> Found {
        do throws(CodexConnection.Failure) {
            let (connection, home) = try open(link, until: deadline, stop: Stop())
            let ids = try connection.loaded().filter { $0.hasPrefix(start) }
            guard let id = ids.first else { return Found(reading: .nothing) }
            guard ids.count == 1, CodexLink.start(inTitle: id) == id else { return Found(reading: .doubtful) }
            let about = try connection.about(id)
            // It is not written anywhere, and nothing of it could be read later.
            guard !about.isEphemeral else { return Found(reading: .doubtful) }
            return Found(reading: .found(id: id, folder: about.folder, hasStarted: try connection.hasStarted(id)), home: home)
        } catch {
            return Found(reading: error == .invalid ? .doubtful : .nothing)
        }
    }

    // MARK: Questions of other agents

    /// What one of the terminals is doing now.
    struct Look: Equatable, Sendable {
        let conversation: String
        /// Whether the last turn there ended, well or not.
        let isOver: Bool
        /// Whether something can start there without getting in the way of anything.
        let isFree: Bool
    }

    struct Message: Equatable, Sendable {
        let id: UUID
        let text: String
    }

    enum Delivery: Equatable, Sendable {
        /// It could not be asked, or does not tell which conversation is on the screen.
        case unreachable
        /// There was nothing to send.
        case nothing
        case delivered
        /// It did not go, for sure: something else started there first.
        case returned
        /// This Codex does not take it, and nothing was left there.
        case refused
        /// It may have gone, and the server does not say.
        case lost
    }

    /// Looks at the conversation on the screen, and sends what `choose` gives for it, if anything. What it gives is about to go.
    ///
    /// Codex keeps the message in line until it starts, and by itself that could be much later. So it is told to start, and when that
    /// fails the message is taken back right away. One that is not in line anymore may have started by itself, and may also have been
    /// thrown away: only a turn with it says that it did.
    func deliver(to link: CodexLink, until deadline: Deadline, _ choose: @Sendable (Look) -> Message?) -> Delivery {
        let connection: CodexConnection, look: Look
        do throws(CodexConnection.Failure) {
            guard let start = link.titleStart else { return .unreachable }
            connection = try open(link, until: deadline, stop: Stop()).0
            let ids = try connection.loaded().filter { $0.hasPrefix(start) }
            guard ids.count == 1, let id = ids.first, CodexLink.start(inTitle: id) == id, try !connection.about(id).isEphemeral else {
                return .unreachable
            }
            let rest = try connection.rest(of: id)
            look = Look(conversation: id, isOver: rest.isOver, isFree: rest.isFree)
        } catch {
            return error == .refused(.unknown) ? .refused : .unreachable
        }
        guard let message = choose(look) else { return .nothing }
        return send(message, in: look.conversation, link, connection)
    }

    private func send(_ message: Message, in id: String, _ link: CodexLink, _ connection: CodexConnection) -> Delivery {
        let name = message.id.uuidString.lowercased()
        var item: String?
        do throws(CodexConnection.Failure) {
            item = try connection.enqueue(message.text, as: name, in: id)
        } catch .refused(let refusal) {
            // Either way it is not there. Without the conversation, for one, there is nothing wrong with this Codex.
            return refusal == .unknown ? .refused : .returned
        } catch {
            // It may be there all the same.
        }
        // Whether it is known to be in line no more.
        var isOut = false
        if let item {
            do throws(CodexConnection.Failure) {
                try connection.startQueued(item, in: id)
                return .delivered
            } catch {
                // Usually it has already started by itself.
            }
            if let wasThere = try? connection.takeBack(item, in: id) {
                if wasThere { return .returned }
                isOut = true
                if (try? connection.hasTurn(with: name, in: id)) == true { return .delivered }
            }
        }
        for attempt in 0..<3 {
            // The turn may still be on its way to what the server tells.
            if attempt > 0 { usleep(200_000) }
            guard let again = try? open(link, until: .init(awakeFor: .seconds(3)), stop: Stop()).0 else { continue }
            do throws(CodexConnection.Failure) {
                if !isOut {
                    if item == nil { item = try again.queued(in: id).first { $0.message == name }?.item }
                    if let item, try again.takeBack(item, in: id) { return .returned }
                    isOut = true
                }
                if try again.hasTurn(with: name, in: id) { return .delivered }
            } catch {
                continue
            }
        }
        return .lost
    }

    // MARK: What was said

    /// Reads one conversation, part by part. Ends what it started with the last part, and in any case with this content. With `end`,
    /// only what had begun by then: someone may have gone on with it in another place. Without `hasStarted` there may be nothing.
    func content(of id: String, in link: CodexLink, until end: Date? = nil, hasStarted: Bool = true) -> ConversationSource.Content {
        let reading = Reading(servers: self, id: id, link: link, last: end?.second, hasStarted: hasStarted)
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
        /// The second when the agent left.
        private let last: Int64?
        /// Something was seen in it.
        private let hasStarted: Bool
        private let current = Mutex<Open?>(nil)
        /// What the parts until now had.
        private let seen = Mutex((hasTurns: false, leftOut: false))

        init(servers: CodexServers, id: String, link: CodexLink, last: Int64?, hasStarted: Bool) {
            self.servers = servers
            self.id = id
            self.link = link
            self.last = last
            self.hasStarted = hasStarted
        }

        deinit { end() }

        func page(after cursor: String?, until deadline: Deadline, stop: Stop) throws -> Data {
            if cursor == nil { seen.withLock { $0 = (false, false) } }
            for (attempt, turns) in CodexServers.turnsInPage.enumerated() {
                do throws(CodexConnection.Failure) {
                    let connection = try open(until: deadline, stop: stop)
                    let part = try connection.turns(
                        of: id, after: cursor, limit: turns, bytes: CodexServers.largestPage, until: last,
                        isBefore: seen.withLock { $0.hasTurns }
                    )
                    let all = seen.withLock {
                        $0 = ($0.hasTurns || part.hasTurns, $0.leftOut || part.leftOut)
                        return $0
                    }
                    guard part.isLast else { return part.page }
                    end()
                    // Something was said here, and all that is there came later.
                    guard all.hasTurns || !all.leftOut || !hasStarted else { throw .invalid }
                    return part.page
                } catch {
                    // The rest of the answer is still on its way, and nothing else fits there.
                    end()
                    // It is written nowhere, and only the server that has it open knows of it.
                    if !hasStarted, cursor == nil, error == .refused(.notWritten) || error == .refused(.missing) {
                        return Data(#"{"data":[]}"#.utf8)
                    }
                    guard error == .tooLarge, attempt + 1 < CodexServers.turnsInPage.count else { throw error }
                }
            }
            throw CodexConnection.Failure.tooLarge
        }

        /// The deadline and the stop are the same for all the parts.
        private func open(until deadline: Deadline, stop: Stop) throws(CodexConnection.Failure) -> CodexConnection {
            if let open = current.withLock({ $0 }) { return open.connection }
            let found: Open
            // With another server in the place of the one it was in, what is on the disk is enough.
            if link.interface.isAlive, link.hasScreen {
                found = Open(connection: try servers.open(link, until: deadline, stop: stop).0, reader: nil)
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
    static func end(_ reader: ProcessRun, _ clean: @escaping @Sendable () -> Void = {}) {
        ending.async {
            var child = Child(pid: reader.pid)
            ProcessEnding().end(reader) { child.reap() }
            child.waitToGo()
            clean()
        }
    }

    /// One that this service started, and that stays in the system until its parent hears that it exited.
    private struct Child {
        let pid: pid_t
        /// From then on the number may be of another child.
        private var isGone = false

        init(pid: pid_t) { self.pid = pid }

        mutating func reap() { if !isGone { isGone = waitpid(pid, nil, WNOHANG) != 0 } }

        /// One that is still leaving is not there for who looks for it, nor to be taken away. It takes no time, and never holds
        /// this thread for long.
        mutating func waitToGo() {
            let end = SuspendingClock.now + .seconds(5)
            reap()
            while !isGone, SuspendingClock.now < end {
                usleep(20_000)
                reap()
            }
        }
    }

    /// The ones of a terminal whose keeper is gone, and what they left if they are gone too. Returns with nothing of it left. With
    /// `isLast` the service is leaving too, and has little time.
    func endAbandoned(_ link: CodexLink, isLast: Bool) async {
        var ending = ProcessEnding()
        if isLast { (ending.second, ending.kill, ending.last) = (.milliseconds(300), .milliseconds(900), .milliseconds(300)) }
        await withCheckedContinuation { done in
            Self.ending.async { [folder, ending] in
                for server in link.servers { ending.end(server) }
                CodexSocket(folder: folder, name: link.name)?.clean()
                done.resume()
            }
        }
    }

    func openReader(
        _ link: CodexLink, until deadline: Deadline, stop: Stop
    ) throws(CodexConnection.Failure) -> (CodexConnection, ProcessRun) {
        guard let home = link.home else { throw .invalid }
        let (connection, _, reader) = try start(.conversations, home, until: deadline, stop: stop)
        return (connection, reader)
    }

    /// `clean` is for when it could not be talked to. Otherwise whoever asked for it ends it.
    private func start(
        _ kind: Reader, _ home: CodexHome, until deadline: Deadline, stop: Stop, _ clean: @escaping @Sendable () -> Void = {}
    ) throws(CodexConnection.Failure) -> (CodexConnection, CodexConnection.Server, ProcessRun) {
        var ends: [Int32] = [0, 0]
        guard home.isStill, socketpair(AF_UNIX, Int32(SOCK_STREAM), 0, &ends) == 0 else {
            clean()
            throw home.isStill ? .lost : .invalid
        }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        let reader = startReader(home, kind, ends[1])
        close(ends[1])
        guard let reader else {
            close(ends[0])
            clean()
            throw .lost
        }
        do throws(CodexConnection.Failure) {
            let connection = try CodexConnection(ends[0], .lines, until: deadline, stop: stop), server = try connection.hello()
            guard CodexHome.realFolder(server.home) == home.folder.path, home.isStill else { throw .invalid }
            return (connection, server, reader)
        } catch {
            Self.end(reader, clean)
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

    private static func startReader(_ home: CodexHome, _ kind: Reader, _ descriptor: Int32) -> ProcessRun? {
        // The folder of a trial is thrown away.
        let rules = kind == .trial ? sandbox + "\n" + #"(allow file-write* (subpath (param "HOME")))"# : sandbox
        let command = ["sandbox-exec", "-p", rules, "-D", "HOME=\(home.folder.path)", home.program.path, "app-server", "--stdio"]
        var environment = UserShell.fromAccount().environment
        environment["SSH_AUTH_SOCK"] = nil
        environment["CODEX_HOME"] = home.folder.path
        // Codex makes it, and it can write in no other.
        environment["TMPDIR"] = home.folder.path + "/tmp"
        var arguments = command.map { strdup($0) } + [nil], variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (arguments + variables).forEach { free($0) } }
        var pid: pid_t = 0
        guard nexo_spawn_answering("/usr/bin/sandbox-exec", &arguments, &variables, descriptor, &pid) == 0 else { return nil }
        guard let run = ProcessRecord.read(pid)?.run else {
            // It has already exited.
            ending.async { [pid] in
                var child = Child(pid: pid)
                child.waitToGo()
            }
            return nil
        }
        return run
    }
}
