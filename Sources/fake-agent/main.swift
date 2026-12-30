import Darwin

// Stands for an agent in the tests, copied or linked with the name of the real one. It does nothing, and never goes into
// the app.
//
// Invoked as `node`, it starts the `codex` that sits next to the script, when there is one. With `--child <path>`, it
// starts that program. Both stay in the same process group, as the real ones do. With `--hook <script>`, a shell runs it.

let arguments = CommandLine.arguments
let invokedName = arguments[0].split(separator: "/").last.map(String.init) ?? ""

func child() -> String? {
    if let i = arguments.firstIndex(of: "--child"), i + 1 < arguments.count { return arguments[i + 1] }
    guard invokedName == "node", arguments.count > 1, let script = realpath(arguments[1], nil) else { return nil }
    defer { free(script) }
    let neighbor = String(cString: script).split(separator: "/").dropLast().map { "/" + $0 }.joined() + "/codex"
    return access(neighbor, X_OK) == 0 ? neighbor : nil
}

if let child = child() {
    var pid: pid_t = 0
    var childArguments = [strdup("codex"), nil]
    guard posix_spawn(&pid, child, nil, nil, &childArguments, environ) == 0 else { exit(1) }
}

if let i = arguments.firstIndex(of: "--hook"), i + 1 < arguments.count {
    var pid: pid_t = 0
    var shellArguments = [strdup("sh"), strdup(arguments[i + 1]), nil]
    guard posix_spawn(&pid, "/bin/sh", nil, nil, &shellArguments, environ) == 0 else { exit(1) }
}

// Ends along with whoever started it, so that no test leaves one behind.
let parent = getppid()
while getppid() == parent { usleep(100_000) }
