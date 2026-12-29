import Foundation

/// Matching keys only. All disk and Git access uses the original bytes.
enum LocalFilePolicy {
    static func key(_ component: String) -> String {
        let folded = component.precomposedStringWithCompatibilityMapping.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX")
        )
        var result = String(folded.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint })
        while result.last == "." || result.last == " " { result.removeLast() }
        return result
    }

    private static let privateNames: Set<String> = [
        ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".netrc", "_netrc", ".npmrc", ".pypirc",
        ".git-credentials", ".vault-token", "kubeconfig", "google-services.json", "googleservice-info.plist",
        ".git", ".gitattributes", ".gitmodules",
    ]
    private static let prefixes = [".env", ".yarnrc", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519"]
    private static let caches: Set<String> = [
        "node_modules", "__pycache__", ".build", "deriveddata", ".cache", ".gradle", ".next", ".turbo", ".ds_store",
    ]
    private static let outputs: Set<String> = ["build", "dist", "out", "target", "coverage"]
    private static let dataTypes: Set<String> = [
        "json", "yml", "yaml", "toml", "ini", "cfg", "conf", "properties", "plist", "xml", "csv", "txt",
    ]
    private static let words = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(?:credentials?|credenciais|secrets?|segredos?|passwords?|senhas?|tokens?|apikey|service-account)(?![\p{L}\p{N}])"#
    )
    private static let privateTypes = try! NSRegularExpression(
        pattern: #"\.(pem|key|p8|p12|pfx|ppk|jks|keystore|keychain-db|kdbx|gpg|mobileprovision)(?![\p{L}\p{N}])"#
    )

    static func allows(_ path: String, tracked: Bool) -> Bool {
        let parts = GitCommand.parts(path)
        guard let last = parts.last, parts.count <= 64, parts.joined(separator: "/").utf8.elementsEqual(path.utf8),
              !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0.properties.isBidiControl })
        else { return false }
        var name = key(last)
        // A backup of a data file still contains data.
        while let suffix = [".bak", ".old", ".backup", ".orig", "~"].first(where: { name.hasSuffix($0) }) {
            name.removeLast(suffix.count)
        }
        let ext = (name as NSString).pathExtension
        let data = ext.isEmpty || dataTypes.contains(ext)
        for part in parts {
            let name = key(part)
            guard !name.isEmpty, !name.utf8.contains(47), !privateNames.contains(name),
                  !prefixes.contains(where: { name.hasPrefix($0) }), !caches.contains(name),
                  tracked || !outputs.contains(name) else { return false }
            let range = NSRange(location: 0, length: name.utf16.count)
            if privateTypes.firstMatch(in: name, range: range) != nil { return false }
            if data && words.firstMatch(in: name, range: range) != nil { return false }
        }
        return true
    }

    /// Look for ASCII markers even in a file with a BOM, bad UTF-8 or a binary prefix.
    private static let markers = try! NSRegularExpression(
        pattern: #"-----BEGIN [A-Za-z0-9 -]{0,64}PRIVATE KEY-----|AKIA[A-Z0-9]{16}|gh[pos]_[a-zA-Z0-9]{36}|github_pat_|xox[abprs]-|sk-[a-zA-Z0-9_-]{20}"#
    )

    static func containsSecret(_ bytes: Data) -> Bool {
        let text = String(decoding: bytes, as: UTF8.self)
        return markers.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }
}
