import Foundation
import NexoProtocol

/// What the screen of a chat says about itself.
enum ChatTexts {
    static let empty = "Por onde começamos?"
    static let placeholder = "Escreva uma mensagem…"
    static let stopped = "Você parou a resposta"
    static let stopUnconfirmed = "Não deu para confirmar se o agente parou."
    static let goingBack = "Voltando a conversa…"
    static let didNotGoBack = "Não deu para voltar a conversa. Nada mudou."
    static let editFromHere = "Editar daqui"
    static let retry = "Tentar de novo"

    static func count(_ count: Int, _ one: String, _ many: String) -> String { "\(count) \(count == 1 ? one : many)" }

    /// `48 s`, `3 min`, `1 h 05`. Never less than nothing, whatever the clock of the Mac did.
    static func duration(_ seconds: Int) -> String {
        let seconds = max(0, seconds)
        if seconds < 60 { return "\(seconds) s" }
        if seconds < 3600 { return "\(seconds / 60) min" }
        let minutes = seconds % 3600 / 60
        return minutes == 0 ? "\(seconds / 3600) h" : "\(seconds / 3600) h \(minutes < 10 ? "0" : "")\(minutes)"
    }

    static func seconds(from start: Date, to now: Date) -> Int {
        let seconds = now.timeIntervalSince(start)
        // A date from outside may be any number, and not all of them fit.
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int(min(seconds, 359_999_999))
    }

    /// `210 KB`, `4,2 MB`. As the Finder counts.
    static func size(_ bytes: Int) -> String {
        let bytes = max(0, bytes)
        if bytes < 1000 { return "\(bytes) B" }
        var value = Double(bytes) / 1000, unit = 0
        let units = ["KB", "MB", "GB", "TB", "PB", "EB"]
        while value.rounded() >= 1000, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        guard unit > 0, value < 10 else { return "\(Int(value.rounded())) \(units[unit])" }
        let tenths = Int((value * 10).rounded())
        return tenths % 10 == 0 ? "\(tenths / 10) \(units[unit])" : "\(tenths / 10),\(tenths % 10) \(units[unit])"
    }

    // MARK: Above the field

    static func work(_ work: ChatWork, now: Date) -> String {
        switch work {
        case .idle: ""
        case .stopping: "Parando…"
        case .working(let since, let waiting):
            waiting.isEmpty ? "Trabalhando há \(duration(seconds(from: since, to: now)))" : waitingFor(waiting)
        case .subagents(let list):
            "\(count(list.count, "subagente continua", "subagentes continuam")) trabalhando"
        }
    }

    private static func waitingFor(_ list: [ChatWork.Waiting]) -> String {
        func part(_ kind: ChatWork.Waiting.Kind, _ one: String, _ many: String) -> String? {
            let count = list.count { $0.kind == kind }
            return count == 0 ? nil : Self.count(count, one, many)
        }
        let parts = [
            part(.chat, "chat", "chats"), part(.command, "comando", "comandos"), part(.subagent, "subagente", "subagentes"),
        ].compactMap(\.self)
        return "Esperando \(joined(parts))"
    }

    static func joined(_ parts: [String]) -> String {
        guard let last = parts.last, parts.count > 1 else { return parts.first ?? "" }
        return "\(parts.dropLast().joined(separator: ", ")) e \(last)"
    }

    // MARK: Lines of activity

    struct Part: Equatable, Sendable {
        var text: String
        /// What it is about stands out.
        var isStrong = false
    }

    static func activity(_ line: ChatActivityLine) -> [Part] {
        let verbs = Self.verbs(line.kind)
        let verb = switch line.state {
        case .running: verbs.running
        case .done: verbs.done
        case .failed: "Não conseguiu \(verbs.name)"
        case .stopped: "Parou de \(verbs.name)"
        case .unknown: "Não deu para confirmar se terminou de \(verbs.name)"
        }
        var parts = [Part(text: verb)]
        func add(_ text: String, isStrong: Bool = false) { parts.append(Part(text: text, isStrong: isStrong)) }
        switch line.subject {
        case .name(let name): add(" "); add(ChatPlainText.line(name), isStrong: true)
        case .count(let number):
            let names = Self.names(line.kind)
            add(" ")
            add(count(number, names.one, names.many), isStrong: true)
        case nil: break
        }
        if let target = line.target {
            add(" para ")
            add(ChatPlainText.line(target), isStrong: true)
        }
        if let search = line.search {
            add(line.state == .running ? " e procurando por " : " e procurou por ")
            add(ChatPlainText.line(search), isStrong: true)
        }
        return parts
    }

    private static func verbs(_ kind: ChatActivityLine.Kind) -> (running: String, done: String, name: String) {
        switch kind {
        case .command: ("Rodando", "Rodou", "rodar")
        case .read: ("Lendo", "Leu", "ler")
        case .search: ("Procurando por", "Procurou por", "procurar por")
        case .edit: ("Mudando", "Mudou", "mudar")
        case .tool: ("Usando", "Usou", "usar")
        case .message: ("Enviando", "Enviou", "enviar")
        case .chat: ("Criando", "Criou", "criar")
        case .subagent: ("Abrindo", "Abriu", "abrir")
        }
    }

    private static func names(_ kind: ChatActivityLine.Kind) -> (one: String, many: String) {
        switch kind {
        case .command: ("comando", "comandos")
        case .read, .edit: ("arquivo", "arquivos")
        case .search: ("texto", "textos")
        case .tool: ("ferramenta", "ferramentas")
        case .message: ("mensagem", "mensagens")
        case .chat: ("chat", "chats")
        case .subagent: ("subagente", "subagentes")
        }
    }

    // MARK: Messages and attachments

    /// What went wrong with a message, right below it. It never goes again by itself.
    static func delivery(_ delivery: ChatPersonMessage.Delivery) -> ChatNotice? {
        let button = ChatNotice.Button(id: ChatNotice.Button.retry, title: "Enviar de novo")
        return switch delivery {
        case .sent, .sending: nil
        case .unconfirmed:
            ChatNotice(
                kind: .unknown, title: "Não deu para confirmar se a mensagem foi enviada.",
                detail: "Confira a conversa antes: ela pode ir duas vezes.", buttons: [button]
            )
        case .failed(let reason):
            ChatNotice(kind: .failure, title: "A mensagem não foi enviada.", detail: ChatPlainText.line(reason, limit: 300), buttons: [button])
        }
    }

    static func attachment(_ attachment: ChatAttachedFile) -> String {
        let kind = switch attachment.kind {
        case .image: "Imagem"
        case .pdf: "PDF"
        case .code: "Código"
        case .video: "Vídeo"
        case .audio: "Áudio"
        case .model: "Modelo 3D"
        case .other: "Arquivo"
        }
        return [kind, attachment.bytes.map(size)].compactMap(\.self).joined(separator: " · ")
    }

    static func change(_ change: ChatFileChange) -> String {
        let lines = [
            change.added.map { count($0, "linha a mais", "linhas a mais") },
            change.removed.map { count($0, "linha a menos", "linhas a menos") },
        ].compactMap(\.self)
        return (["Mudou \(ChatPlainText.line(change.path))"] + lines).joined(separator: ", ")
    }
}

/// Text that came from a CLI, a file or a page, to be shown as letters and nothing else.
enum ChatPlainText {
    /// On one line, for a name inside another text. What cannot be seen is left out.
    static func line(_ text: String, limit: Int = 200) -> String { oneLine(text, limit: limit, keepsEnds: false) }

    /// Like `line`, but the spaces at the ends stay: `" a.md"` and `"a.md"` are two files.
    static func mentionName(_ text: String, limit: Int = 200) -> String {
        oneLine(text.trimmingCharacters(in: .newlines), limit: limit, keepsEnds: true)
    }

    /// The limit counts what is shown, and not what is left out.
    private static func oneLine(_ text: String, limit: Int, keepsEnds: Bool) -> String {
        guard limit >= 1 else { return "" }
        var result = "", count = 0, isCut = false
        for letter in text {
            let spaced = letter.unicodeScalars.map { isLineEnd($0) || $0 == "\t" ? " " : $0 }
            let clean = CleanName.withoutControls(String(String.UnicodeScalarView(spaced)))
            guard !clean.isEmpty else { continue }
            let isSpace = clean.unicodeScalars.allSatisfy(CharacterSet.whitespaces.contains)
            if !keepsEnds, isSpace, result.isEmpty { continue }
            if count < limit {
                result += clean
                count += 1
            } else if keepsEnds || !isSpace {
                isCut = true
                break
            }
        }
        if !keepsEnds { result = result.trimmingCharacters(in: .whitespaces) }
        return isCut ? result.prefix(limit - 1) + "…" : result
    }

    /// Of an answer, which keeps its lines. What turns the reading order around, or is not seen, is left out.
    static func message(_ text: String) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return String(String.UnicodeScalarView(lines.unicodeScalars.compactMap { scalar in
            if scalar == "\n" || scalar == "\t" { return scalar }
            if isLineEnd(scalar) { return "\n" }
            // They join the parts of an emoji, and letters in some languages.
            if scalar == "\u{200D}" || scalar == "\u{200C}" { return scalar }
            switch scalar.properties.generalCategory {
            case .control, .format: return nil
            default: return scalar == "\u{FFFC}" ? nil : scalar
            }
        }))
    }

    /// Of what the person is asked to allow. Nothing is left out: what cannot be seen is written, as in `\u202e`.
    static func exact(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar == "\n" || !isUnseen(scalar) { result.append(scalar) } else { result += escape(scalar).unicodeScalars }
        }
        return String(result)
    }

    private static func isLineEnd(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\n" || scalar == "\r" || scalar.properties.generalCategory == .lineSeparator
            || scalar.properties.generalCategory == .paragraphSeparator
    }

    private static func isUnseen(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: true
        // One that looks like a common space, and is not one for a shell.
        case .spaceSeparator: scalar != " "
        // Among them the fillers of Hangul and the selectors, which draw nothing.
        default: scalar.properties.isDefaultIgnorableCodePoint
        }
    }

    private static func escape(_ scalar: Unicode.Scalar) -> String {
        switch scalar {
        case "\t": return "\\t"
        case "\r": return "\\r"
        default:
            let hex = String(scalar.value, radix: 16)
            return scalar.value > 0xFFFF ? "\\u{\(hex)}" : "\\u\(String(repeating: "0", count: 4 - hex.count))\(hex)"
        }
    }
}
