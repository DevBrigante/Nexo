import Foundation

/// Asks a CLI one thing about the account or the folder, in a process of its own that never gets a message. The caller owns the process
/// and the time that it may take.
package struct ChatDiscovery: Sendable {
    package enum Question: Equatable, Sendable {
        case usage
        /// Of the ones that are valid in this folder.
        case skills(folder: String)
    }

    package enum Answer: Equatable, Sendable {
        case usage([ChatUsageWindow])
        case skills(ChatSkillList)
        case signedOut
        /// This version, or this kind of account, does not tell it.
        case unsupported
        case failed
    }

    private enum Step { case initialize, account, usage, skills }

    /// More than any of them says before the answer.
    private static let maximumLines = 1024
    /// To read the account does not make the CLI sign in again.
    private static let renewal = "refreshToken"

    package let provider: ChatProvider
    package let question: Question
    private var step = Step.initialize
    private var requestID: Int64 = 0
    private let claudeRequest = "nexo-" + UUID().uuidString.lowercased()
    private var lines = 0
    private var output = Data()

    /// `nil` when the CLI has no way to be asked. Claude Code tells of the usage only with an answer, and Antigravity of its commands only
    /// in a session.
    package init?(provider: ChatProvider, question: Question) {
        switch (provider, question) {
        case (.codex, _), (.claudeCode, .skills), (.antigravity, .usage): break
        case (.claudeCode, .usage), (.antigravity, .skills): return nil
        }
        self.provider = provider
        self.question = question
    }

    package mutating func start() throws -> [Data] {
        switch provider {
        case .codex:
            return [try ask("initialize", [
                "clientInfo": ["name": "nexo", "title": "Nexo", "version": "1"], "capabilities": ["experimentalApi": false],
            ])]
        case .claudeCode:
            return [try Wire.encode(["type": "control_request", "request_id": claudeRequest, "request": ["subtype": "initialize"]])]
        // It answers by itself, and ends.
        case .antigravity: return []
        }
    }

    private mutating func ask(_ method: String, _ params: WireObject) throws -> Data {
        requestID += 1
        return try Wire.encode(["id": requestID, "method": method, "params": params])
    }

    /// What goes next to the CLI, or the answer. Nothing else matters after the answer.
    package mutating func receive(_ line: Data) -> (writes: [Data], answer: Answer?) {
        lines += 1
        guard lines <= Self.maximumLines else { return ([], .failed) }
        if provider == .antigravity {
            guard output.count + line.count < 1 << 20 else { return ([], .failed) }
            output.append(line)
            output.append(32)
            return ([], nil)
        }
        // A CLI may write something that is not of the protocol before it starts.
        guard let frame = try? Wire.decode(line) else { return ([], nil) }
        do {
            return provider == .codex ? try codex(frame) : ([], claude(frame))
        } catch {
            return ([], .failed)
        }
    }

    /// The process is over without an answer before. Antigravity only then said all of it.
    package func finished(exitCode: Int32?) -> Answer {
        guard provider == .antigravity, exitCode == 0, let object = try? Wire.decode(output), let windows = ChatUsageReader.antigravity(object)
        else { return .failed }
        return windows.isEmpty ? .unsupported : .usage(windows)
    }

    private mutating func codex(_ frame: WireObject) throws -> ([Data], Answer?) {
        // What it asks or tells by itself is of a conversation, and there is none.
        guard frame["method"] == nil, WireID(frame["id"]) == .number(requestID) else { return ([], nil) }
        guard let result = frame["result"] as? WireObject, frame["error"] == nil else {
            let isUnknown = WireID((frame["error"] as? WireObject)?["code"]) == .number(-32601)
            return ([], isUnknown ? .unsupported : .failed)
        }
        switch step {
        case .initialize:
            let hello = try Wire.encode(["method": "initialized"])
            switch question {
            case .usage:
                step = .account
                return ([hello, try ask("account/read", [Self.renewal: false])], nil)
            case .skills(let folder):
                step = .skills
                return ([hello, try ask("skills/list", ["cwds": [folder]])], nil)
            }
        case .account:
            guard let account = result["account"] as? WireObject else {
                return ([], Wire.flag(result["requiresOpenaiAuth"]) == false ? .unsupported : .signedOut)
            }
            // A key pays for what it uses, and has no window. Whose account it is stays here.
            guard account["type"] as? String == "chatgpt" else { return ([], .unsupported) }
            step = .usage
            return ([try ask("account/rateLimits/read", [:])], nil)
        case .usage:
            guard let windows = ChatUsageReader.codex(result) else { return ([], .failed) }
            return ([], windows.isEmpty ? .unsupported : .usage(windows))
        case .skills:
            guard case .skills(let folder) = question, let list = ChatSkillList.codex(result, folder: folder) else { return ([], .failed) }
            return ([], .skills(list))
        }
    }

    private func claude(_ frame: WireObject) -> Answer? {
        guard frame["type"] as? String == "control_response", let response = frame["response"] as? WireObject,
              response["request_id"] as? String == claudeRequest else { return nil }
        guard response["subtype"] as? String == "success" else { return .failed }
        return ChatSkillList.claude(response["response"] as? WireObject).map(Answer.skills) ?? .unsupported
    }
}
