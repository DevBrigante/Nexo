import AppKit
import CoreText

@MainActor
enum Fonts {
    static let interFile = "InterVariable.ttf"
    static let monoFile = "JetBrainsMono-Variable.ttf"

    static var frameTitle: NSFont { inter(14, weight: 600) }
    static var footer: NSFont { mono(11) }
    static var terminal: NSFont { mono(13.5) }
    static var terminalBold: NSFont { mono(13.5, weight: 700) }
    static var terminalItalic: NSFont { mono(13.5, italic: true) }
    static var terminalBoldItalic: NSFont { mono(13.5, weight: 700, italic: true) }
    static var dialogTitle: NSFont { inter(18, weight: 630) }
    static var dialogText: NSFont { inter(15, weight: 550) }
    static var secondaryText: NSFont { inter(14, weight: 400) }
    static var button: NSFont { inter(13, weight: 550) }
    static var notice: NSFont { inter(13, weight: 500) }
    static var noticeAction: NSFont { inter(13, weight: 600) }
    static var tip: NSFont { inter(12, weight: 500) }
    static var preview: NSFont { mono(12, weight: 450) }

    private struct Key: Hashable {
        let file: String
        let size: CGFloat
        let weight: CGFloat
        var italic = false
    }

    /// The app only carries the upright mono font, so italic is the same letter leaning about 12 degrees.
    private static let slant: CGFloat = 0.21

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

    static func mono(_ size: CGFloat, weight: CGFloat = 400, italic: Bool = false) -> NSFont {
        font(Key(file: monoFile, size: size, weight: weight, italic: italic)) {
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
            // With ligatures, "--" becomes a single stroke and misaligns the terminal cells.
            attributes[kCTFontFeatureSettingsAttribute] = [
                [kCTFontOpenTypeFeatureTag: "calt", kCTFontOpenTypeFeatureValue: 0] as [CFString: Any],
            ]
        }
        attributes[kCTFontVariationAttribute] = axes
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(base, attributes as CFDictionary)
        var shape = CGAffineTransform(a: 1, b: 0, c: key.italic ? slant : 0, d: 1, tx: 0, ty: 0)
        return CTFontCreateWithFontDescriptor(descriptor, key.size, &shape) as NSFont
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
