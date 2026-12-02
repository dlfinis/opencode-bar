import AppKit

/// Centralized design tokens for menu bar UI layout and typography.
/// All custom menu item views MUST use these constants to ensure visual consistency.
enum MenuDesignToken {
    /// Standard dimensions for menu items and UI elements
    enum Dimension {
        /// Menu width in points (standard macOS menu width)
        static let menuWidth: CGFloat = 300
        
        /// Standard menu item height in points
        static let itemHeight: CGFloat = 22
        
        /// Standard font size for menu items
        static let fontSize: CGFloat = 13
        
        /// Standard SF Symbol icon size
        static let iconSize: CGFloat = 16

        /// Gemini icon size is slightly larger to match official visual balance
        static let geminiIconSize: CGFloat = 17
        
        /// Status indicator dot size (e.g., circle.fill for status)
        static let statusDotSize: CGFloat = 8
    }
    
    /// Spacing and margin constants for layout
    enum Spacing {
        /// Left margin for text without icon
        static let leadingOffset: CGFloat = 14
        
        /// Left margin when icon is present
        static let leadingWithIcon: CGFloat = 36
        
        /// Right margin for menu items
        static let trailingMargin: CGFloat = 14
        
        /// Indent for sub-items within a menu section (e.g., reset time under usage row)
        static let submenuIndent: CGFloat = 18
        
        /// Y position offset for single-line text
        static let textYOffset: CGFloat = 3
        
        /// Y position offset for icons
        static let iconYOffset: CGFloat = 3
    }
    
    /// Typography helpers for consistent font usage
    enum Typography {
        /// Default system font at standard size
        static var defaultFont: NSFont {
            NSFont.systemFont(ofSize: Dimension.fontSize)
        }
        
        /// Monospaced font for numeric values and code
        static var monospacedFont: NSFont {
            NSFont.monospacedSystemFont(ofSize: Dimension.fontSize, weight: .regular)
        }
        
        /// Bold system font for emphasis
        static var monospacedBoldFont: NSFont {
            NSFont.monospacedSystemFont(ofSize: Dimension.fontSize, weight: .bold)
        }
        
        /// Bold system font for emphasis
        static var boldFont: NSFont {
            NSFont.boldSystemFont(ofSize: Dimension.fontSize)
        }
    }
    
    /// Computed X position for right-aligned elements
    /// Calculation: menuWidth - trailingMargin - iconSize = 300 - 14 - 16 = 270
    static var rightElementX: CGFloat {
        Dimension.menuWidth - Spacing.trailingMargin - Dimension.iconSize
    }

    /// Tokens for the Quick Quota HUD.
    ///
    /// The HUD is a floating borderless panel rather than an `NSMenu`, so it
    /// needs its own metrics. Values are additive: none of the existing menu
    /// tokens above are changed, and every HUD number lives here so the pure
    /// presenter maths and the panel view maths stay in sync.
    enum QuotaHUD {
        /// Overall HUD width in points.
        static let panelWidth: CGFloat = 320

        /// Row height when the row carries a detail line or progress indicator.
        static let rowHeight: CGFloat = 38

        /// Row height for a single-line row (title and value only).
        static let titleOnlyRowHeight: CGFloat = 24

        /// Vertical gap between stacked rows.
        static let rowGap: CGFloat = 4

        /// Padding inside the HUD container, above the first row and below the
        /// last one, plus the horizontal inset of every row.
        static let contentPadding: CGFloat = 12

        /// Gap between the menu bar and the top edge of the panel.
        static let topGap: CGFloat = 6

        /// Smallest allowed distance from the panel edge to the screen edge.
        static let minScreenMargin: CGFloat = 12

        /// Fixed width of the right-aligned value column. Titles never overlap
        /// it, mirroring the right-to-left layout used by menu rows.
        static let valueColumnWidth: CGFloat = 96

        /// Thin quota bar geometry; aligned under the value column.
        static let indicatorWidth: CGFloat = 96
        static let indicatorHeight: CGFloat = 3

        /// Status symbol size reuses the menu icon size for visual consistency.
        static let iconSize: CGFloat = Dimension.iconSize

        /// Gap between the status symbol and the title text.
        static let iconGap: CGFloat = 8

        /// Baseline maths inside a row.
        static let titleLineHeight: CGFloat = 16
        static let detailLineHeight: CGFloat = 13
        static let titleTopInset: CGFloat = 4
        static let detailTopGap: CGFloat = 2

        /// Height of the optional footer line.
        static let footerHeight: CGFloat = 20

        /// Gap between the last row and the footer line.
        static let footerGap: CGFloat = 6

        /// Secondary line and footer font size (smaller than menu text).
        static let detailFontSize: CGFloat = 11

        /// Bold title font.
        static var titleFont: NSFont { Typography.boldFont }

        /// Right-aligned metric font (monospaced digits).
        static var valueFont: NSFont { Typography.monospacedFont }

        /// Detail and footer font.
        static var detailFont: NSFont { NSFont.systemFont(ofSize: detailFontSize) }
    }
}
