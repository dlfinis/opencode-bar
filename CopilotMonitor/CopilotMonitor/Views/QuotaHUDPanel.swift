import AppKit
import os.log

// Frozen public contract for the Quick Quota HUD (unit u2).
// Signatures below are consumed by the StatusBarController integration and must
// stay stable; the bodies are the u2 implementation.

private let logger = Logger(subsystem: "com.opencodeproviders", category: "QuotaHUDPanel")

// Shorthand for the HUD design tokens so row maths stays readable.
private typealias HUDToken = MenuDesignToken.QuotaHUD

/// Visual state of one HUD row.
enum QuotaHUDStatus: Equatable {
    case loading
    case normal
    case caution
    case critical
    case unavailable

    /// Leading SF Symbol for the row. Symbols are used instead of emoji.
    var symbolName: String {
        switch self {
        case .loading: return "arrow.clockwise"
        case .normal: return "checkmark.circle"
        case .caution: return "exclamationmark.triangle"
        case .critical: return "exclamationmark.octagon"
        case .unavailable: return "questionmark.circle"
        }
    }

    /// VoiceOver description matching `symbolName`.
    var accessibilityLabel: String {
        switch self {
        case .loading: return "Loading"
        case .normal: return "Normal"
        case .caution: return "Caution"
        case .critical: return "Critical"
        case .unavailable: return "Unavailable"
        }
    }

    /// System color for the status symbol and the progress fill. Row text stays
    /// labelColor/secondaryLabelColor: the project forbids colored text.
    var indicatorColor: NSColor {
        switch self {
        case .loading: return .secondaryLabelColor
        case .normal: return .controlAccentColor
        case .caution: return .systemOrange
        case .critical: return .systemRed
        case .unavailable: return .tertiaryLabelColor
        }
    }
}

/// One provider line in the HUD.
struct QuotaHUDRow: Equatable {
    /// Provider (or account) name, left aligned.
    let title: String
    /// Right aligned metric. Must state explicitly whether it is "used" or
    /// "left" per the project wording rules.
    let valueText: String
    /// Secondary line, for example amounts and reset date.
    let detailText: String?
    /// Drives the progress indicator; nil renders no indicator.
    let percentUsed: Double?
    let status: QuotaHUDStatus
}

/// Everything the HUD needs to paint itself, produced by the caller.
struct QuotaHUDSnapshot: Equatable {
    var rows: [QuotaHUDRow]
    var footerText: String?

    static let empty = QuotaHUDSnapshot(rows: [], footerText: nil)
}

/// Pure layout maths, separated from AppKit so it can be unit-tested.
enum QuotaHUDPresenter {
    static let maxVisibleRows = 14

    /// Preferred display order for the HUD.
    ///
    /// This is a display prefix, not a whitelist: identifiers missing from it
    /// still get a row, after this prefix, sorted by `displayName`. Callers pass
    /// the user's enabled set, so a newly added provider can never be silently
    /// dropped from the HUD the way a hardcoded call-site list allowed.
    private static let curatedProviderOrder: [ProviderIdentifier] = [
        .claude,
        .kimi,
        .minimaxCodingPlan,
        .openCodeGo,
        .kiro,
        .grok,
        .codex,
        .commandCode,
        .cursor,
        .zaiCodingPlan,
        .nanoGpt,
        .antigravity,
        .chutes,
        .synthetic,
        .mistral
    ]

    /// Deterministic, total HUD row order for a set of enabled providers.
    ///
    /// The result contains exactly the enabled identifiers: duplicates collapse
    /// (first occurrence wins), the curated prefix keeps its own order, and every
    /// remaining identifier is ordered alphabetically by `displayName` with
    /// `rawValue` as a tiebreaker, so the tail position is stable instead of
    /// depending on dictionary or declaration order. Empty input returns empty.
    ///
    /// Pure: no UserDefaults, no window, no NSApp.
    static func providerOrder(enabled: [ProviderIdentifier]) -> [ProviderIdentifier] {
        let uniqueEnabled = deduplicated(enabled)
        // Sets keep membership checks O(1) so the whole function stays O(n).
        let enabledSet = Set(uniqueEnabled)
        let curated = curatedProviderOrder.filter { enabledSet.contains($0) }
        let curatedSet = Set(curated)
        let remainder = uniqueEnabled
            .filter { !curatedSet.contains($0) }
            .sorted { lhs, rhs in
                if lhs.displayName != rhs.displayName {
                    return lhs.displayName < rhs.displayName
                }
                return lhs.rawValue < rhs.rawValue
            }
        return curated + remainder
    }

    /// Removes repeated elements while preserving first-occurrence order.
    private static func deduplicated(_ identifiers: [ProviderIdentifier]) -> [ProviderIdentifier] {
        var seen = Set<ProviderIdentifier>()
        return identifiers.filter { seen.insert($0).inserted }
    }

    /// True when the row reserves its second line for a detail or a bar.
    static func showsDetail(for row: QuotaHUDRow) -> Bool {
        if let detail = row.detailText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !detail.isEmpty {
            return true
        }
        return row.percentUsed != nil
    }

    /// Height of one painted row.
    static func rowHeight(for row: QuotaHUDRow) -> CGFloat {
        showsDetail(for: row)
            ? MenuDesignToken.QuotaHUD.rowHeight
            : MenuDesignToken.QuotaHUD.titleOnlyRowHeight
    }

    /// Rows that fit inside the visible-row clamp.
    static func visibleRows(from rows: [QuotaHUDRow]) -> ArraySlice<QuotaHUDRow> {
        rows.prefix(maxVisibleRows)
    }

    /// How many rows were dropped by the clamp.
    static func hiddenRowCount(from rows: [QuotaHUDRow]) -> Int {
        max(0, rows.count - maxVisibleRows)
    }

    static func panelSize(for rows: [QuotaHUDRow]) -> NSSize {
        let visible = visibleRows(from: rows)
        var height = MenuDesignToken.QuotaHUD.contentPadding * 2
        if !visible.isEmpty {
            height += visible.reduce(0) { partial, row in partial + rowHeight(for: row) }
            height += CGFloat(visible.count - 1) * MenuDesignToken.QuotaHUD.rowGap
        }
        return NSSize(width: MenuDesignToken.QuotaHUD.panelWidth, height: height)
    }

    /// Panel size including the footer allowance (explicit truncation note or
    /// caller text). The rows-only overload above stays untouched for callers
    /// that have no footer.
    static func panelSize(for snapshot: QuotaHUDSnapshot) -> NSSize {
        var size = panelSize(for: snapshot.rows)
        if footerText(for: snapshot) != nil {
            size.height += MenuDesignToken.QuotaHUD.footerHeight + MenuDesignToken.QuotaHUD.footerGap
        }
        return size
    }

    /// Footer line actually rendered, combining caller text with the truncation
    /// note. Plain words, no emoji.
    static func footerText(for snapshot: QuotaHUDSnapshot) -> String? {
        let callerText = snapshot.footerText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hidden = hiddenRowCount(from: snapshot.rows)
        var parts: [String] = []
        if let callerText, !callerText.isEmpty {
            parts.append(callerText)
        }
        if hidden > 0 {
            parts.append("\(hidden) more providers hidden")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Placement for the panel.
    ///
    /// - `x`: left edge in the screen's own coordinate space, clamped so the
    ///   panel is fully inside the screen even when the anchor sits on an edge or
    ///   the screen is narrower than the panel.
    /// - `y`: distance measured **downwards from the top edge of the screen** to
    ///   the top edge of the panel, i.e. below the menu bar. Screen height is not
    ///   available to this pure function, so the window layer converts it with
    ///   `NSWindow.setFrameTopLeftPoint`.
    /// - Parameter anchorX: status item x in screen coordinates, nil to center.
    static func origin(screenWidth: CGFloat, menuBarHeight: CGFloat, anchorX: CGFloat?, panelSize: NSSize) -> NSPoint {
        let margin = min(MenuDesignToken.QuotaHUD.minScreenMargin, max(0, (screenWidth - panelSize.width) / 2))
        let centered = (screenWidth - panelSize.width) / 2
        let candidate = anchorX.map { $0 - panelSize.width / 2 } ?? centered
        // A screen narrower than the panel collapses to x = 0, so the clamp
        // bounds stay ordered.
        let upperBound = max(margin, screenWidth - panelSize.width - margin)
        let x = min(max(candidate, margin), upperBound)
        let y = max(0, menuBarHeight) + MenuDesignToken.QuotaHUD.topGap
        return NSPoint(x: x, y: y)
    }

    /// Trims `text` to `limit` characters, signalling the cut with an ellipsis
    /// rather than an emoji.
    static func truncated(_ text: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        let characters = Array(text)
        guard characters.count > limit else { return text }
        guard limit > 1 else { return "…" }
        return String(characters.prefix(limit - 1)) + "…"
    }
}

/// Borderless always-on-top panel that shows all provider quotas at a glance.
final class QuotaHUDPanel {
    static let shared = QuotaHUDPanel()

    /// Called when the user asks the HUD to refresh its data.
    var onRefreshRequest: (() -> Void)?

    private(set) var isVisible = false

    private var panel: QuotaHUDWindow?
    private var lastSnapshot: QuotaHUDSnapshot?
    private var localKeyMonitor: Any?
    private var resignKeyObserver: NSObjectProtocol?

    private init() {}

    /// Shows the panel with the given snapshot, or hides it when visible.
    func toggle(snapshot: QuotaHUDSnapshot, anchorX: CGFloat?) {
        if isVisible {
            hide()
        } else {
            show(snapshot: snapshot, anchorX: anchorX)
        }
    }

    /// Replaces the content while the panel stays open.
    func update(snapshot: QuotaHUDSnapshot) {
        // No-op while hidden, and no rebuild when nothing changed: refreshing the
        // same numbers must not flicker.
        guard isVisible, snapshot != lastSnapshot else { return }
        rebuild(with: snapshot)
    }

    func hide() {
        guard isVisible else { return }
        isVisible = false
        removeLocalKeyMonitor()
        panel?.orderOut(nil)

        // `onCancel` is installed once in `ensurePanel()` and stays installed on
        // purpose: it only captures self weakly, and clearing it here would leave
        // `QuotaHUDWindow.cancelOperation` inert for the rest of the process, so
        // Escape would depend on the local monitor alone. A panel that is neither
        // visible nor key never receives cancelOperation, and hide() is
        // idempotent, so keeping the closure costs nothing.
        panel?.contentView = nil
        // Forget the rendered numbers. `show(snapshot:)` always rebuilds, and a
        // stale lastSnapshot must not satisfy the equality guard in `update`.
        lastSnapshot = .empty
        logger.info("Quota HUD hidden")
    }

    // MARK: - Presentation

    private func show(snapshot: QuotaHUDSnapshot, anchorX: CGFloat?) {
        guard let screen = targetScreen() else {
            logger.warning("Quota HUD could not be shown: no screen is available")
            return
        }

        let window = ensurePanel()
        rebuild(with: snapshot)
        position(window: window, on: screen, anchorX: anchorX)
        installLocalKeyMonitor()

        // A nonactivating panel becomes key without bringing the app forward, so
        // the menu bar owner keeps its focus while Escape and "r" still work.
        window.orderFrontRegardless()
        window.makeKey()
        isVisible = true
        logger.info("Quota HUD shown with \(snapshot.rows.count, privacy: .public) rows")
    }

    private func rebuild(with snapshot: QuotaHUDSnapshot) {
        let window = ensurePanel()
        lastSnapshot = snapshot
        let size = QuotaHUDPresenter.panelSize(for: snapshot)
        window.setContentSize(size)
        window.contentView = QuotaHUDContentView(frame: NSRect(origin: .zero, size: size), snapshot: snapshot)
    }

    private func position(window: QuotaHUDWindow, on screen: NSScreen, anchorX: CGFloat?) {
        let menuBarHeight = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        let origin = QuotaHUDPresenter.origin(
            screenWidth: screen.frame.width,
            menuBarHeight: menuBarHeight,
            anchorX: anchorX,
            panelSize: window.frame.size
        )
        let size = window.frame.size
        // The presenter gives x in screen-local space and y measured downwards
        // from the top edge. Never cover the menu bar.
        let x = screen.frame.minX + origin.x
        let topY = min(screen.frame.maxY - origin.y, screen.visibleFrame.maxY)
        if size.height > topY - screen.visibleFrame.minY {
            logger.warning("Quota HUD is taller than the visible frame; rows may clip")
        }
        window.setFrameTopLeftPoint(NSPoint(x: x, y: topY))
    }

    /// The panel belongs to the screen that owns the menu bar; index 0 is that
    /// screen, and the anchor x is measured in its space.
    private func targetScreen() -> NSScreen? {
        NSScreen.screens.first ?? NSScreen.main
    }

    /// Creates the panel once. `onCancel` and the resign-key observer are bound
    /// for the lifetime of the panel rather than per show/hide cycle, so every
    /// dismissal path still works after the first hide.
    private func ensurePanel() -> QuotaHUDWindow {
        if let panel {
            return panel
        }
        let created = QuotaHUDWindow()
        created.onCancel = { [weak self] in
            self?.hide()
        }
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: created,
            queue: .main
        ) { [weak self] _ in
            // Click-away: the HUD only exists while it holds key status.
            self?.hide()
        }
        panel = created
        return created
    }

    // MARK: - Local key handling

    /// Local monitor (never a global one, which would need Accessibility). It is
    /// installed while the HUD is key and removed when it hides.
    private func installLocalKeyMonitor() {
        guard localKeyMonitor == nil else { return }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // Escape closes the HUD.
            if event.keyCode == 53 {
                self.hide()
                return nil
            }
            // Bare "r" requests a refresh; modified keys stay untouched.
            let reserved: NSEvent.ModifierFlags = [.command, .control, .option]
            if event.modifierFlags.isDisjoint(with: reserved),
               event.charactersIgnoringModifiers?.lowercased() == "r" {
                self.onRefreshRequest?()
                return nil
            }
            return event
        }
    }

    private func removeLocalKeyMonitor() {
        guard let localKeyMonitor else { return }
        NSEvent.removeMonitor(localKeyMonitor)
        self.localKeyMonitor = nil
    }
}

/// Nonactivating borderless panel: key input without activating the app.
private final class QuotaHUDWindow: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: MenuDesignToken.QuotaHUD.panelWidth,
                height: MenuDesignToken.QuotaHUD.titleOnlyRowHeight
            ),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        hidesOnDeactivate = false
        isFloatingPanel = true
        hasShadow = true
        becomesKeyOnlyIfNeeded = false
        isOpaque = false
        backgroundColor = .clear
        isMovable = false
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        animationBehavior = .utilityWindow
        title = "Quick Quota"
        setAccessibilityLabel("Quick Quota")
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented for QuotaHUDWindow")
    }

    /// Escape arrives here when the panel is key.
    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

/// Blurred backdrop. Flipped so the top-down row frames produced by the
/// presenter land where they were computed: a plain NSVisualEffectView measures
/// subviews from the bottom and would render the HUD upside down.
private final class QuotaHUDEffectView: NSVisualEffectView {
    override var isFlipped: Bool { true }
}

/// Flipped plain container used for a single HUD row.
private final class QuotaHUDFlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Flipped container so row maths reads top-down like the presenter.
private final class QuotaHUDContentView: NSView {
    override var isFlipped: Bool { true }
    init(frame frameRect: NSRect, snapshot: QuotaHUDSnapshot) {
        super.init(frame: frameRect)
        build(snapshot: snapshot)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented for QuotaHUDContentView")
    }

    private func build(snapshot: QuotaHUDSnapshot) {
        let effect = QuotaHUDEffectView(frame: bounds)
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.autoresizingMask = [.width, .height]
        addSubview(effect)

        let rows = Array(QuotaHUDPresenter.visibleRows(from: snapshot.rows))
        var cursor = HUDToken.contentPadding
        let rowWidth = HUDToken.panelWidth - HUDToken.contentPadding * 2
        let leadingX = HUDToken.iconSize + HUDToken.iconGap
        let valueWidth = min(HUDToken.valueColumnWidth, HUDToken.indicatorWidth)
        let titleWidth = max(0, rowWidth - valueWidth - leadingX - HUDToken.rowGap)

        for row in rows {
            let height = QuotaHUDPresenter.rowHeight(for: row)
            let rowView = QuotaHUDContentView.makeRowView(
                row: row,
                frame: NSRect(x: HUDToken.contentPadding, y: cursor, width: rowWidth, height: height),
                leadingX: leadingX,
                titleWidth: titleWidth,
                valueWidth: valueWidth
            )
            effect.addSubview(rowView)
            cursor += height + HUDToken.rowGap
        }

        guard let footer = QuotaHUDPresenter.footerText(for: snapshot) else { return }
        if !rows.isEmpty {
            cursor -= HUDToken.rowGap
        }
        cursor += HUDToken.footerGap
        let footerLabel = QuotaHUDContentView.makeLabel(
            text: footer,
            font: HUDToken.detailFont,
            color: .secondaryLabelColor,
            alignment: .center,
            frame: NSRect(
                x: HUDToken.contentPadding,
                y: cursor,
                width: rowWidth,
                height: HUDToken.footerHeight
            )
        )
        effect.addSubview(footerLabel)
    }

    /// Right-to-left layout: the value column is fixed on the right, the title
    /// takes the remaining width and truncates, so long provider names can never
    /// overlap the metric.
    private static func makeRowView(
        row: QuotaHUDRow,
        frame: NSRect,
        leadingX: CGFloat,
        titleWidth: CGFloat,
        valueWidth: CGFloat
    ) -> NSView {
        let container = QuotaHUDFlippedView(frame: frame)

        let symbol = NSImageView(frame: NSRect(x: 0, y: HUDToken.titleTopInset, width: HUDToken.iconSize, height: HUDToken.iconSize))
        symbol.image = NSImage(systemSymbolName: row.status.symbolName, accessibilityDescription: row.status.accessibilityLabel)
        symbol.imageScaling = .scaleProportionallyDown
        symbol.contentTintColor = row.status.indicatorColor
        container.addSubview(symbol)

        container.addSubview(makeLabel(
            text: row.title,
            font: HUDToken.titleFont,
            color: .labelColor,
            alignment: .left,
            frame: NSRect(
                x: leadingX,
                y: HUDToken.titleTopInset,
                width: titleWidth,
                height: HUDToken.titleLineHeight
            )
        ))

        container.addSubview(makeLabel(
            text: row.valueText,
            font: HUDToken.valueFont,
            color: .labelColor,
            alignment: .right,
            frame: NSRect(
                x: frame.width - valueWidth,
                y: HUDToken.titleTopInset,
                width: valueWidth,
                height: HUDToken.titleLineHeight
            )
        ))

        guard QuotaHUDPresenter.showsDetail(for: row) else { return container }
        let secondaryY = HUDToken.titleTopInset + HUDToken.titleLineHeight + HUDToken.detailTopGap

        if let percentUsed = row.percentUsed {
            let bar = QuotaHUDProgressBar(frame: NSRect(
                x: frame.width - HUDToken.indicatorWidth,
                y: secondaryY,
                width: HUDToken.indicatorWidth,
                height: HUDToken.indicatorHeight
            ))
            bar.percent = percentUsed
            bar.fillColor = row.status.indicatorColor
            container.addSubview(bar)
        }

        if let detail = row.detailText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !detail.isEmpty {
            container.addSubview(makeLabel(
                text: detail,
                font: HUDToken.detailFont,
                color: .secondaryLabelColor,
                alignment: .left,
                frame: NSRect(
                    x: leadingX,
                    y: secondaryY,
                    width: titleWidth,
                    height: HUDToken.detailLineHeight
                )
            ))
        }

        return container
    }

    private static func makeLabel(
        text: String,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment,
        frame: NSRect
    ) -> NSTextField {
        let label = NSTextField(frame: frame)
        label.stringValue = text
        label.font = font
        label.textColor = color
        label.alignment = alignment
        label.isBezeled = false
        label.isBordered = false
        label.isEditable = false
        label.isSelectable = false
        label.drawsBackground = false
        label.backgroundColor = .clear
        label.usesSingleLineMode = true
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        return label
    }
}

/// Thin quota bar. Color is allowed here because this is a status indicator, not
/// colored text.
private final class QuotaHUDProgressBar: NSView {
    var percent: Double = 0 {
        didSet { needsDisplay = true }
    }
    var fillColor: NSColor = .controlAccentColor {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()

        let bounded = min(max(percent, 0), 100)
        let filledWidth = bounds.width * CGFloat(bounded / 100)
        guard filledWidth > 0 else { return }

        let fillRect = NSRect(x: 0, y: 0, width: filledWidth, height: bounds.height)
        fillColor.setFill()
        NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius).fill()
    }
}
