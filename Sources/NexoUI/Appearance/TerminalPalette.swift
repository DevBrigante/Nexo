import NexoProtocol

enum TerminalPalette {
    static func of(_ theme: Theme) -> Palette {
        switch theme {
        case .light:
            palette(text: 0x202124, background: 0xFFFFFF, ansi: [
                0x202124, 0xB43225, 0x16724D, 0x8A5A00, 0x076DD7, 0x8E3FA8, 0x0B6F7D, 0x5A5E64,
                0x65696F, 0xC7372A, 0x1A7F56, 0x966300, 0x1A73D9, 0xA04BBB, 0x0E7C8C, 0x3C4043,
            ])
        case .dark:
            palette(text: 0xE7E8EB, background: 0x1C1D20, ansi: [
                0x3A3C42, 0xF28B82, 0x92DFA1, 0xF5C97A, 0x91BBFA, 0xD7A6F0, 0x83D3DC, 0xD5D7DB,
                0xACAFB6, 0xFFB0AB, 0xAFE6BB, 0xFFD9A0, 0xB4D1FC, 0xE6C6F7, 0xA9E3E9, 0xFAFAFA,
            ])
        }
    }

    private static func palette(text: UInt32, background: UInt32, ansi: [UInt32]) -> Palette {
        Palette(text: ColorValue(text), background: ColorValue(background), cursor: ColorValue(text), ansi: ansi.map { ColorValue($0) })
    }
}
