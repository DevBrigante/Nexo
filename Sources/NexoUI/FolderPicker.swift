import AppKit
import UniformTypeIdentifiers

/// Where the person chooses a folder.
@MainActor
protocol FolderPicker {
    /// `nil` when the person gave up.
    func pick(message: String, prompt: String) async -> String?
    /// A Markdown file, and with `folders` also a folder.
    func pickMarkdown(message: String, prompt: String, folders: Bool) async -> String?
    /// Only a file, starting in this folder.
    func pickMarkdown(message: String, prompt: String, startingIn folder: String) async -> String?
    /// A picture for the feedback.
    func pickImage(message: String, prompt: String) async -> String?
}

extension FolderPicker {
    func pickMarkdown(message: String, prompt: String, folders: Bool) async -> String? { nil }
    func pickMarkdown(message: String, prompt: String, startingIn folder: String) async -> String? { nil }
    func pickImage(message: String, prompt: String) async -> String? { nil }
}

/// The one of the Mac.
struct SystemFolderPicker: FolderPicker {
    let window: NSWindow

    func pick(message: String, prompt: String) async -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = message
        panel.prompt = prompt
        return await path(from: panel)
    }

    func pickMarkdown(message: String, prompt: String, folders: Bool) async -> String? {
        await path(from: markdownPanel(message: message, prompt: prompt, folders: folders))
    }

    func pickMarkdown(message: String, prompt: String, startingIn folder: String) async -> String? {
        let panel = markdownPanel(message: message, prompt: prompt, folders: false)
        panel.directoryURL = URL(filePath: folder, directoryHint: .isDirectory)
        return await path(from: panel)
    }

    private func markdownPanel(message: String, prompt: String, folders: Bool) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = folders
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = ["md", "markdown"].compactMap { UTType(filenameExtension: $0) }
        panel.message = message
        panel.prompt = prompt
        return panel
    }

    func pickImage(message: String, prompt: String) async -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.png, .jpeg, .webP]
        panel.message = message
        panel.prompt = prompt
        return await path(from: panel)
    }

    private func path(from panel: NSOpenPanel) async -> String? {
        guard await panel.beginSheetModal(for: window) == .OK else { return nil }
        return panel.url?.path(percentEncoded: false)
    }
}
