import AppKit

/// Where the person chooses a folder.
@MainActor
protocol FolderPicker {
    /// `nil` when the person gave up.
    func pick(message: String, prompt: String) async -> String?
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
        guard await panel.beginSheetModal(for: window) == .OK else { return nil }
        return panel.url?.path(percentEncoded: false)
    }
}
