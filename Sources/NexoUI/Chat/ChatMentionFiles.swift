import Foundation

/// The files that an `@` offers. The service looks at each one again before the message goes: this only keeps out of the list what
/// it would refuse.
enum ChatMentionFiles {
    private static let secretNames: Set<String> = [
        ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".netrc", "_netrc", ".npmrc", ".pypirc", ".git-credentials",
        ".vault-token", "kubeconfig", "google-services.json", "googleservice-info.plist", ".git", ".gitattributes", ".gitmodules",
    ]
    private static let secretStarts = [".env", ".yarnrc", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", "service_account"]
    private static let secretEnds = [
        ".env", ".pem", ".key", ".p8", ".p12", ".pfx", ".ppk", ".jks", ".keystore", ".keychain-db", ".kdbx", ".gpg", ".mobileprovision",
    ]
    private static let leftOut: Set<String> = [
        "node_modules", "__pycache__", ".build", "deriveddata", ".cache", ".gradle", ".next", ".turbo", ".ds_store",
    ]
    private static let depthLimit = 64

    /// `path` is inside the folder of the chat.
    static func isOffered(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, parts.count <= depthLimit, !path.unicodeScalars.contains(where: isUnseen) else { return false }
        return parts.allSatisfy { part in
            let name = part.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            return !name.isEmpty && name != "." && name != ".." && !secretNames.contains(name) && !leftOut.contains(name)
                && !secretStarts.contains(where: name.hasPrefix) && !secretEnds.contains(where: name.hasSuffix) && !name.contains(".env.")
        }
    }

    /// A name that turns the reading order around, or that has more than what shows.
    private static func isUnseen(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format && scalar != "\u{200D}"
    }

    /// The rest of a path of the disk, by bytes: the service looks for the same ones. `nil` out of these folders, which are two
    /// names of one.
    static func inside(_ folders: [String], _ path: String) -> String? {
        for folder in folders {
            let start = folder.hasSuffix("/") ? folder : folder + "/"
            guard path.utf8.starts(with: start.utf8), path.utf8.count > start.utf8.count else { continue }
            return String(decoding: path.utf8.dropFirst(start.utf8.count), as: UTF8.self)
        }
        return nil
    }

    static func candidates(_ paths: [String]) -> [ChatMentionCandidate] {
        paths.filter(isOffered).map { path in
            let parts = path.split(separator: "/")
            return ChatMentionCandidate(
                target: .file(path), name: parts.last.map(String.init) ?? path, place: parts.dropLast().joined(separator: "/")
            )
        }
    }
}
