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
            if hasSecret(argument) || hasEmail(argument.replacing("git@", with: "")) { return true }
            if let separator = argument.firstIndex(where: { $0 == "=" || $0 == ":" }) {
                let value = argument[argument.index(after: separator)...]
                if isSecretName(argument[..<separator]), !isReference(String(value)) { return true }
            } else if argument.hasPrefix("-"), isSecretName(argument[...]), index + 1 < arguments.count {
                let value = arguments[index + 1]
                if !value.hasPrefix("-"), !isReference(value) { return true }
            }
        }
        return false
    }

    static func isSecretName(_ name: some StringProtocol) -> Bool {
        let name = name.lowercased().replacing("_", with: "-").trimming(while: { $0 == "-" || $0.isWhitespace })
        return secretNames.contains { name == $0 || name.hasSuffix("-" + $0) || ($0.count > 5 && name.hasSuffix($0)) }
    }

    /// Nothing besides references, and the word that comes before one in a header.
    private static func isReference(_ value: String) -> Bool {
        withoutReferences(value).replacing(/(?i)^\s*(bearer|basic|token)\s/, with: "").allSatisfy(\.isWhitespace)
    }

    private static func withoutReferences(_ text: String) -> String {
        text.replacing(/\$\{[A-Za-z_][A-Za-z0-9_]*\}/, with: "")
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
