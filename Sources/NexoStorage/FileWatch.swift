import Foundation

/// Tells when a file may have changed, or when another came to its place. The system does the waiting: nothing runs, and nothing
/// asks the disk again, while nobody touches it. It ends with this object.
public final class FileWatch: @unchecked Sendable {
    private let sources: [any DispatchSourceFileSystemObject]

    /// It may take long on a disk that is slow to answer. While the folder is not there, as when another branch does not have
    /// it, this tells of the nearest one that is. `nil` when none can be watched. A change that is told may have been of another
    /// file in the same folder, and who hears of it looks at the file and watches it again.
    public init?(_ file: UserFile, onChange: @escaping @Sendable () -> Void) {
        let queue = DispatchQueue(label: "nexo.file-watch", target: .global(qos: .utility))
        func watch(_ descriptor: Int32, _ events: DispatchSource.FileSystemEvent) -> any DispatchSourceFileSystemObject {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: events, queue: queue)
            source.setEventHandler(handler: onChange)
            source.setCancelHandler { close(descriptor) }
            source.activate()
            return source
        }
        var path = file.folder, missing: String?
        while true {
            let folder = UserFile.openFolder(path, O_EVTONLY)
            guard folder >= 0 else {
                guard UserFile.Problem() == .missing, path != "/", let slash = path.lastIndex(of: "/") else { return nil }
                missing = path
                path = slash == path.startIndex ? "/" : String(path[..<slash])
                continue
            }
            // Most programs write another file and give it the name of this one.
            let source = watch(folder, [.write, .delete, .rename, .revoke])
            guard let below = missing else {
                let own = openat(folder, file.name, O_EVTONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                sources = [source] + (own < 0 ? [] : [watch(own, [.write, .extend, .attrib, .delete, .rename, .revoke])])
                return
            }
            let back = UserFile.openFolder(below, O_EVTONLY)
            guard back >= 0 else {
                sources = [source]
                return
            }
            // It came back before anybody was watching.
            close(back)
            source.cancel()
            (path, missing) = (file.folder, nil)
        }
    }

    deinit { sources.forEach { $0.cancel() } }
}
