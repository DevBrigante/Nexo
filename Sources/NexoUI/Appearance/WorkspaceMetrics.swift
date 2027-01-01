import AppKit

extension Metrics {
    /// To make a project, or to change how one looks: the symbol and the color on the left, the name and the folder on the right.
    enum WorkspaceForm {
        static let width: CGFloat = 800
        /// In a low window the card is only as tall as what is in it.
        static let height: CGFloat = 400
        static let left: CGFloat = 300
        static let columnGap: CGFloat = 34
        /// From the title to the columns.
        static let titleGap: CGFloat = 20
        /// From the options to the symbols.
        static let optionsGap: CGFloat = 12
        static let columns = 6
        static let cell: CGFloat = 44
        static let cellGap: CGFloat = 6
        static let cellRadius: CGFloat = 16
        static let symbol: CGFloat = 25
        /// Around the ring of the chosen one, for the one of the keyboard.
        static let keyboardGap: CGFloat = 4
        /// Above the name of the color.
        static let colorGap: CGFloat = 20
        static let swatch: CGFloat = 32
        static let swatchGap: CGFloat = 11
        static let swatchRing: CGFloat = 3
        static let swatchKeyboardGap: CGFloat = 7
        /// Between a field and the name of the next one.
        static let fieldGap: CGFloat = 18
        static let folderIcon: CGFloat = 19
        static let folderIconGap: CGFloat = 12
        /// Of what is wrong with the folder.
        static let problemLines = 3
    }

    /// The list of the projects beside the desk. It is over it, and nothing on the desk moves.
    enum WorkspaceSidebar {
        static let x: CGFloat = 96
        static let y: CGFloat = 72
        static let bottom: CGFloat = 16
        static let width: CGFloat = 332
        static let radius: CGFloat = 30
        static let padding = CGSize(width: 12, height: 14)
        /// To each side of the field.
        static let fieldInset: CGFloat = 2
        static let fieldGap: CGFloat = 10
        static let row: CGFloat = 52
        static let rowRadius: CGFloat = 20
        static let rowGap: CGFloat = 2
        static let rowPadding: CGFloat = 14
        static let icon: CGFloat = 20
        static let iconGap: CGFloat = 11
        /// Of the letters.
        static let title: CGFloat = 15.5
        static let detail: CGFloat = 12.5
        static let footerGap: CGFloat = 6
        /// Above and below the line under the list.
        static let dividerGap: CGFloat = 6
        /// To what else is over the desk.
        static let gapAfter: CGFloat = 12
    }

    /// The symbol of a project at the top of the window.
    enum StripSymbol {
        static let size: CGFloat = 20
        static let leading: CGFloat = 12
        static let gap: CGFloat = 9
    }

    /// The button at the end of a row that opens what can be done with it.
    enum RowMenu {
        static let side: CGFloat = 28
        static let icon: CGFloat = 18
        static let gap: CGFloat = 6
    }
}

extension Fonts {
    static var sidebarTitle: NSFont { inter(Metrics.WorkspaceSidebar.title, weight: 600) }
    static var sidebarDetail: NSFont { inter(Metrics.WorkspaceSidebar.detail, weight: 400) }
    /// The name of a field, in the form of a project.
    static func workspaceLabel(_ measures: Metrics.Modal) -> NSFont {
        inter(measures.textSize - Metrics.WorktreeCard.labelCut, weight: 500)
    }
}
