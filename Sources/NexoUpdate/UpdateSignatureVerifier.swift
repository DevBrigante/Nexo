import CryptoKit
import Darwin
import Foundation

/// Verifies an Ed25519 signature over a regular file owned by the current user without following symlinks.
/// Mirrors `nexo_verify_ed25519_file` in `Sources/NexoUpdater/Ed25519Verify.swift`.
package enum UpdateSignatureVerifier {
    package static let maxArchiveBytes: UInt64 = 512 * 1024 * 1024

    package static func verify(
        file url: URL,
        publicKey: Data,
        signature: Data,
        expectedLength: UInt64
    ) -> Bool {
        guard publicKey.count == 32, signature.count == 64,
              expectedLength > 0, expectedLength <= maxArchiveBytes,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
        else { return false }

        let path = url.path(percentEncoded: false)
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              info.st_size > 0,
              UInt64(info.st_size) == expectedLength
        else { return false }

        let count = Int(expectedLength)
        var payload = Data(count: count)
        let readOK: Bool = payload.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < count {
                let got = read(fd, base + offset, count - offset)
                if got > 0 {
                    offset += got
                    continue
                }
                if got < 0 && errno == EINTR { continue }
                return false
            }
            var trailing: UInt8 = 0
            var extra: Int
            repeat { extra = read(fd, &trailing, 1) } while extra < 0 && errno == EINTR
            return extra == 0
        }
        guard readOK else { return false }
        return key.isValidSignature(signature, for: payload)
    }
}
