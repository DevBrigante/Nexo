import AppKit
import ImageIO
import NexoCanvas
import NexoFeedback
import NexoTestSupport
@testable import NexoUI
import Synchronization
import Testing
import UniformTypeIdentifiers

/// Keeps what would go out. Nothing here reaches the network.
private final class FakeFeedbackSender: FeedbackSender {
    let received = Record<FeedbackSubmission>()
    private let results: Mutex<[FeedbackResult]>
    private let held: Mutex<Bool>
    private let given = Mutex(0)

    /// `isHeld` waits for `release`, or for the person to give up. Without results left, everything arrives.
    init(_ results: [FeedbackResult] = [], isHeld: Bool = false) {
        self.results = Mutex(results)
        held = Mutex(isHeld)
    }

    /// How many were given up.
    var cancelled: Int { given.withLock { $0 } }
    func release() { held.withLock { $0 = false } }

    func send(_ submission: FeedbackSubmission) async -> FeedbackResult {
        received.add(submission)
        while held.withLock({ $0 }) {
            if Task.isCancelled {
                given.withLock { $0 += 1 }
                return .failed(.cancelled)
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return results.withLock { $0.isEmpty ? .sent : $0.removeFirst() }
    }
}

private enum Pictures {
    static func image(_ width: Int = 40, _ height: Int = 30, isNoise: Bool = false) throws -> CGImage {
        var bytes = [UInt8](repeating: 0x7F, count: width * height * 4)
        if isNoise {
            // Always the same, and nothing that a PNG makes smaller.
            var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
            for index in bytes.indices {
                seed ^= seed << 13
                seed ^= seed >> 7
                seed ^= seed << 17
                bytes[index] = UInt8(truncatingIfNeeded: seed)
            }
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        return try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    static func data(_ type: UTType = .png, _ about: [CFString: Any] = [:]) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try image(), about as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    static func properties(_ data: Data) throws -> [CFString: Any] {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    static func file(_ name: String, _ data: Data) throws -> URL {
        let folder = TestFolder.new("print")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: name)
        try data.write(to: file)
        return file
    }
}

@MainActor
private extension Scene {
    static func forFeedback(_ sender: FakeFeedbackSender = FakeFeedbackSender(), window size: CGSize? = nil) async -> Scene {
        let scene = Scene()
        await scene.controller.start()
        scene.controller.environment.feedbackSender = sender
        scene.controller.environment.feedbackOrigin = FeedbackOrigin(appVersion: "1.2.3", appBuild: "45", macOSVersion: "26.2")
        if let size {
            scene.window.setContentSize(size)
            scene.window.layoutIfNeeded()
        }
        return scene
    }

    var flow: FeedbackFlow { controller.feedback }
    var form: FeedbackView? { canvas.modal as? FeedbackView }

    func openForm() throws -> FeedbackView {
        if canvas.isNarrow { pick(.feedback) } else { click(canvas.toolbar.feedbackButton) }
        window.layoutIfNeeded()
        return try #require(form)
    }

    func describe(_ text: String, in form: FeedbackView) {
        let view = form.descriptionField.textView
        window.makeFirstResponder(view)
        view.insertText(text, replacementRange: NSRange(location: (view.string as NSString).length, length: 0))
        window.layoutIfNeeded()
    }

    func entitle(_ text: String, in form: FeedbackView) throws {
        window.makeFirstResponder(form.titleField.field)
        let editor = try #require(form.titleField.field.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    /// Without `CanvasWindow`, which keeps the shortcuts that the menu did not take.
    @discardableResult
    func shortcut(_ key: String, in form: FeedbackView, isRepeat: Bool = false) throws -> Bool {
        form.performKeyEquivalent(with: try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: key, charactersIgnoringModifiers: key, isARepeat: isRepeat, keyCode: 0
        )))
    }

    /// Waits until it was looked at, and let in or refused.
    func take(_ picture: IncomingPrint, in form: FeedbackView) async throws {
        #expect(form.drop(picture))
        try #require(await waitUntil { !self.flow.state.isReadingPrint })
        window.layoutIfNeeded()
    }

    func wait(for phase: FeedbackState.Phase) async throws {
        try #require(await waitUntil { self.flow.state.phase == phase })
        window.layoutIfNeeded()
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct FeedbackTests {
    // MARK: Opening

    @Test func `the button is above the map, with its tip, and opens the form with the description ready to write`() async throws {
        let scene = await Scene.forFeedback(), toolbar = scene.canvas.toolbar, button = toolbar.feedbackButton
        #expect(button.accessibilityLabel() == "Enviar feedback")
        #expect(button.frame.maxY + 8 == toolbar.mapButton.frame.minY && button.frame.minX == toolbar.mapButton.frame.minX)
        button.onHover?(true)
        let tip = try #require(scene.canvas.feedbackTip), place = scene.canvas.convert(button.bounds, from: button)
        #expect(tip.text.text == "Enviar feedback" && tip.frame.minX == place.maxX + 10 && tip.frame.midY == place.midY)

        let form = try scene.openForm()
        #expect(scene.canvas.feedbackTip == nil && button.isOpen && scene.flow.cameFromButton)
        #expect(scene.window.firstResponder === form.descriptionField.textView)
        #expect(!form.confirmButton.isEnabled && form.confirmButton.label.text == "Enviar feedback")
        #expect(form.info.text == "Vai no envio: o texto acima, versão do Nexo (1.2.3 · 45) e macOS 26.2. "
            + "Seus arquivos, terminais e projetos não são enviados.")
        #expect(form.card.frame.width == 580 && form.card.frame.height >= 574 && form.bottomFade.isHidden)

        // With nothing written there is nothing to ask.
        scene.esc()
        #expect(scene.canvas.modal == nil && !button.isOpen)
    }

    @Test func `the menu bar opens it in the first use and over an enlarged terminal, and not over another question`() async throws {
        let menu = try #require(NexoApp.menu().items.first?.submenu), item = try #require(menu.item(withTitle: "Enviar feedback…"))
        #expect(item.action == #selector(CanvasWindow.sendFeedback) && item.keyEquivalent.isEmpty)

        let first = Scene(projects: nil)
        await first.controller.start()
        #expect(first.canvas.welcomeView != nil && first.window.validateMenuItem(item))
        first.window.sendFeedback(nil)
        #expect(!first.flow.cameFromButton && first.form != nil && !first.window.validateMenuItem(item))
        first.esc()
        #expect(first.canvas.modal == nil && first.canvas.welcomeView != nil)

        let scene = await Scene.forFeedback(), frameView = try await scene.open()
        scene.click(frameView.enlargeButton)
        try #require(scene.canvas.enlarged === frameView)
        let owner = scene.window.firstResponder
        scene.window.sendFeedback(nil)
        #expect(scene.form != nil && !scene.flow.cameFromButton)
        scene.esc()
        #expect(scene.window.firstResponder === owner)
        #expect(scene.canvas.modal == nil && scene.canvas.enlarged === frameView)
    }

    @Test func `in the smallest window only the fields scroll, below the buttons of the Mac`() async throws {
        let scene = await Scene.forFeedback(window: Metrics.minWindow), form = try scene.openForm()
        #expect(form.card.frame == CGRect(x: 40, y: 48, width: 560, height: 420))
        scene.describe("O mapa não abre.", in: form)
        try await scene.take(.data(try Pictures.data()), in: form)
        let scroll = form.scrollView
        #expect(form.card.frame == CGRect(x: 40, y: 48, width: 560, height: 420))
        #expect(form.scrollView.documentView.map { $0.frame.height > scroll.frame.height } == true)
        for view in [form.info, form.backButton, form.confirmButton] as [NSView] {
            #expect(view.superview === form.card && view.frame.minY >= scroll.frame.maxY && view.frame.maxY <= 420)
        }
        // Tab takes the fields to where the person sees them.
        scene.window.makeFirstResponder(form.descriptionField.textView)
        form.moveFocus(by: 1)
        #expect(scene.window.firstResponder === form.printArea.seeButton)
        let shown = form.printArea.convert(form.printArea.bounds, to: scroll.contentView)
        #expect(scroll.contentView.bounds.contains(shown))
    }

    // MARK: Sending

    @Test func `it goes with what the form says, and the end offers another one`() async throws {
        let sender = FakeFeedbackSender(isHeld: true), scene = await Scene.forFeedback(sender), form = try scene.openForm()
        try scene.entitle("Mapa", in: form)
        scene.describe("O mapa não abre.", in: form)
        #expect(form.confirmButton.isEnabled)
        #expect(try scene.shortcut("\r", in: form))
        try await scene.wait(for: .sending)

        #expect(!form.titleField.field.isEditable && !form.descriptionField.textView.isEditable)
        #expect(form.confirmButton.isHidden && !form.sendingMark.isHidden && form.sendingMark.alphaValue == 1)
        #expect(!form.printArea.captureButton.isEnabled && scene.window.firstResponder === form.backButton)
        try scene.shortcut("\r", in: form)

        sender.release()
        try await scene.wait(for: .sent)
        let submission = try #require(sender.received.all.first)
        #expect(sender.received.all.count == 1 && submission.title == "Mapa" && submission.description == "O mapa não abre.")
        #expect(submission.screenshot == nil)
        #expect(!form.sentCard.isHidden && form.card.isHidden && scene.window.firstResponder === form.sentCard.closeButton)
        #expect(scene.announcements.contains("Enviando feedback…"))
        #expect(scene.announcements.contains { $0.hasPrefix("Feedback enviado") })

        scene.click(form.sentCard.againButton)
        #expect(!form.card.isHidden && form.descriptionField.textView.string.isEmpty && form.titleField.text.isEmpty)
        #expect(scene.window.firstResponder === form.descriptionField.textView)
        scene.describe("O mapa não abre.", in: form)
        scene.click(form.confirmButton)
        try await scene.wait(for: .sent)
        // The same words, and another feedback.
        #expect(Set(sender.received.all.map(\.clientRequestId)).count == 2)
        scene.key("\r", code: 36)
        #expect(scene.canvas.modal == nil && !scene.flow.hasDraft)
    }

    @Test(arguments: [
        (FeedbackError.offline, "Sem internet."), (.rateLimited, "Muitos envios seguidos."),
        (.serverError, "Não foi possível enviar o feedback."), (.notConfigured, "Não foi possível enviar o feedback."),
    ])
    func `a failure keeps all that was written, and says what happened`(error: FeedbackError, text: String) async throws {
        let scene = await Scene.forFeedback(FakeFeedbackSender([.failed(error)])), form = try scene.openForm()
        #expect(form.band.isHidden)
        try scene.entitle("Mapa", in: form)
        scene.describe("O mapa não abre.", in: form)
        try await scene.take(.data(try Pictures.data()), in: form)
        scene.click(form.confirmButton)
        try #require(await waitUntil { scene.flow.state.failure == error })
        scene.window.layoutIfNeeded()
        #expect(!form.band.isHidden && form.band.label.text.hasPrefix(text) && form.confirmButton.label.text == "Tentar de novo")
        #expect(form.titleField.text == "Mapa" && form.descriptionField.textView.string == "O mapa não abre.")
        #expect(scene.flow.state.print != nil && form.confirmButton.isEnabled && form.titleField.field.isEditable)
        #expect(scene.announced.contains { $0.priority == .high && $0.text.hasPrefix(text) })
    }

    @Test func `trying again keeps the number, and an edit makes another one`() async throws {
        let sender = FakeFeedbackSender([.failed(.serverError), .failed(.offline)])
        let scene = await Scene.forFeedback(sender), form = try scene.openForm()
        scene.describe("O mapa não abre.", in: form)
        for error in [FeedbackError.serverError, .offline] {
            scene.click(form.confirmButton)
            try #require(await waitUntil { scene.flow.state.failure == error })
            scene.window.layoutIfNeeded()
        }
        scene.describe(" Nem a busca.", in: form)
        scene.click(form.confirmButton)
        try await scene.wait(for: .sent)
        let ids = sender.received.all.map(\.clientRequestId)
        #expect(ids.count == 3 && ids[0] == ids[1] && ids[1] != ids[2])
    }

    @Test func `giving up the wait gives the form back, and a late answer changes nothing`() async throws {
        let sender = FakeFeedbackSender(isHeld: true), scene = await Scene.forFeedback(sender), form = try scene.openForm()
        scene.describe("O mapa não abre.", in: form)
        scene.click(form.confirmButton)
        try await scene.wait(for: .sending)
        try #require(await waitUntil { sender.received.all.count == 1 })
        scene.click(form.backButton)
        #expect(scene.flow.state.phase == .editing && scene.flow.state.failure == nil && scene.form === form)
        #expect(form.descriptionField.textView.string == "O mapa não abre." && form.descriptionField.textView.isEditable)
        try #require(await waitUntil { sender.cancelled == 1 })
        #expect(scene.flow.state.phase == .editing && scene.flow.state.failure == nil)

        sender.release()
        scene.click(form.confirmButton)
        try await scene.wait(for: .sent)
        #expect(Set(sender.received.all.map(\.clientRequestId)).count == 1)
    }

    @Test func `without an address in the app it says that it could not`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let form = try scene.openForm()
        scene.describe("O mapa não abre.", in: form)
        scene.click(form.confirmButton)
        try #require(await waitUntil { scene.flow.state.failure == .notConfigured })
        #expect(form.descriptionField.textView.string == "O mapa não abre.")
    }

    @Test func `a text over the limit cannot go, and the count says by how much`() async throws {
        let scene = await Scene.forFeedback(), form = try scene.openForm()
        scene.describe(String(repeating: "a", count: FeedbackDraft.maxDescription - 201), in: form)
        #expect(form.descriptionCount.isHidden && form.confirmButton.isEnabled)
        scene.describe(String(repeating: "a", count: 202), in: form)
        #expect(form.descriptionCount.text == "4001 de 4000" && !form.descriptionCount.isHidden && !form.confirmButton.isEnabled)
        #expect(try scene.shortcut("\r", in: form) && scene.flow.state.phase == .editing)
    }

    // MARK: Pictures

    @Test func `the window is captured with only the form out of the way, and the text stays`() async throws {
        let scene = await Scene.forFeedback(), form = try scene.openForm()
        scene.describe("O mapa não abre.", in: form)
        var wasHidden = false
        let take = scene.flow.takePicture
        scene.flow.takePicture = {
            wasHidden = form.isHidden && !scene.canvas.isHidden && !scene.canvas.toolbar.isHidden
            return take()
        }
        scene.click(form.printArea.captureButton)
        #expect(wasHidden && !form.isHidden)
        try #require(await waitUntil { scene.flow.state.print != nil })
        scene.window.layoutIfNeeded()
        let print = try #require(scene.flow.state.print)
        #expect(print.attachment.format == .png && print.attachment.localName == "captura-janela.png")
        #expect(form.printArea.name.text == "captura-janela.png" && form.printArea.detail.text.hasPrefix("PNG · "))
        #expect(form.descriptionField.textView.string == "O mapa não abre.")
        #expect(form.info.text.hasSuffix("Confira em Ver antes de enviar."))
        #expect(form.stops.contains { form.hasKeyboard($0) })
    }

    @Test func `a window that was not captured leaves the text, and the two ways to go on`() async throws {
        let scene = await Scene.forFeedback(), form = try scene.openForm(), area = form.printArea
        scene.describe("O mapa não abre.", in: form)
        scene.flow.takePicture = { nil }
        scene.click(area.captureButton)
        scene.window.layoutIfNeeded()
        #expect(scene.flow.state.printProblem == .notCaptured && !area.band.isHidden && !area.captureAgainButton.isHidden)
        #expect(area.chooseAgainButton.label.text == "Escolher imagem…" && form.confirmButton.isEnabled)
        #expect(form.descriptionField.textView.string == "O mapa não abre.")
        scene.flow.takePicture = { (try? Pictures.image()).map { Picture(image: $0) } }
        scene.click(area.captureAgainButton)
        try #require(await waitUntil { scene.flow.state.print != nil })
        #expect(scene.flow.state.printProblem == nil && area.band.isHidden)
    }

    @Test func `one that is refused does not take the place of the one there, nor holds the sending`() async throws {
        let sender = FakeFeedbackSender(), scene = await Scene.forFeedback(sender), form = try scene.openForm()
        scene.describe("O mapa não abre.", in: form)
        try await scene.take(.file(try Pictures.file("tela.png", Pictures.data())), in: form)
        let kept = try #require(scene.flow.state.print?.attachment)
        #expect(kept.localName == "tela.png")

        try await scene.take(.file(try Pictures.file("nota.png", Data("not a picture".utf8))), in: form)
        #expect(scene.flow.state.printProblem == .unknownFormat(name: "nota.png") && scene.flow.state.print?.attachment == kept)
        #expect(form.printArea.refusedName.text == "nota.png" && form.printArea.name.text == "tela.png")
        #expect(form.printArea.refusal.text == "Use uma imagem PNG, JPEG ou WebP.")

        let large = try Pictures.data() + Data(count: FeedbackAttachment.maxBytes)
        try await scene.take(.file(try Pictures.file("grande.png", large)), in: form)
        #expect(scene.flow.state.printProblem == .tooLarge(name: "grande.png", bytes: large.count))
        #expect(form.printArea.refusal.text.hasSuffix("O limite é 5 MB.") && scene.flow.state.print?.attachment == kept)

        // Only the start of it is read, and it is still a WebP that is too large, and not one that was cut.
        let size = FeedbackAttachment.maxBytes + 100, rest = withUnsafeBytes(of: UInt32(size - 8).littleEndian) { Data($0) }
        let webp = Data("RIFF".utf8) + rest + Data("WEBPVP8 ".utf8), whole = webp + Data(count: size - webp.count)
        try await scene.take(.file(try Pictures.file("grande.webp", whole)), in: form)
        #expect(scene.flow.state.printProblem == .tooLarge(name: "grande.webp", bytes: size))

        scene.window.layoutIfNeeded()
        scene.click(form.printArea.dismissButton)
        #expect(scene.flow.state.printProblem == nil && scene.flow.state.print?.attachment == kept)
        scene.click(form.confirmButton)
        try await scene.wait(for: .sent)
        #expect(sender.received.all.first?.screenshot?.base64 == kept.data.base64EncodedString())
    }

    @Test func `the preview closes first, and can take the picture away`() async throws {
        let scene = await Scene.forFeedback(), form = try scene.openForm(), area = form.printArea
        try await scene.take(.data(try Pictures.data()), in: form)
        scene.click(area.seeButton)
        #expect(form.isPreviewing && !form.previewCard.isHidden && form.card.isHidden)
        #expect(scene.window.firstResponder === form.previewCard.backButton)
        scene.esc()
        #expect(!form.isPreviewing && !form.card.isHidden && scene.form === form && scene.window.firstResponder === area.seeButton)
        scene.click(area.seeButton)
        scene.window.layoutIfNeeded()
        scene.click(form.previewCard.removeButton)
        #expect(!form.isPreviewing && scene.flow.state.print == nil && !scene.flow.hasDraft)
        #expect(form.stops.contains { form.hasKeyboard($0) })
    }

    @Test func `a picture comes from the clipboard, from the panel or dragged over the form`() async throws {
        let scene = await Scene.forFeedback()
        let data = try Pictures.data()
        var asked: [Bool] = []
        scene.controller.environment.pictureOnClipboard = {
            asked.append($0)
            return .data(data)
        }
        let form = try scene.openForm()
        #expect(try scene.shortcut("v", in: form))
        try #require(await waitUntil { scene.flow.state.print?.attachment.localName == "imagem-colada.png" })
        #expect(asked == [true])
        scene.window.layoutIfNeeded()
        scene.click(form.printArea.removeButton)

        scene.window.layoutIfNeeded()
        scene.picker.answers = [nil, try Pictures.file("painel.png", data).path(percentEncoded: false)]
        scene.click(form.printArea.chooseButton)
        try #require(await waitUntil { scene.picker.answers.count == 1 })
        #expect(scene.flow.state.print == nil && scene.flow.state.printProblem == nil)
        try #require(await waitUntil {
            if scene.flow.state.print == nil { scene.click(form.printArea.chooseButton) }
            return scene.flow.state.print?.attachment.localName == "painel.png"
        })

        scene.window.makeFirstResponder(form.descriptionField.textView)
        form.setDragging(true)
        #expect(!form.dropCard.isHidden && form.card.isHidden)
        form.setDragging(false)
        #expect(form.dropCard.isHidden && !form.card.isHidden)
        #expect(scene.window.firstResponder === form.descriptionField.textView)
    }

    @Test func `the pasteboard gives its picture, and a text comes first while the person types`() throws {
        let board = NSPasteboard.withUniqueName(), data = try Pictures.data()
        defer { board.releaseGlobally() }
        #expect(IncomingPrint(board, isTyping: false) == nil)
        board.declareTypes([.png, .string], owner: nil)
        board.setData(data, forType: .png)
        board.setString("um texto", forType: .string)
        #expect(IncomingPrint(board, isTyping: true) == nil)
        guard case .data(let found) = IncomingPrint(board, isTyping: false) else {
            Issue.record("no picture")
            return
        }
        #expect(found == data)
    }

    @Test func `nothing but the pixels leaves the Mac`() throws {
        let about: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "fictitious"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 10.5, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Fictitious camera"],
        ]
        let original = try Pictures.data(.jpeg, about)
        #expect(try Pictures.properties(original)[kCGImagePropertyGPSDictionary] != nil)
        let print = try PrintPreparation.prepare(.file(Pictures.file("foto.jpg", original))).get()
        #expect(print.attachment.format == .jpeg)
        let left = try Pictures.properties(print.attachment.data)
        #expect(left[kCGImagePropertyGPSDictionary] == nil)
        #expect((left[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifUserComment] == nil)
        #expect((left[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel] == nil)
    }

    @Test func `a capture that is too large gets smaller until it fits`() throws {
        let picture = Picture(image: try Pictures.image(2400, 1500, isNoise: true))
        let print = try PrintPreparation.prepare(.window(picture)).get()
        #expect(print.attachment.data.count <= FeedbackAttachment.maxBytes && print.attachment.format == .jpeg)
        #expect(print.attachment.localName == "captura-janela.jpg")
    }

    // MARK: Leaving

    @Test func `closing asks only when there is something to lose, and says what`() async throws {
        let scene = await Scene.forFeedback()
        var form = try scene.openForm()
        scene.describe("O mapa não abre.", in: form)
        scene.esc()
        var question = try #require(scene.canvas.dialog)
        #expect(question.title.text == "Descartar este feedback?" && question.titles == ["Continuar escrevendo", "Descartar"])
        #expect(question.lines.map(\.text) == ["O que você escreveu ainda não foi enviado."])
        #expect(scene.window.firstResponder === question.cancelButton)
        scene.window.layoutIfNeeded()
        scene.click(question.cancelButton)

        form = try #require(scene.form)
        #expect(form.descriptionField.textView.string == "O mapa não abre.")
        try await scene.take(.data(try Pictures.data()), in: form)
        scene.click(form.dismissButton)
        question = try #require(scene.canvas.dialog)
        #expect(question.lines.map(\.text) == ["O texto e o print ainda não foram enviados."])
        scene.window.layoutIfNeeded()
        scene.click(question.confirmButton)
        #expect(scene.canvas.modal == nil && !scene.flow.hasDraft)
        #expect(try scene.openForm().descriptionField.textView.string.isEmpty)
    }

    @Test func `another question that takes the form away does not take what was written`() async throws {
        let scene = await Scene.forFeedback(), form = try scene.openForm()
        scene.describe("O mapa não abre.", in: form)
        let content = DialogContent.discardFeedback(FeedbackDraft(description: "x"))
        scene.controller.questions.show(content) { _ in }
        #expect(scene.form == nil && scene.flow.hasDraft && !scene.canvas.toolbar.feedbackButton.isOpen)
        scene.controller.questions.answer(nil)
        #expect(try scene.openForm().descriptionField.textView.string == "O mapa não abre.")
    }

    @Test func `quitting asks about what was not sent, and the Mac shutting down does not`() async throws {
        let scene = await Scene.forFeedback(), form = try scene.openForm()
        scene.describe("O mapa não abre.", in: form)
        for button in [0, 1] {
            let leaving = Task { await scene.controller.quit() }
            try #require(await waitUntil { scene.canvas.dialog?.title.text == "Descartar este feedback?" })
            scene.window.layoutIfNeeded()
            scene.click(try #require(scene.canvas.dialog).buttons[button])
            #expect(await leaving.value == (button == 1))
            #expect(scene.flow.hasDraft == (button == 0) && (scene.form != nil) == (button == 0))
        }

        let other = await Scene.forFeedback(), written = try other.openForm()
        other.describe("O mapa não abre.", in: written)
        #expect(await other.controller.quit(systemExit: true))
    }

    // MARK: Keyboard

    @Test func `Tab goes through all of it, and Return in the title goes to the description`() async throws {
        let scene = await Scene.forFeedback(), form = try scene.openForm(), area = form.printArea
        scene.describe("O mapa não abre.", in: form)
        let order: [NSView] = [
            area.captureButton, area.chooseButton, form.backButton, form.confirmButton, form.dismissButton, form.titleField.field,
            form.descriptionField.textView,
        ]
        for stop in order {
            scene.key("\t", code: 48)
            #expect(form.hasKeyboard(stop))
        }
        #expect(form.descriptionField.textView.string == "O mapa não abre.")
        scene.window.makeFirstResponder(form.titleField.field)
        scene.key("\r", code: 36)
        #expect(scene.window.firstResponder === form.descriptionField.textView && scene.flow.state.phase == .editing)
        // Held down, the shortcut is of what was here before.
        try scene.shortcut("\r", in: form, isRepeat: true)
        #expect(scene.flow.state.phase == .editing)
    }

    @Test func `VoiceOver finds the fields by their names, and only the form`() async throws {
        let scene = await Scene.forFeedback(), form = try scene.openForm()
        #expect((scene.canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSView } == [form])
        #expect(form.accessibilityLabel() == "Enviar feedback" && form.isAccessibilityModal())
        #expect(form.titleField.field.accessibilityLabel() == "Título, opcional")
        #expect(form.descriptionField.textView.accessibilityLabel() == "Descrição")
        #expect(form.dismissButton.accessibilityLabel() == "Fechar")
        #expect(form.printArea.removeButton.accessibilityLabel() == "Remover print")
        #expect(form.sendingMark.accessibilityLabel() == "Enviando…")
    }
}
