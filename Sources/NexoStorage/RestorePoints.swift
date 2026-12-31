import CryptoKit
import Foundation

/// Each published directory contains the original tree and a receipt for that exact directory.
struct RestorePoints {
    typealias Problem = DataStore.Problem
    let base: URL
    let disk: PrivateFolder.Disk

    var root: URL {
        base.deletingLastPathComponent().appending(path: base.lastPathComponent + " Backups", directoryHint: .isDirectory)
    }

    private struct Receipt: Codable {
        let name: String
        let source: String
        let inode: UInt64
        let created: Date
        let contents: [String: String]
    }

    private static let receipt = "receipt.json"
    private static let data = "data"
    private static let limit = 8 << 20
    private static let stagePrefix = ".restore-"
    /// The sign-ins of the accounts are of now, and never of a point: a copy would outlive the account that the person removed.
    fileprivate static let accounts = "service/" + ChatPlace.accounts

    func capture(_ previous: DataStore.Version, includingEmpty: Bool = false) throws -> String? {
        var info = stat()
        if lstat(base.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw Problem.system()
        }
        let source = try Directory(base)
        if !includingEmpty, try !source.hasData() { return nil }
        try prepareRoot()
        try discardInterruptedCaptures()
        let prefix = "\(previous.writtenBy)-v\(previous.version)-"
        // A crash after publication but before committing the marker leaves a complete point. Reuse it only
        // after comparing every saved byte again, so a retry cannot evict a different earlier version.
        if let latest = verifiedPoints(prefix: prefix).first,
           try source.inventory(original: true, withAccounts: false) == latest.contents {
            try finish(latest.name)
            return latest.name
        }
        let id = UUID().uuidString
        let name = prefix + id
        let stage = root.appending(path: ".capture-" + id, directoryHint: .isDirectory)
        let target = root.appending(path: name, directoryHint: .isDirectory)
        let staging = try Directory(stage, create: true)
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: stage) } }
        let copy = try Directory(Self.data, in: staging, create: true)
        let contents = try source.inventory(copyingTo: copy, disk: disk, original: true, withAccounts: false)
        try Task.checkCancellation()
        let receipt = Receipt(name: name, source: base.lastPathComponent, inode: try staging.inode(),
                              created: disk.now(), contents: contents)
        let encoded = try JSONEncoder().encode(receipt)
        guard encoded.count <= Self.limit else { throw Problem.other }
        var folder = PrivateFolder(stage)
        folder.disk = disk
        do { try folder.write(Self.receipt, encoded) }
        catch { throw Problem.system(error.reason) }
        _ = try verified(stage, named: name)
        try staging.sync()
        try Task.checkCancellation()
        guard renamex_np(stage.path, target.path, UInt32(RENAME_EXCL)) == 0 else { throw Problem.system() }
        published = true
        try finish(name)
        return name
    }

    /// Flush the drive once, after file and directory syncs, before the format marker can change.
    private func finish(_ name: String) throws {
        let parent = try Directory(root)
        try parent.sync()
        let point = try Directory(name, in: parent)
        let file = openat(point.fd, Self.receipt, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { throw Problem.system() }
        defer { close(file) }
        guard disk.fullSync(file) == 0 else { throw Problem.system() }
    }

    /// Only capture uses this prefix. A restore stage can hold the entire former data directory.
    private func discardInterruptedCaptures() throws {
        let parent = try Directory(root)
        for name in try parent.names() where name.hasPrefix(".capture-") {
            let id = String(name.dropFirst(".capture-".count))
            guard UUID(uuidString: id)?.uuidString == id, let stage = try? Directory(name, in: parent),
                  (try? stage.inode()) != nil else { continue }
            do { try FileManager.default.removeItem(at: root.appending(path: name, directoryHint: .isDirectory)) }
            catch { throw Problem.disk(error) }
        }
    }

    /// The old data stays in place until the complete replacement has been checked on disk.
    func restore(_ name: String, current: DataStore.Version) throws {
        guard Self.isPointName(name) else { throw Problem.other }
        try checkRoot()
        let point = root.appending(path: name, directoryHint: .isDirectory)
        let receipt = try verified(point, named: name)
        if (try? Directory(base)) != nil { returnAccounts() }
        let hasCurrent = try capture(current, includingEmpty: true) != nil
        let stage = root.appending(path: Self.stagePrefix + UUID().uuidString, directoryHint: .isDirectory)
        let copy = try Directory(stage, create: true)
        var installed = false
        defer {
            // Even after a reported error the stage could hold the former data. Only discard our own copy.
            // The accounts go back first, and one that does not keeps the stage, for `returnAccounts`.
            if !installed, copy.isStillAt(stage), (try? moveAccounts(from: stage, to: base)) != nil {
                try? FileManager.default.removeItem(at: stage)
            }
        }
        // A point of an older Nexo may have the accounts.
        let contents = receipt.contents.filter { $0.key != Self.accounts && !$0.key.hasPrefix(Self.accounts + "/") }
        let original = try Directory(Self.data, in: Directory(point))
        guard try original.inventory(copyingTo: copy, disk: disk, withAccounts: false) == contents,
              try copy.inventory() == contents else { throw Problem.other }
        if hasCurrent { try moveAccounts(from: base, to: stage) }
        if (try? Directory("service", in: copy)) != nil {
            try exclude(stage.appending(path: "service", directoryHint: .isDirectory))
        }
        if hasCurrent {
            guard disk.swap(stage.path, base.path) == 0 else { throw Problem.system() }
        } else {
            guard renamex_np(stage.path, base.path, UInt32(RENAME_EXCL)) == 0 else { throw Problem.system() }
        }
        installed = true
    }

    // MARK: Accounts

    /// The accounts that a restore took from their place and did not deliver, because it was interrupted. Only while no service
    /// runs. What cannot come back now stays where it is, for the next time.
    func returnAccounts() {
        for stage in stages() ?? [] { try? moveAccounts(from: stage, to: base) }
    }

    /// The person removed this account, and `returnAccounts` must not bring it back. False when it still may.
    func removeAccount(_ id: String) -> Bool {
        // All of them, also after one that fails.
        stages()?.map { accountsFolder(in: $0).eraseSubfolder(id) }.allSatisfy(\.self) ?? false
    }

    /// What `removeAccount` did not finish.
    func removeLeftoverAccounts() {
        for stage in stages() ?? [] { accountsFolder(in: stage).removeRemovedSubfolders() }
    }

    /// What the restores left. `nil` when the system refuses to tell.
    private func stages() -> [URL]? {
        guard (try? checkRoot()) != nil else {
            var info = stat()
            return lstat(root.path, &info) != 0 && errno == ENOENT ? [] : nil
        }
        return PrivateFolder(root).readNames()?.filter {
            $0.hasPrefix(Self.stagePrefix) && UUID(uuidString: String($0.dropFirst(Self.stagePrefix.count))) != nil
        }.map { root.appending(path: $0, directoryHint: .isDirectory) }
    }

    private func accountsFolder(in data: URL) -> PrivateFolder {
        var folder = PrivateFolder(data)
        folder.disk = disk
        return folder.subfolder("service").subfolder(ChatPlace.accounts)
    }

    /// One at a time, and never over one that is already there with something in it.
    private func moveAccounts(from: URL, to: URL) throws {
        guard let names = accountsFolder(in: from).readNames() else { throw Problem.noAccess }
        guard !names.isEmpty else { return }
        do { try accountsFolder(in: to).prepare() } catch { throw Problem.system(error.reason) }
        var problem: Problem?
        for name in names {
            let paths = [from, to].map { $0.appending(path: Self.accounts + "/" + name).path }
            if renamex_np(paths[0], paths[1], UInt32(RENAME_EXCL)) == 0 { continue }
            // The service makes the folder of an account before each use. A folder only takes the place of an empty one: the
            // system refuses one with anything in it, a file or a link.
            var info = stat()
            guard errno == EEXIST, lstat(paths[0], &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  disk.rename(paths[0], paths[1]) == 0 else { problem = .system(); continue }
        }
        if let problem { throw problem }
    }

    private static func isPointName(_ name: String) -> Bool {
        name.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+-v[0-9]+-[0-9A-F-]{36}/) != nil
            && UUID(uuidString: String(name.suffix(36))) != nil
    }

    private func verifiedPoints(prefix: String = "") -> [Receipt] {
        PrivateFolder(root).names().compactMap { name -> Receipt? in
            guard name.hasPrefix(prefix), Self.isPointName(name) else { return nil }
            return try? verified(root.appending(path: name, directoryHint: .isDirectory), named: name)
        }.sorted { $0.created > $1.created }
    }

    func trim(keeping latest: String) {
        guard (try? checkRoot()) != nil else { return }
        for point in verifiedPoints().filter({ $0.name != latest }).dropFirst() {
            let url = root.appending(path: point.name, directoryHint: .isDirectory)
            guard (try? Directory(url).inode()) == point.inode else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func verified(_ url: URL, named name: String) throws -> Receipt {
        let directory = try Directory(url)
        guard Set(try directory.names()) == [Self.receipt, Self.data],
              case .data(let data) = PrivateFolder(url).read(Self.receipt, limit: Self.limit),
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              receipt.name == name, receipt.source == base.lastPathComponent, receipt.inode == (try directory.inode()),
              try Directory(Self.data, in: directory).inventory() == receipt.contents
        else { throw Problem.other }
        return receipt
    }

    private func prepareRoot() throws {
        if mkdir(root.path, 0o700) != 0, errno != EEXIST { throw Problem.system() }
        try checkRoot()
        try exclude(root)
    }

    private func checkRoot() throws {
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o7777 == 0o700 else { throw Problem.noAccess }
    }

    private func exclude(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do { try url.setResourceValues(values) } catch { throw Problem.disk(error) }
        guard getxattr(url.path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, XATTR_NOFOLLOW) > 0
        else { throw Problem.other }
    }
}

/// Descend relative to open directories. Read a link itself, never its target.
private final class Directory {
    typealias Problem = DataStore.Problem
    let fd: Int32

    convenience init(_ url: URL, create: Bool = false) throws {
        try self.init(url.path, in: nil, create: create)
    }

    init(_ name: String, in parent: Directory?, create: Bool = false) throws {
        let above = parent?.fd ?? AT_FDCWD
        if create, mkdirat(above, name, 0o700) != 0 { throw Problem.system() }
        fd = openat(above, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Problem.system() }
        if create, fchmod(fd, 0o700) != 0 { throw Problem.system() }
    }

    deinit { close(fd) }

    func isStillAt(_ url: URL) -> Bool {
        var held = stat(), found = stat()
        return fstat(fd, &held) == 0 && lstat(url.path, &found) == 0
            && held.st_dev == found.st_dev && held.st_ino == found.st_ino
    }

    func inode() throws -> UInt64 {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700 else { throw Problem.noAccess }
        return UInt64(info.st_ino)
    }

    func sync() throws {
        guard fsync(fd) == 0 else { throw Problem.system() }
    }

    func names() throws -> [String] {
        let list = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard list >= 0 else { throw Problem.system() }
        guard let stream = fdopendir(list) else {
            close(list)
            throw Problem.other
        }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw Problem.system() }
                return names
            }
            let start = UnsafeRawPointer(entry) + MemoryLayout<dirent>.offset(of: \.d_name)!
            guard let name = String(validatingCString: start.assumingMemoryBound(to: CChar.self)) else { throw Problem.other }
            if name != ".", name != "..", name != ".DS_Store" { names.append(name) }
        }
    }

    func hasData() throws -> Bool {
        for name in try names() where name != DataStore.marker {
            let kind = try info(name).st_mode & S_IFMT
            if kind == S_IFSOCK || kind == S_IFIFO { continue }
            if name != "service" || kind != S_IFDIR { return true }
            let service = try Directory(name, in: self)
            for child in try service.names() where child != "lock" && child != ChatPlace.accounts {
                let kind = try service.info(child).st_mode & S_IFMT
                if kind != S_IFSOCK && kind != S_IFIFO { return true }
            }
        }
        return false
    }

    private func info(_ name: String) throws -> stat {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Problem.system() }
        return info
    }

    func inventory(
        copyingTo copy: Directory? = nil, disk: PrivateFolder.Disk = .init(), original: Bool = false, withAccounts: Bool = true,
        prefix: String = ""
    ) throws -> [String: String] {
        var contents: [String: String] = [:]
        guard prefix.utf8.count < 4096 else { throw Problem.other }
        if !original { _ = try inode() }
        for name in try names() {
            let path = prefix + name
            if !withAccounts, path == RestorePoints.accounts { continue }
            try Task.checkCancellation()
            let info = try info(name)
            // PrivateFolder's unfinished root writes are discarded at startup, including a pending marker.
            if original, prefix.isEmpty, info.st_mode & S_IFMT == S_IFREG, name.hasPrefix("."), name.hasSuffix(".tmp"),
               UUID(uuidString: String(name.dropFirst().dropLast(4))) != nil { continue }
            switch info.st_mode & S_IFMT {
            case S_IFSOCK, S_IFIFO: continue
            case S_IFLNK:
                contents[path] = try link(name, copyingTo: copy)
            case S_IFDIR:
                let from = try Directory(name, in: self)
                let to = try copy.map { try Directory(name, in: $0, create: true) }
                contents[path + "/"] = ""
                let nested = try from.inventory(
                    copyingTo: to, disk: disk, original: original, withAccounts: withAccounts, prefix: path + "/"
                )
                contents.merge(nested) { _, _ in "" }
            case S_IFREG:
                if !original, info.st_mode & 0o7777 != 0o600 || info.st_nlink != 1 { throw Problem.noAccess }
                contents[path] = try digest(name, size: info.st_size, copyingTo: copy, disk: disk)
            default: throw Problem.other
            }
        }
        try copy?.sync()
        return contents
    }

    /// Keep the target bytes even when the link is relative, dangling or not UTF-8.
    private func link(_ name: String, copyingTo copy: Directory?) throws -> String {
        var target = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlinkat(fd, name, &target, Int(PATH_MAX))
        guard count >= 0 else { throw Problem.system() }
        guard count < Int(PATH_MAX) else { throw Problem.other }
        if let copy, symlinkat(target, copy.fd, name) != 0 { throw Problem.system() }
        return "link:" + Data(target.prefix(count).map(UInt8.init(bitPattern:))).base64EncodedString()
    }

    private func digest(_ name: String, size: off_t, copyingTo copy: Directory?, disk: PrivateFolder.Disk) throws -> String {
        let input = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw Problem.system() }
        let source = FileHandle(fileDescriptor: input, closeOnDealloc: true)
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid()
        else { throw Problem.other }
        let destination = try copy.map { folder in
            let file = openat(folder.fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw Problem.system() }
            return FileHandle(fileDescriptor: file, closeOnDealloc: true)
        }
        var digest = SHA256()
        var count: off_t = 0
        do {
            while let data = try source.read(upToCount: 256 << 10), !data.isEmpty {
                try Task.checkCancellation()
                count += off_t(data.count)
                guard count <= size else { throw Problem.other }
                digest.update(data: data)
                if let destination { try disk.write(destination, data) }
            }
        } catch { throw Problem.disk(error) }
        guard count == size else { throw Problem.other }
        if let destination {
            guard fchmod(destination.fileDescriptor, 0o600) == 0, disk.sync(destination.fileDescriptor) == 0
            else { throw Problem.system() }
        }
        return Data(digest.finalize()).base64EncodedString()
    }
}
