// The Ed25519 key of the updates, for the release scripts. The private half only ever comes and goes through pipes.
//
//   ed25519 generate                                   prints a new private seed, in the format of Sparkle's sign_update
//   ed25519 public                                     reads a seed from standard input and prints its public key
//   ed25519 verify <public key> <signature> <file>     checks the signature of a file
//   ed25519 verify-feed <public key> <feed>            checks the signature that Sparkle writes at the end of a feed
import CryptoKit
import Foundation

func stop(_ why: String, _ status: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("ed25519: \(why)\n".utf8))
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
default:
    stop("unknown command", 64)
}
