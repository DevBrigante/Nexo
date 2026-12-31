// What the release scripts need and macOS has no command for. A private key only ever comes and goes through pipes.
//
//   helper generate                                   prints a new private seed, in the format of Sparkle's sign_update
//   helper public                                     reads a seed from standard input and prints its public key
//   helper verify <public key> <signature> <file>     checks the signature of a file
//   helper verify-feed <public key> <feed>            checks the signature that Sparkle writes at the end of a feed
//   helper is-locked <keychain>                       is it locked? Never asks for anything
import CryptoKit
import Foundation
import Security

func stop(_ why: String, _ status: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("helper: \(why)\n".utf8))
    exit(status)
}

func isSigned(_ content: Data, by publicKey: String, with signature: String) -> Bool {
    guard let keyBytes = Data(base64Encoded: publicKey), let signatureBytes = Data(base64Encoded: signature),
          let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyBytes) else { return false }
    return key.isValidSignature(signatureBytes, for: content)
}

func contents(_ path: String) -> Data {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { stop("could not read the file") }
    return data
}

let arguments = CommandLine.arguments
switch (arguments.dropFirst().first, arguments.count) {
case ("generate", 2):
    print(Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString())
case ("public", 2):
    guard let line = readLine(), let seed = Data(base64Encoded: line),
          let pair = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { stop("not a seed") }
    print(pair.publicKey.rawRepresentation.base64EncodedString())
case ("verify", 5):
    guard isSigned(contents(arguments[4]), by: arguments[2], with: arguments[3]) else { stop("wrong signature") }
case ("verify-feed", 4):
    // The signed part is everything before the block, which has to be the very end of the file.
    let feed = contents(arguments[3])
    guard let start = feed.range(of: Data("<!-- sparkle-signatures:\n".utf8), options: .backwards)?.lowerBound,
          let block = String(data: feed[start...], encoding: .utf8) else { stop("the feed is not signed") }
    let lines = block.components(separatedBy: "\n")
    guard lines.count == 5, lines[1].hasPrefix("edSignature: "), lines[2] == "length: \(start)", lines[3] == "-->", lines[4].isEmpty
    else { stop("the signature of the feed is not in the known format") }
    guard isSigned(Data(feed[..<start]), by: arguments[2], with: String(lines[1].dropFirst("edSignature: ".count)))
    else { stop("wrong signature") }
case ("is-locked", 3):
    var keychain: SecKeychain?
    var status = SecKeychainStatus()
    guard SecKeychainOpen(arguments[2], &keychain) == errSecSuccess, let keychain,
          SecKeychainGetStatus(keychain, &status) == errSecSuccess else { stop("could not read the keychain", 2) }
    exit(status & kSecUnlockStateStatus == 0 ? 0 : 1)
default:
    stop("unknown command", 64)
}
