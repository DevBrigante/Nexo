import Foundation

/// A file of the person, in a folder of theirs. Nexo reads it, and only changes it when they did. No symbolic link on the way
/// is followed: the path is the real one, from when they chose the file.
public struct UserFile: Equatable, Sendable {
    /// Which file it is, whatever its name is now.
    public struct Identity: Hashable, Sendable {
        let device: UInt64
        let number: UInt64

        package init(_ info: stat) {
            device = UInt64(truncatingIfNeeded: info.st_dev)
            number = UInt64(truncatingIfNeeded: info.st_ino)
        }
    }

    /// What the file had when it was read.
    public struct Version: Equatable, Sendable {
        public let data: Data
        public let identity: Identity
        /// Nexo can put a new version in its place without anything else of the file changing.
        public let isWritable: Bool
    }

    /// No path inside: it may end up in a log or on the screen.
    public enum Problem: Error, Equatable, Sendable {
        /// It is not there, or something that is not a file has its place.
        case missing
        /// The system does not let Nexo read it.
        case denied
        case tooLarge
        /// It has something else now, and nothing was written.
        case changed
        case readOnly
        case noSpace
        /// Another file has this name.
        case taken
        case badName
        case failed

        /// `isWriting` is for what the system refuses to change, which it may still let Nexo read.
        package init(_ reason: Int32 = errno, isWriting: Bool = false) {
            self = switch reason {
            case ENOENT, ENOTDIR, ELOOP, EISDIR: .missing
            case EACCES, EPERM: isWriting ? .readOnly : .denied
            case EROFS: .readOnly
            case ENOSPC, EDQUOT: .noSpace
            case EEXIST: .taken
            case ENAMETOOLONG, EILSEQ: .badName
            default: .failed
            }
        }
    }

    /// What some disks do not know how to do, or may refuse. The tests have their own.
    struct Disk: Sendable {
        typealias Rename = @Sendable (_ folder: Int32, _ from: String, _ to: String) -> Int32
        var write: @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
        /// Each one takes the name of the other.
        var swap: Rename = { renameatx_np($0, $1, $0, $2, UInt32(RENAME_SWAP)) }
        /// Never over another file.
        var move: Rename = { renameatx_np($0, $1, $0, $2, UInt32(RENAME_EXCL)) }
        var copyAttributes: @Sendable (_ from: Int32, _ to: Int32) -> Bool = UserFile.copyAttributes
        /// The new version is ready, and is about to take the place of the other.
        var willReplace: @Sendable () -> Void = {}
    }

    var disk = Disk()

    /// The real path of its folder.
    public let folder: String
    public let name: String
    public var path: String { folder.hasSuffix("/") ? folder + name : "\(folder)/\(name)" }

    public init(folder: String, name: String) {
        self.folder = folder
        self.name = name
    }

    public static func == (a: UserFile, b: UserFile) -> Bool { a.path.utf8.elementsEqual(b.path.utf8) }

    /// The file that is at the end of this path, through any link on the way. For what the person chose.
    public init(following path: String) throws(Problem) {
        let real = try Self.real(path)
        guard let slash = real.lastIndex(of: "/"), real.count > 1 else { throw .missing }
        self.init(folder: slash == real.startIndex ? "/" : String(real[..<slash]), name: String(real[real.index(after: slash)...]))
    }

    /// The one with this path inside `root`, which is a folder that the person chose. Below it no link is followed.
    public init(in root: String, _ relative: String) throws(Problem) {
        let real = try Self.real(root), parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard let name = parts.last, parts.allSatisfy({ !["", ".", ".."].contains($0) }) else { throw .badName }
        self.init(folder: ([real == "/" ? "" : real] + parts.dropLast().map(String.init)).joined(separator: "/"), name: String(name))
    }

    public static func real(_ path: String) throws(Problem) -> String {
        guard !path.utf8.contains(0) else { throw .badName }
        guard let found = realpath(path, nil) else { throw Problem() }
        defer { free(found) }
        return String(cString: found)
    }

    // MARK: Reading

    public func read(limit: Int) throws(Problem) -> Version {
        try inFolder { folder throws(Problem) in
            let (file, info) = try open(name, in: folder)
            guard info.st_size <= limit else { throw .tooLarge }
            return Version(data: try contents(of: file, limit: limit), identity: Identity(info), isWritable: mayReplace(info, in: folder))
        }
    }

    /// Which file is there. `nil` when there is none.
    public func identity() throws(Problem) -> Identity? {
        try inFolder { folder throws(Problem) in try identity(of: name, in: folder) }
    }

    private func identity(of name: String, in folder: Int32) throws(Problem) -> Identity? {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw Problem()
        }
        return Identity(info)
    }

    /// Everything goes through the folder as it was opened, so that nobody puts another in its place halfway.
    private func inFolder<T>(_ body: (Int32) throws(Problem) -> T) throws(Problem) -> T {
        let descriptor = Self.openFolder(folder)
        guard descriptor >= 0 else { throw Problem() }
        defer { close(descriptor) }
        return try body(descriptor)
    }

    static func openFolder(_ path: String, _ mode: Int32 = O_RDONLY) -> Int32 {
        Darwin.open(path, mode | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    }

    private func open(_ name: String, in folder: Int32) throws(Problem) -> (file: FileHandle, info: stat) {
        // O_NONBLOCK: a FIFO in place of the file must not block the open.
        let descriptor = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw Problem() }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw Problem() }
        guard info.st_mode & S_IFMT == S_IFREG else { throw .missing }
        return (file, info)
    }

    private func contents(of file: FileHandle, limit: Int) throws(Problem) -> Data {
        guard let data = try? file.read(upToCount: limit + 1) ?? Data() else { throw .failed }
        guard data.count <= limit else { throw .tooLarge }
        return data
    }

    /// Taking the place of a file with other names would leave the old version in them, and taking the one of somebody else
    /// would make it ours.
    private func mayReplace(_ info: stat, in folder: Int32) -> Bool {
        info.st_nlink == 1 && info.st_uid == geteuid() && faccessat(folder, name, W_OK, AT_EACCESS) == 0
            && faccessat(folder, ".", W_OK | X_OK, AT_EACCESS) == 0
    }

    // MARK: Writing

    /// Puts `data` in the place of `expected`, all of it or nothing, with everything else the file had. Whatever is there that
    /// is not `expected` stays. `temporary` is the name the new version has in the same folder until then.
    public func replace(_ expected: Data, with data: Data, temporary: String) throws(Problem) -> Version {
        try inFolder { folder throws(Problem) in
            let (file, info) = try open(name, in: folder)
            guard info.st_size == expected.count, (try? contents(of: file, limit: expected.count)) == expected else { throw .changed }
            guard mayReplace(info, in: folder) else { throw .readOnly }
            let identity = try make(temporary, data, in: folder, like: (file.fileDescriptor, info))
            disk.willReplace()
            do throws(Problem) {
                try takePlace(temporary, of: expected, info, in: folder)
            } catch {
                // What is there with this name may be of somebody else by now.
                removeOwn(temporary, data, in: folder)
                throw error
            }
            fsync(folder)
            return Version(data: data, identity: identity, isWritable: true)
        }
    }

    /// Another program may have written just before. With the two exchanged at once, what was there comes out to be looked at,
    /// and goes back if it is not what was expected.
    private func takePlace(_ temporary: String, of expected: Data, _ info: stat, in folder: Int32) throws(Problem) {
        func isExpected(_ name: String) -> Bool {
            guard let (file, now) = try? open(name, in: folder), now.st_size == expected.count else { return false }
            return (try? contents(of: file, limit: expected.count)) == expected
        }
        if disk.swap(folder, temporary, name) == 0 {
            guard isExpected(temporary) else {
                _ = disk.swap(folder, temporary, name)
                throw .changed
            }
            unlinkat(folder, temporary, 0)
            return
        }
        guard Self.isUnknown(errno) else { throw Problem(isWriting: true) }
        // This disk does not know how. The last look is as close as it can be.
        guard isExpected(name) else { throw try identity(of: name, in: folder) == nil ? .missing : .changed }
        guard renameat(folder, temporary, folder, name) == 0 else { throw Problem(isWriting: true) }
    }

    /// The disk cannot do what it was asked, which it may do in another way.
    private static func isUnknown(_ reason: Int32) -> Bool { [ENOTSUP, EOPNOTSUPP, EINVAL, ENOSYS].contains(reason) }

    /// A file with these letters, whole and on the disk. With `other`, it has all that the other has besides its letters.
    private func make(
        _ name: String, _ data: Data, in folder: Int32, like other: (descriptor: Int32, info: stat)? = nil
    ) throws(Problem) -> Identity {
        // Closed to others until it is whole.
        let descriptor = openat(
            folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, other == nil ? mode_t(0o666) : 0o600
        )
        guard descriptor >= 0 else { throw Problem(isWriting: true) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do throws(Problem) {
            do { try disk.write(file, data) } catch { throw Problem(PrivateFolder.WriteError(error).reason, isWriting: true) }
            if let other {
                guard disk.copyAttributes(other.descriptor, descriptor) else { throw Problem.failed }
            }
            var info = stat()
            guard fsync(descriptor) == 0, fstat(descriptor, &info) == 0 else { throw Problem(isWriting: true) }
            guard info.st_size == data.count else { throw Problem.failed }
            if let wanted = other?.info {
                guard info.st_mode == wanted.st_mode, info.st_uid == wanted.st_uid, info.st_gid == wanted.st_gid
                else { throw Problem.failed }
            }
            return Identity(info)
        } catch {
            // It is ours: nothing with this name was there before.
            unlinkat(folder, name, 0)
            throw error
        }
    }

    private func removeOwn(_ name: String, _ data: Data, in folder: Int32) {
        guard let (file, info) = try? open(name, in: folder), info.st_size == data.count,
              (try? contents(of: file, limit: data.count)) == data else { return }
        unlinkat(folder, name, 0)
    }

    /// What a window that ended halfway through `replace` left beside the file, and is not known: another program may have
    /// written it just then. What is known goes away.
    public func leftover(_ temporary: String, limit: Int, removing isKnown: (Data) -> Bool) -> Version? {
        try? inFolder { folder throws(Problem) in
            let (file, info) = try open(temporary, in: folder), data = try contents(of: file, limit: limit)
            guard isKnown(data) else { return Version(data: data, identity: Identity(info), isWritable: false) }
            unlinkat(folder, temporary, 0)
            return nil
        }
    }

    /// Another name for it, which no window uses for a new version. It keeps the one it has when that is taken.
    public func keepLeftover(_ temporary: String, as kept: String) {
        try? inFolder { folder throws(Problem) in try move(temporary, to: kept, in: folder) }
    }

    /// Permissions, owner, labels and the time it was made. The time of the last change is now.
    private static func copyAttributes(from: Int32, to: Int32) -> Bool {
        var info = stat()
        guard fcopyfile(from, to, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0, fstat(from, &info) == 0 else { return false }
        var wanted = attrlist()
        wanted.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        wanted.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        // Not every disk has this one.
        fsetattrlist(to, &wanted, &info.st_birthtimespec, MemoryLayout<timespec>.size, 0)
        return futimes(to, nil) == 0
    }

    // MARK: Names

    /// A new file, with this name or not at all.
    public func create(_ data: Data) throws(Problem) -> Version {
        try inFolder { folder throws(Problem) in
            guard try identity(of: name, in: folder) == nil else { throw .taken }
            let temporary = ".nexo-\(UUID().uuidString).tmp"
            let identity = try make(temporary, data, in: folder)
            do throws(Problem) {
                try move(temporary, to: name, in: folder)
            } catch {
                unlinkat(folder, temporary, 0)
                throw error
            }
            fsync(folder)
            return Version(data: data, identity: identity, isWritable: true)
        }
    }

    /// The same file with another name in the same folder, never over another one.
    public func renamed(to new: String) throws(Problem) -> UserFile {
        try inFolder { folder throws(Problem) in
            let (_, info) = try open(name, in: folder)
            if let there = try identity(of: new, in: folder) {
                // On most disks a name with other capitals is the same one, and then this is the same file.
                guard there == Identity(info), info.st_nlink == 1 else { throw .taken }
                guard renameat(folder, name, folder, new) == 0 else { throw Problem(isWriting: true) }
            } else {
                try move(name, to: new, in: folder)
            }
            fsync(folder)
        }
        var file = UserFile(folder: self.folder, name: new)
        file.disk = disk
        return file
    }

    private func move(_ old: String, to new: String, in folder: Int32) throws(Problem) {
        guard disk.move(folder, old, new) != 0 else { return }
        guard Self.isUnknown(errno) else { throw Problem(isWriting: true) }
        // This disk does not know how. An empty file of ours takes the name first, if nobody has it.
        let place = openat(folder, new, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard place >= 0 else { throw Problem(isWriting: true) }
        close(place)
        guard renameat(folder, old, folder, new) == 0 else {
            let problem = Problem(isWriting: true)
            removeOwn(new, Data(), in: folder)
            throw problem
        }
    }
}
