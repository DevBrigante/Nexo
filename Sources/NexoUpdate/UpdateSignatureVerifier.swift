import CryptoKit
import Darwin
import Foundation

/// Locates and verifies downloaded update archives in Sparkle 2.11.2's 3-level PersistentDownloads layout
/// (`PersistentDownloads/<token>/<App Version>/<suggestedFilename>`).
/// Mirrors `locateDownloadedArchive` in `Sources/NexoUpdater/NexoUpdater.m` and `nexo_verify_ed25519_file`
/// in `Sources/NexoUpdater/Ed25519Verify.swift`.
package enum UpdateSignatureVerifier {
    package static let maxArchiveBytes: UInt64 = 512 * 1024 * 1024

    package struct LocatedArchive: Equatable, Sendable {
        package let file: URL
        package let tokenDirectory: URL
    }

    /// Walks up to 3 levels under `downloadsDir`, refusing any symlink or foreign-owned entry at every level
    /// and requiring exactly one regular file regardless of filename.
    package static func locateDownloadedArchive(in downloadsDir: URL) -> LocatedArchive? {
        let rootPath = downloadsDir.path(percentEncoded: false)
        var rootStat = stat()
        let myUid = getuid()
        guard lstat(rootPath, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR,
              rootStat.st_uid == myUid
        else { return nil }

        let fm = FileManager.default
        guard let level1 = try? fm.contentsOfDirectory(atPath: rootPath), !level1.isEmpty else { return nil }

        var matches: [LocatedArchive] = []
        for tokenName in level1 {
            let tokenURL = downloadsDir.appending(path: tokenName)
            var st1 = stat()
            guard lstat(tokenURL.path(percentEncoded: false), &st1) == 0,
                  st1.st_uid == myUid,
                  (st1.st_mode & S_IFMT) != S_IFLNK
            else { return nil }

            if (st1.st_mode & S_IFMT) == S_IFREG {
                matches.append(LocatedArchive(file: tokenURL, tokenDirectory: tokenURL))
                continue
            }
            guard (st1.st_mode & S_IFMT) == S_IFDIR,
                  let level2 = try? fm.contentsOfDirectory(atPath: tokenURL.path(percentEncoded: false))
            else { return nil }

            for folderName in level2 {
                let folderURL = tokenURL.appending(path: folderName)
                var st2 = stat()
                guard lstat(folderURL.path(percentEncoded: false), &st2) == 0,
                      st2.st_uid == myUid,
                      (st2.st_mode & S_IFMT) != S_IFLNK
                else { return nil }

                if (st2.st_mode & S_IFMT) == S_IFREG {
                    matches.append(LocatedArchive(file: folderURL, tokenDirectory: tokenURL))
                    continue
                }
                guard (st2.st_mode & S_IFMT) == S_IFDIR,
                      let level3 = try? fm.contentsOfDirectory(atPath: folderURL.path(percentEncoded: false))
                else { return nil }

                for fileName in level3 {
                    let fileURL = folderURL.appending(path: fileName)
                    var st3 = stat()
                    guard lstat(fileURL.path(percentEncoded: false), &st3) == 0,
                          st3.st_uid == myUid,
                          (st3.st_mode & S_IFMT) == S_IFREG
                    else { return nil }
                    matches.append(LocatedArchive(file: fileURL, tokenDirectory: tokenURL))
                }
            }
        }

        return matches.count == 1 ? matches[0] : nil
    }

    package static func verifyDownloadedArchive(
        in downloadsDir: URL,
        publicKey: Data,
        signature: Data,
        expectedLength: UInt64
    ) -> Bool {
        guard let located = locateDownloadedArchive(in: downloadsDir) else { return false }
        return verify(file: located.file, publicKey: publicKey, signature: signature, expectedLength: expectedLength)
    }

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
