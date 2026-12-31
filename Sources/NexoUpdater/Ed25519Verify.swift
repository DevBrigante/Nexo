import CryptoKit
import Darwin
import Foundation

/// Maximum update archive size accepted for pre-extraction Ed25519 verification (512 MiB).
private let maxArchiveBytes: UInt64 = 512 * 1024 * 1024

/// Verifies an Ed25519 signature over a regular file owned by the current user without following symlinks.
/// Reads directly from the opened descriptor to avoid TOCTOU between stat and read.
/// Returns 1 on valid signature with exact expected length, 0 otherwise.
@_cdecl("nexo_verify_ed25519_file")
public func nexoVerifyEd25519File(
    _ path: UnsafePointer<CChar>,
    _ publicKey: UnsafePointer<UInt8>,
    _ signature: UnsafePointer<UInt8>,
    _ expectedLength: UInt64
) -> Int32 {
    guard expectedLength > 0, expectedLength <= maxArchiveBytes else { return 0 }

    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return 0 }
    defer { close(fd) }

    var info = stat()
    guard fstat(fd, &info) == 0,
          (info.st_mode & S_IFMT) == S_IFREG,
          info.st_uid == getuid(),
          info.st_size > 0,
          UInt64(info.st_size) == expectedLength
    else { return 0 }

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
        // Confirm EOF so a concurrently growing file cannot bypass exact-length verification.
        var trailing: UInt8 = 0
        var extra: Int
        repeat { extra = read(fd, &trailing, 1) } while extra < 0 && errno == EINTR
        return extra == 0
    }
    guard readOK else { return 0 }

    let keyBytes = Data(bytes: publicKey, count: 32)
    let sigBytes = Data(bytes: signature, count: 64)
    guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyBytes) else { return 0 }
    return key.isValidSignature(sigBytes, for: payload) ? 1 : 0
}
