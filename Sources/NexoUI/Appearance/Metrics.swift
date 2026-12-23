import CoreGraphics

enum Metrics {
    static let window = CGSize(width: 1120, height: 780)
    static let minWindow = CGSize(width: 640, height: 480)
    static let gridStep: CGFloat = 20
    static let gridThickness: CGFloat = 0.8
    /// Outlines and separators.
    static let border: CGFloat = 1

    /// How much of a shadow size in the design is blur, and how much is drop.
    enum Shadow {
        static let blur: CGFloat = 1 / 2
        static let drop: CGFloat = 1 / 3
    }

    /// Close, minimize and zoom, in line with the middle of the toolbar.
    enum MacButtons {
        static let firstCenterX: CGFloat = 26
        static let spacing: CGFloat = 19
        static let centerY: CGFloat = 31
    }

    enum Toolbar {
        static let size = CGSize(width: 48, height: 38)
        static let radius: CGFloat = 13
        static let y: CGFloat = 12
        static let icon: CGFloat = 20
        static let shadow: CGFloat = 13
        /// How far the pointer moves before pressing the icon becomes a drag.
        static let dragThreshold: CGFloat = 4
        static let highlight = CGSize(width: 35, height: 30)
        static let highlightRadius: CGFloat = 8
    }

    enum TerminalFrame {
        static let radius: CGFloat = 10
        static let header: CGFloat = 34
        static let footer: CGFloat = 26
        static let focus: CGFloat = 3
        static let focusRadius: CGFloat = 13
        static let icon: CGFloat = 18
        static let iconX: CGFloat = 13
        static let nameX: CGFloat = 40
        static let close: CGFloat = 14
        /// From the left edge of the X to the right edge of the frame.
        static let closeInset: CGFloat = 28
        static let highlight = CGSize(width: 24, height: 24)
        static let highlightRadius: CGFloat = 6
        static let tip = CGSize(width: 128, height: 29)
        static let tipRadius: CGFloat = 6
        /// From the middle of the X to the bottom of the tip.
        static let tipAboveClose: CGFloat = 20
        static let shadow: CGFloat = 19
    }

    enum Footer {
        static let icon: CGFloat = 14
        static let iconX: CGFloat = 12
        static let textX: CGFloat = 34
        static let rightMargin: CGFloat = 12
    }

    enum Terminal {
        static let margin: CGFloat = 15
        static let lineHeight: CGFloat = 19
        static let strikethrough: CGFloat = 1
        static let cursorWidth: CGFloat = 4
        static let cursorWidthOverText: CGFloat = 2
    }

    enum Dialog {
        static let size = CGSize(width: 460, height: 222)
        static let radius: CGFloat = 17
        static let header: CGFloat = 56
        static let margin: CGFloat = 23
        static let titleY: CGFloat = 18
        static let close: CGFloat = 18
        /// From the left edge of the X to the right edge of the dialog.
        static let closeInset: CGFloat = 38
        static let closeY: CGFloat = 20
        static let textY: CGFloat = 78
        static let textLines = 3
        static let secondaryY: CGFloat = 109
        static let textSpacing: CGFloat = 6
        static let buttonSpacing: CGFloat = 12
        static let shadow: CGFloat = 30
        static let buttonHeight: CGFloat = 32
        static let buttonRadius: CGFloat = 8
        static let cancelWidth: CGFloat = 111
        static let closeWidth: CGFloat = 157
        static let buttonsBottom: CGFloat = 23
    }

    enum Notice {
        static let height: CGFloat = 46
        static let radius: CGFloat = 12
        static let bottomInset: CGFloat = 80
        static let minWidth: CGFloat = 310
        static let maxWidth: CGFloat = 800
        static let margin: CGFloat = 17
        /// The design sizes the notice by the number of letters, not by the drawn text.
        static let textLetter: CGFloat = 7.6
        static let actionLetter: CGFloat = 8
        static let slack: CGFloat = 90
        /// From the estimated end of the action to the right edge.
        static let actionInset: CGFloat = 22
        static let shadow: CGFloat = 14
    }

    enum DropPreview {
        static let radius: CGFloat = 10
        static let dash: [CGFloat] = [6, 4]
        static let thickness: CGFloat = 1.5
        static let icon: CGFloat = 15
        static let iconX: CGFloat = 15
        static let textX: CGFloat = 37
        /// From the top of the text to the bottom edge.
        static let textBase: CGFloat = 29
    }

    enum DraggedIcon {
        static let size = CGSize(width: 32, height: 32)
        static let radius: CGFloat = 8
        static let icon: CGFloat = 20
        /// From the pointer to the corner of the icon, so the cursor does not cover it.
        static let offset = CGSize(width: 20, height: 18)
    }
}
