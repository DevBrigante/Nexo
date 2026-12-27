import Foundation

/// Runs a program until it ends, with everything it prints. Waits outside the threads the async tests share: blocking those
/// delays every other test, and some have a deadline.
public func run(
    _ program: String, _ arguments: [String], environment: [String: String] = [:]
) async throws -> (code: Int32, output: String) {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(with: Result {
                let process = Process(), pipe = Pipe()
                process.executableURL = URL(filePath: program)
                process.arguments = arguments
                process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
                process.standardOutput = pipe
                process.standardError = pipe
                try process.run()
                let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
                process.waitUntilExit()
                return (process.terminationStatus, String(decoding: data, as: UTF8.self))
            })
        }
    }
}
