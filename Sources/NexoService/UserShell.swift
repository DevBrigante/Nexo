import Foundation

/// The shell of the macOS account and the environment it opens with.
public struct UserShell: Sendable {
    public var path: String
    public var environment: [String: String]
    /// Empty for the account shell: Nexo adds nothing to it.
    var options: [String] = []

    public init(path: String, environment: [String: String]) {
        self.path = path
        self.environment = environment
    }

    /// "zsh"
    public var name: String { URL(filePath: path).lastPathComponent }

    /// The dash before the name is how macOS asks for a login shell.
    var arguments: [String] { ["-" + name] + options }

    /// Reads the account again on every call: the user may change shells while the service is up.
    public static func fromAccount(serviceEnvironment: [String: String] = ProcessInfo.processInfo.environment) -> UserShell {
        var path = "/bin/zsh"
        var home = NSHomeDirectory()
        var user = NSUserName()
        if let account = getpwuid(getuid())?.pointee {
            if let shell = account.pw_shell, shell.pointee != 0 { path = String(cString: shell) }
            if let folder = account.pw_dir { home = String(cString: folder) }
            if let name = account.pw_name { user = String(cString: name) }
        }

        // From scratch: nothing from the service environment gets through, except the session's SSH agent.
        var environment = [
            "HOME": home,
            "USER": user,
            "LOGNAME": user,
            "SHELL": path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": temporaryFolder,
            "LANG": language(),
            "TERM": "xterm-256color",
            "COLORTERM": "truecolor",
            "TERM_PROGRAM": "Nexo",
        ]
        environment["SSH_AUTH_SOCK"] = serviceEnvironment["SSH_AUTH_SOCK"]
        return UserShell(path: path, environment: environment)
    }

    private static var temporaryFolder: String {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count) > 0 else { return "/tmp/" }
        return String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    /// A language the system does not have would make programs fall back to ASCII and lose the accents.
    static func language(_ locale: Locale = .current) -> String {
        let name = "\(locale.language.languageCode?.identifier ?? "")_\(locale.region?.identifier ?? "").UTF-8"
        return FileManager.default.fileExists(atPath: "/usr/share/locale/\(name)") ? name : "en_US.UTF-8"
    }
}
