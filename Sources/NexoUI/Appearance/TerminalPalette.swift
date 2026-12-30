import NexoProtocol

enum TerminalPalette {
    static func of(_ theme: Theme) -> Palette {
        switch theme {
        case .light:
            palette(text: 0x14161D, background: 0xFBFCFE, ansi: [
                0x14161D, 0xB3292E, 0x0F6E47, 0x835200, 0x1F5AD8, 0x7A3FD0, 0x0A687A, 0x5B6070,
                0x4A4F5E, 0xA8272B, 0x0E6B40, 0x7A4C00, 0x1B4FD0, 0x6732B8, 0x0A6577, 0x3A3F4D,
            ])
        case .dark:
            palette(text: 0xF3F4F8, background: 0x1B1C21, ansi: [
                0x5F636F, 0xFF8E8E, 0x66E0A0, 0xFFC56B, 0x7FB4FF, 0xC9A2FF, 0x5AD6E8, 0xD5D8E0,
                0x8A8E9B, 0xFFB0AE, 0x8DF5B4, 0xFFD990, 0xA9CDFF, 0xDDC4FF, 0x8DEBF7, 0xFFFFFF,
            ])
        }
    }

    private static func palette(text: UInt32, background: UInt32, ansi: [UInt32]) -> Palette {
        Palette(text: ColorValue(text), background: ColorValue(background), cursor: ColorValue(text), ansi: ansi.map { ColorValue($0) })
    }
}
