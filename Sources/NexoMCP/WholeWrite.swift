import Foundation

/// All of it, one part after the other. False when nobody is there to hear.
func writeAll(
    _ data: Data, to descriptor: Int32, by send: (Int32, UnsafeRawPointer?, Int) -> Int = { write($0, $1, $2) }
) -> Bool {
    var rest = data[...]
    while !rest.isEmpty {
        let count = rest.withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count) }
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { return false }
        rest = rest.dropFirst(count)
    }
    return true
}
