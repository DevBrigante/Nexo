import Foundation

/// Tells when a file may have changed, or when another came to its place. The system does the waiting: nothing runs, and nothing
/// asks the disk again, while nobody touches it. It ends with this object.
public final class FileWatch: @unchecked Sendable {
    private let sources: [any DispatchSourceFileSystemObject]

    /// It may take long on a disk that is slow to answer. `nil` when not even the folder is there. A change that is told may have
    /// been of another file in the same folder, and who hears of it looks at the file and watches it again.
    public init?(_ file: UserFile, onChange: @escaping @Sendable () -> Void) {
        let queue = DispatchQueue(label: "nexo.file-watch", target: .global(qos: .utility))
        func watch(_ descriptor: Int32, _ events: DispatchSource.FileSystemEvent) -> any DispatchSourceFileSystemObject {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: events, queue: queue)
            source.setEventHandler(handler: onChange)
            source.setCancelHandler { close(descriptor) }
            source.activate()
            return source
        }
        let folder = UserFile.openFolder(file.folder, O_EVTONLY)
        guard folder >= 0 else { return nil }
        // Most programs write another file and give it the name of this one.
        var sources = [watch(folder, [.write, .delete, .rename, .revoke])]
        let own = openat(folder, file.name, O_EVTONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if own >= 0 { sources.append(watch(own, [.write, .extend, .attrib, .delete, .rename, .revoke])) }
        self.sources = sources
    }

    deinit { sources.forEach { $0.cancel() } }
}
