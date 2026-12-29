import Foundation

/// Which worktree of a repository a folder is, by what Git keeps at both ends: the `.git` of the folder names its record in
/// the repository, and the record names the folder. The path alone does not tell. Its folder may have given its place to a
/// link, or to another repository. Starts no process.
struct WorktreeRecords {
    enum Owner: Equatable {
        /// The one the repository was made with, which has no record.
        case main
        /// `identity` is the same after Git moves it, and no other worktree of the repository gets it, not even one that
        /// comes to have the same name and folder.
        case linked(identity: String)
        /// It is of something else, or of nothing.
        case other
        /// The disk refused, for this reason.
        case unreadable(Int32)
    }

    /// Where Git keeps what is of all the worktrees.
    let common: String
    /// Where Git keeps what is of this one alone, some of its settings too. The same as `common` for the main one.
    let own: String

    /// `top` is a folder with a `.git`, without links. `nil` when that does not lead to a repository.
    init?(top: String) {
        var info = stat()
        guard stat(top + "/.git", &info) == 0,
              let own = LocalGit.gitFolder(top, info.st_mode).flatMap(GitCommand.resolved) else { return nil }
        self.own = own
        // Only the record of a worktree has this file.
        let pointer = own + "/commondir"
        if lstat(pointer, &info) != 0, errno == ENOENT {
            common = own
        } else {
            guard let shared = LocalGit.content(of: pointer), !shared.isEmpty,
                  let common = GitCommand.resolved(Self.path(shared, in: own)) else { return nil }
            self.common = common
        }
    }

    /// `folder` is written as Git tells it.
    func owner(of folder: String) -> Owner {
        let file = folder + "/.git"
        var info = stat()
        if stat(file, &info) != 0 { return Self.refusal(errno) }
        guard let target = LocalGit.gitFolder(folder, info.st_mode) else { return Self.reason(file, followingLinks: true) }
        guard let record = GitCommand.resolved(target) else { return Self.refusal(errno) }
        if record == common { return .main }

        let parts = GitCommand.parts(record)
        guard let name = parts.last, "/" + parts.dropLast().joined(separator: "/") == common + "/worktrees" else { return .other }
        // The path of a record does not prove whose it is: Git goes by what this says.
        guard let shared = LocalGit.content(of: record + "/commondir") else { return Self.reason(record + "/commondir") }
        guard GitCommand.resolved(Self.path(shared, in: record)) == common else { return .other }
        guard let back = LocalGit.content(of: record + "/gitdir") else { return Self.reason(record + "/gitdir") }
        let ending = "/.git"
        guard back.hasSuffix(ending) else { return .other }
        let place = String(back.dropLast(ending.count))
        // The text has to be the same: behind a link there may be another worktree of this same repository. Git may also
        // write a path from the record, and then it tells the folder without links.
        if FolderPlace.isAbsolute(place) {
            guard place == folder else { return .other }
        } else {
            guard let told = GitCommand.resolved(record + "/" + place), let here = GitCommand.resolved(folder)
            else { return Self.refusal(errno) }
            guard told == here else { return .other }
        }
        guard stat(record, &info) == 0 else { return Self.refusal(errno) }
        let birth = info.st_birthtimespec
        return .linked(identity: "\(name)@\(birth.tv_sec).\(birth.tv_nsec)")
    }

    /// The record that the folder says is its own. It proves nothing before `owner` says so.
    static func record(of folder: String) -> String? {
        var info = stat()
        guard stat(folder + "/.git", &info) == 0 else { return nil }
        return LocalGit.gitFolder(folder, info.st_mode).flatMap(GitCommand.resolved)
    }

    /// Whether Git has a worktree in this folder with one of these locks, whatever is in the folder now.
    func isLocked(_ folder: String, for reasons: [String]) -> Bool {
        let records = common + "/worktrees", names = (try? FileManager.default.contentsOfDirectory(atPath: records)) ?? []
        return names.contains {
            let record = records + "/" + $0
            // Without what is around it, as Git tells it in the list.
            guard let lock = LocalGit.content(of: record + "/locked")?.trimmingCharacters(in: .init(charactersIn: " \t\r\n")),
                  reasons.contains(lock) else { return false }
            return Self.leads(record, to: folder)
        }
    }

    /// Whether Git takes this record for the one of this folder, whatever is there now.
    static func leads(_ record: String, to folder: String) -> Bool {
        guard let back = LocalGit.content(of: record + "/gitdir") else { return false }
        return URL(filePath: path(back, in: record)).standardized.path(percentEncoded: false) == folder + "/.git"
    }

    private static func path(_ path: String, in folder: String) -> String {
        FolderPlace.isAbsolute(path) ? path : folder + "/" + path
    }

    private static func refusal(_ reason: Int32) -> Owner {
        [ENOENT, ENOTDIR, ELOOP, ENAMETOOLONG].contains(reason) ? .other : .unreadable(reason)
    }

    /// Why a file that is there gave nothing: the disk refuses it, or it is not one of Git. As it was read.
    private static func reason(_ file: String, followingLinks: Bool = false) -> Owner {
        let descriptor = open(file, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followingLinks ? 0 : O_NOFOLLOW_ANY))
        guard descriptor >= 0 else { return refusal(errno) }
        close(descriptor)
        return .other
    }
}
