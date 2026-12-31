import Foundation

/// Tells what looks like a credential or an e-mail, which Nexo never writes in a file of its own. It is a net for what somebody
/// pastes by mistake: a secret without any known shape or name may still pass.
enum PrivateText {
    private static let prefixes = [
        "sk-", "sk_", "pk_live_", "rk_", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-", "xoxa-", "xoxb-", "xoxp-",
        "xoxr-", "xoxs-", "xapp-", "akia", "asia", "aiza", "ya29.", "npm_", "hf_", "lin_api_", "ntn_", "secret_", "eyj",
    ]
    /// The end of the name of an option, a variable or a header that carries one.
    private static let secretNames = [
        "token", "secret", "password", "passwd", "passphrase", "pwd", "credential", "credentials", "authorization", "bearer",
        "apikey", "api-key", "access-key", "secret-key", "private-key", "auth-key", "cookie",
    ]
    /// The same, but these and `-key` also say other things, as in `auth:login` or `--tls-key /etc/server.key`.
    private static let looseNames = ["auth", "sig", "signature"]
    private static let openKeys: Set<String> = ["public", "primary", "foreign", "sort", "partition", "cache"]
    /// With these before `key`, and nothing else besides whose it is, `ABC` or `ABC-1` names a place in Jira or Confluence.
    private static let placeKeys: Set<String> = ["project", "space", "issue"]
    private static let placeOwners: Set<String> = ["jira", "confluence", "atlassian", "default"]
    /// With these before `key`, a program takes the path of a file. With any other, as in `--openai-key`, it takes the key itself.
    private static let fileKeys: Set<String> = [
        "ssh", "private", "tls", "ssl", "client", "server", "host", "identity", "cert", "certificate", "ca", "deploy",
    ]
    /// They tell that there is nothing, whatever the name.
    private static let emptyValues: Set<String> = ["", "null", "none", "true", "false"]
    /// They tell how to sign in, and not with what, but only in `auth`. In a password they are the password.
    private static let authModes: Set<String> = ["yes", "no", "basic", "bearer", "token", "oauth", "oauth2", "browser"]
    /// How an option that takes no value starts, as in `--no-auth`.
    private static let switches: Set<String> = ["no", "skip", "disable", "enable", "require", "allow"]
    private static let reference = "\u{FFFC}"

    static func hasEmail(_ text: String) -> Bool { text.contains(/[^\s@]@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/) }

    /// `${NAME}` is not a secret: it says where the value is, and the value stays out.
    static func hasSecret(_ text: String) -> Bool {
        let text = withoutReferences(text)
        if text.contains("-----BEGIN") || text.contains(/:\/\/[^\/\s@:]*:[^\/\s@]+@/) { return true }
        if text.contains(/(?i)\bbearer\s+[a-z0-9+\/=._~-]{8,}/) { return true }
        return text.split(whereSeparator: { !isTokenCharacter($0) }).contains(where: isToken)
    }

    /// The arguments of a program, where the value of an option may come in the next one.
    static func hasSecret(arguments: [String]) -> Bool {
        for (index, argument) in arguments.enumerated() {
            // `git@` is how an address of a repository starts, for everybody.
            if hasSecret(argument) || hasEmail(argument.replacing("git@", with: "")) || hasSecretPair(argument) { return true }
            guard argument.hasPrefix("-"), !argument.contains(where: isSeparator), index + 1 < arguments.count else { continue }
            let value = arguments[index + 1], isSwitch = words(of: argument).first.map(switches.contains) ?? false
            if !isSwitch, !value.hasPrefix("-"), isSecret(value, of: argument) { return true }
        }
        return false
    }

    /// A name and its value anywhere in the text: `--header=X-Api-Key: …`, `-e NAME=…`, the query of an address or JSON.
    static func hasSecretPair(_ text: String) -> Bool {
        let text = withoutReferences(text, by: reference)
        func isQuote(_ character: Character) -> Bool { "\"'\\".contains(character) || character.isWhitespace }
        return text.indices.contains { separator in
            guard isSeparator(text[separator]) else { return false }
            let name = String(text[..<separator].reversed().drop(while: isQuote).prefix(while: isTokenCharacter).reversed())
            guard !name.isEmpty, isSecretName(name) else { return false }
            let rest = text[text.index(after: separator)...]
            if text[separator] == ":", !isStrictName(name), !(rest.first.map(isQuote) ?? false) { return false }
            let value = rest.drop { isQuote($0) || $0 == "&" || $0 == "}" }.prefix { !"\"'&}".contains($0) && !$0.isNewline }
            return isSecret(String(value), of: name)
        }
    }

    /// Whether this is the value itself, and not where it is.
    static func isSecret(_ value: String, of name: String) -> Bool {
        let value = withoutReferences(value, by: reference).replacing(/(?i)\b(bearer|basic|token)\s+(?=\u{FFFC})/, with: "")
            .replacing(reference, with: "").trimming { $0.isWhitespace || ",;\\".contains($0) }
        guard isSecretName(name), !emptyValues.contains(value.lowercased()) else { return false }
        let words = words(of: name)
        if words.last == "auth", authModes.contains(value.lowercased()) { return false }
        if words.last == "key", words.count > 1, placeKeys.contains(words[words.count - 2]),
           words.dropLast(2).allSatisfy(placeOwners.contains),
           value.wholeMatch(of: /[A-Z][A-Z0-9]{1,9}(-[0-9]{1,9})?/) != nil { return false }
        return !(isFileName(words) && isKeyFile(value))
    }

    private static func isFileName(_ words: [String]) -> Bool {
        switch words.last {
        case "key": words.count > 1 && fileKeys.contains(words[words.count - 2])
        case "credential", "credentials":
            !words.contains { word in word.hasPrefix("api") || ["secret", "token", "password"].contains(where: word.contains) }
        default: false
        }
    }

    /// By a folder and how the name of the file ends. Either one alone tells nothing: base64 has `/` too, and a password may
    /// end in `.key`. For a file without a folder, the person writes `./` before it.
    private static func isKeyFile(_ value: String) -> Bool {
        value.wholeMatch(of: /(?i)~?[\w.@\/-]*\/[\w.@-]+\.(pem|key|json|p12|pfx|p8|ppk|crt|cer|der|jks|pub)/) != nil
            || value.wholeMatch(of: /~?[\w.@\/-]*\/id_(rsa|dsa|ecdsa|ed25519)/) != nil
    }

    private static func isSecretName(_ name: String) -> Bool {
        let words = words(of: name)
        if words.last == "key", words.count > 1, !openKeys.contains(words[words.count - 2]) { return true }
        return isStrictName(name) || words.last.map(looseNames.contains) ?? false
    }

    private static func isStrictName(_ name: String) -> Bool {
        let name = words(of: name).joined(separator: "-")
        return secretNames.contains { name == $0 || name.hasSuffix("-" + $0) || ($0.count > 5 && name.hasSuffix($0)) }
    }

    /// `--api-key`, `API_KEY` and `apiKey` are the same.
    private static func words(of name: String) -> [String] {
        var words = [""], wasUpper = true
        for character in name {
            let isBetween = "-_.".contains(character) || character.isWhitespace
            if isBetween || (character.isUppercase && !wasUpper) { words.append("") }
            if !isBetween { words[words.count - 1] += character.lowercased() }
            wasUpper = isBetween || character.isUppercase
        }
        return words.filter { !$0.isEmpty }
    }

    private static func isSeparator(_ character: Character) -> Bool { character == "=" || character == ":" }

    private static func withoutReferences(_ text: String, by mark: String = "") -> String {
        text.replacing(/\$\{[A-Za-z_][A-Za-z0-9_]*\}/, with: mark)
    }

    private static func isTokenCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || "_-.".contains(character))
    }

    private static func isToken(_ word: Substring) -> Bool {
        let lower = word.lowercased()
        if let prefix = prefixes.first(where: lower.hasPrefix) {
            let rest = lower.dropFirst(prefix.count)
            if rest.count >= 12, rest.contains(where: \.isNumber) { return true }
        }
        // Long, and with the mix that nobody writes by hand. A UUID, a commit and a digest have no upper and lower case together.
        return word.count >= 32 && word.contains(where: \.isNumber) && word.contains(where: \.isUppercase)
            && word.contains(where: \.isLowercase) && !word.contains(".")
    }
}

extension StringProtocol {
    fileprivate func trimming(while isOut: (Character) -> Bool) -> String {
        String(drop(while: isOut).reversed().drop(while: isOut).reversed())
    }
}
