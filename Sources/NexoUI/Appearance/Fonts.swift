import AppKit
import CoreText

@MainActor
enum Fonts {
    static let interFile = "InterVariable.ttf"
    static let monoFile = "JetBrainsMono-Variable.ttf"

    static var frameTitle: NSFont { inter(14, weight: 600) }
    static var footer: NSFont { mono(11) }
    /// SwiftTerm asks macOS for the bold of this font, and macOS only finds it when the font was found by name. The name
    /// may lead to a copy installed on this Mac, and then the one from the app file stays, without bold.
    ///
    /// The app carries no italic of this font. SwiftTerm writes italic with the one installed on this Mac, if there is
    /// one, and upright otherwise.
    static let terminal: NSFont = {
        let font = mono(13.5) as CTFont
        let named = CTFontCreateWithName(CTFontCopyPostScriptName(font), CTFontGetSize(font), nil)
        func file(_ font: CTFont) -> URL? { CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL }
        guard file(named) == file(font) else { return font }
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFeatureSettingsAttribute: withoutLigatures] as CFDictionary)
        return CTFontCreateCopyWithAttributes(named, CTFontGetSize(font), nil, descriptor)
    }()
    /// What makes the line of the terminal font as tall as in the design. SwiftTerm rounds the line up to a whole point:
    /// aiming at the middle of the last one, no rounding error adds another.
    static var terminalLineSpacing: CGFloat {
        let font = terminal as CTFont
        return (Metrics.Terminal.lineHeight - 0.5) / (CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font))
    }
    static var dialogTitle: NSFont { inter(18, weight: 600) }
    static var dialogText: NSFont { inter(15, weight: 600) }
    static var locateText: NSFont { inter(14, weight: 550) }
    static var folderText: NSFont { inter(14, weight: 500) }
    static var alertText: NSFont { inter(14, weight: 600) }
    static var secondaryText: NSFont { inter(14, weight: 400) }
    static var loadingTitle: NSFont { inter(19, weight: 600) }
    /// Of the buttons of a question.
    static var button: NSFont { inter(13, weight: 600) }
    /// Of the ones in the panels, in the opening of a project and on the canvas.
    static var panelButton: NSFont { inter(13, weight: 400) }
    static var unavailableButton: NSFont { inter(13, weight: 500) }
    static var notice: NSFont { inter(13, weight: 500) }
    static var noticeAction: NSFont { inter(13, weight: 600) }
    static var selectionCount: NSFont { inter(13, weight: 600) }
    static var selectionAction: NSFont { inter(13, weight: 400) }
    static var lassoCount: NSFont { inter(13, weight: 400) }
    static var zoom: NSFont { inter(13, weight: 600) }
    static var tip: NSFont { inter(12, weight: 500) }
    static var preview: NSFont { mono(12, weight: 400) }
    static var workspaceBar: NSFont { inter(13, weight: 600) }
    static var worktreeBar: NSFont { inter(13, weight: 400) }
    static var areaLabel: NSFont { inter(14, weight: 600) }
    /// After the name, while the area is empty.
    static var areaOrigin: NSFont { inter(13, weight: 400) }
    /// Line count next to the area branch label (`+24  −8`).
    static var areaDiff: NSFont { mono(12, weight: 400) }
    static var areaStatus: NSFont { inter(14, weight: 500) }
    static var workspacePanelTitle: NSFont { inter(18, weight: 400) }
    static var worktreePanelTitle: NSFont { inter(18, weight: 400) }
    static var searchPanelTitle: NSFont { inter(18, weight: 400) }
    static var searchField: NSFont { inter(15, weight: 400) }
    static var searchSectionTitle: NSFont { inter(15, weight: 600) }
    static var searchHint: NSFont { inter(13, weight: 400) }
    static var mapPanelTitle: NSFont { inter(18, weight: 400) }
    static var mapBranch: NSFont { inter(14, weight: 600) }
    static var worktreeTitle: NSFont { inter(14, weight: 400) }
    /// Of "Neste workspace", in the panel of the projects.
    static var worktreesHeader: NSFont { inter(13, weight: 400) }
    static var fieldLabel: NSFont { inter(13, weight: 400) }
    static var fieldText: NSFont { inter(14, weight: 400) }
    /// The title of a card with a form.
    static var formTitle: NSFont { inter(18, weight: 400) }
    /// Of a command to copy, in a question.
    static var command: NSFont { mono(13, weight: 400) }
    static var branchPath: NSFont { mono(13, weight: 400) }
    /// Of "Arquivos locais" and "Excluídos da cópia".
    static var formSection: NSFont { inter(14, weight: 600) }
    /// Where the files come from and where they go.
    static var filesRoute: NSFont { mono(14, weight: 500) }
    static var rowTitle: NSFont { inter(14, weight: 400) }
    static var rowSubtitle: NSFont { inter(12, weight: 400) }
    static var sectionHeader: NSFont { inter(13, weight: 600) }
    static var recentHeader: NSFont { inter(14, weight: 400) }
    static var firstLaunchTitle: NSFont { inter(31, weight: 400) }
    static var welcomeTitle: NSFont { inter(32, weight: 400) }
    static var welcomeSubtitle: NSFont { inter(15, weight: 400) }
    static var openingTitle: NSFont { inter(19, weight: 600) }
    static var emptyTitle: NSFont { inter(27, weight: 600) }
    static var emptyPath: NSFont { mono(14, weight: 400) }
    static var emptyHint: NSFont { inter(14, weight: 400) }
    static var emptyFootnote: NSFont { inter(13, weight: 400) }
    static var emptyPanel: NSFont { inter(15, weight: 400) }
    static var noGitTitle: NSFont { inter(14, weight: 400) }
    static var noGitText: NSFont { inter(13, weight: 400) }
    static var sizeTag: NSFont { mono(12, weight: 500) }
    static var diffBranches: NSFont { inter(15, weight: 600) }
    static var diffSummary: NSFont { inter(13, weight: 600) }
    static var diffFile: NSFont { inter(13, weight: 400) }
    static var diffCode: NSFont { mono(13, weight: 400) }
    static var conflictPreview: NSFont { mono(14, weight: 400) }
    static var diffStateTitle: NSFont { inter(18, weight: 600) }
    static var agentPanelTitle: NSFont { inter(18, weight: 400) }
    static var agentPanelBody: NSFont { inter(13, weight: 400) }
    static var agentPanelAction: NSFont { inter(13, weight: 600) }
    static var agentDialogMono: NSFont { mono(13, weight: 400) }
    /// Of both ends of a wire, and of who said what in its conversation.
    static var wireAgent: NSFont { inter(14, weight: 600) }
    static var wirePlace: NSFont { inter(13, weight: 400) }
    static var wireText: NSFont { inter(14, weight: 400) }
    static var wireNote: NSFont { inter(13, weight: 400) }
    static var wireCancel: NSFont { inter(13, weight: 600) }
    static var wireTime: NSFont { inter(12, weight: 400) }
    static var noteKind: NSFont { inter(13, weight: 400) }
    /// In the place of the kind, while nothing was written.
    static var noteUntitled: NSFont { inter(13, weight: 600) }
    static var noteTitle: NSFont { inter(18, weight: 400) }
    static var noteText: NSFont { inter(14, weight: 400) }
    static var notePlaceholder: NSFont { inter(15, weight: 400) }
    static var noteAction: NSFont { inter(13, weight: 500) }
    static var noteCount: NSFont { inter(12, weight: 500) }
    static var noteReminder: NSFont { inter(13, weight: 400) }
    static var noteOption: NSFont { inter(14, weight: 500) }
    static var editorPath: NSFont { mono(13, weight: 400) }
    static var editorTitle: NSFont { inter(22, weight: 400) }
    static var editorText: NSFont { inter(15, weight: 400) }
    static var editorStatus: NSFont { inter(13, weight: 400) }
    static var versionName: NSFont { inter(15, weight: 600) }
    static var versionTitle: NSFont { inter(17, weight: 600) }
    static var fileName: NSFont { inter(14, weight: 400) }
    static var fileDetail: NSFont { inter(12, weight: 400) }
    static var noFiles: NSFont { inter(16, weight: 600) }
    static var reminderHelp: NSFont { inter(13, weight: 500) }
    static var dueTitle: NSFont { inter(15, weight: 400) }
    /// In the node of a group.
    static var groupName: NSFont { inter(13, weight: 600) }

    /// Natural single-line height (`ascender - descender + leading`), matching CoreText and `TextLabel`.
    static func naturalLineHeight(of font: NSFont) -> CGFloat {
        font.ascender - font.descender + font.leading
    }

    /// SwiftUI `lineSpacing` so consecutive lines advance by exactly `pitch`.
    static func lineSpacing(for font: NSFont, pitch: CGFloat) -> CGFloat {
        max(0, pitch - naturalLineHeight(of: font))
    }

    private struct Key: Hashable {
        let file: String
        let size: CGFloat
        let weight: CGFloat
    }

    /// With ligatures, "--" becomes a single stroke and misaligns the terminal cells.
    private static let withoutLigatures: [[CFString: Any]] = [
        [kCTFontOpenTypeFeatureTag: "calt", kCTFontOpenTypeFeatureValue: 0],
    ]

    private static var cache: [Key: NSFont] = [:]

    private static let failures: [String] = [interFile, monoFile].filter { file in
        guard let url = Resources.url(file) else { return true }
        var error: Unmanaged<CFError>?
        if CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) { return false }
        let code = error.map { CFErrorGetCode($0.takeRetainedValue()) }
        return code != CTFontManagerError.alreadyRegistered.rawValue
    }

    /// Returns the files that could not be registered.
    @discardableResult
    static func register() -> [String] {
        failures
    }

    static func inter(_ size: CGFloat, weight: CGFloat) -> NSFont {
        font(Key(file: interFile, size: size, weight: weight)) {
            .systemFont(ofSize: size, weight: systemWeight(weight))
        }
    }

    static func mono(_ size: CGFloat, weight: CGFloat = 400) -> NSFont {
        font(Key(file: monoFile, size: size, weight: weight)) {
            .monospacedSystemFont(ofSize: size, weight: systemWeight(weight))
        }
    }

    private static func font(_ key: Key, fallback: () -> NSFont) -> NSFont {
        if let cached = cache[key] { return cached }
        register()
        let created = fromFile(key) ?? fallback()
        cache[key] = created
        return created
    }

    private static func fromFile(_ key: Key) -> NSFont? {
        guard let url = Resources.url(key.file),
              let list = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let base = list.first
        else { return nil }

        var axes: [NSNumber: NSNumber] = [axis("wght"): NSNumber(value: Double(key.weight))]
        var attributes: [CFString: Any] = [:]
        if key.file == interFile {
            // Optical size follows the point size, as in the design study (CoreText clamps it to the axis range).
            axes[axis("opsz")] = NSNumber(value: Double(key.size))
        } else {
            attributes[kCTFontFeatureSettingsAttribute] = withoutLigatures
        }
        attributes[kCTFontVariationAttribute] = axes
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(base, attributes as CFDictionary)
        return CTFontCreateWithFontDescriptor(descriptor, key.size, nil) as NSFont
    }

    private static func axis(_ tag: String) -> NSNumber {
        NSNumber(value: tag.utf8.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
    }

    private static func systemWeight(_ weight: CGFloat) -> NSFont.Weight {
        switch weight {
        case ..<450: .regular
        case ..<550: .medium
        case ..<650: .semibold
        default: .bold
        }
    }
}
