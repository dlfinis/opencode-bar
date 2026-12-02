import AppKit
import XCTest
@testable import OpenCode_Bar

/// Headless coverage for the Quick Quota shortcut binding and HUD maths.
///
/// These tests never register Carbon hot keys and never open a window: they
/// exercise the pure functions only.
final class QuotaHUDTests: XCTestCase {
    // Carbon flag and key values spelled out so a regression in the mapping is
    // visible in the test rather than hidden behind the SDK constants.
    private let commandKey: UInt32 = 256
    private let shiftKey: UInt32 = 512
    private let optionKey: UInt32 = 2048
    private let controlKey: UInt32 = 4096
    private let ansiQ: UInt32 = 12
    private let ansiO: UInt32 = 31

    private func makeRow(
        title: String = "Claude",
        valueText: String = "80% left",
        detailText: String? = nil,
        percentUsed: Double? = nil,
        status: QuotaHUDStatus = .normal
    ) -> QuotaHUDRow {
        QuotaHUDRow(
            title: title,
            valueText: valueText,
            detailText: detailText,
            percentUsed: percentUsed,
            status: status
        )
    }

    // MARK: - Provider order

    func testProviderOrderIsTotalForEachEnabledProvider() {
        let enabled = ProviderIdentifier.allCases
        let ordered = QuotaHUDPresenter.providerOrder(enabled: enabled)

        // The HUD must show every enabled provider: same count, same set.
        XCTAssertEqual(ordered.count, enabled.count)
        XCTAssertEqual(Set(ordered), Set(enabled))
        XCTAssertEqual(Set(ordered).count, ordered.count, "Ordering must not duplicate rows")

        // Deterministic: input order cannot change the result.
        XCTAssertEqual(ordered, QuotaHUDPresenter.providerOrder(enabled: Array(enabled.reversed())))
        XCTAssertEqual(ordered, QuotaHUDPresenter.providerOrder(enabled: enabled))
    }

    func testProviderOrderKeepsEnabledProvidersMissingFromTheOldHardcodedList() {
        // Regression: this enabled set previously rendered only three rows.
        let enabled: [ProviderIdentifier] = [.copilot, .codex, .globAI, .antigravity, .mistral, .deepSeek]
        let ordered = QuotaHUDPresenter.providerOrder(enabled: enabled)

        XCTAssertEqual(ordered.count, 6, "No enabled provider may be dropped")
        XCTAssertEqual(ordered, [.codex, .antigravity, .mistral, .deepSeek, .copilot, .globAI])

        // Curated identifiers keep their prefix positions ahead of the tail.
        XCTAssertEqual(Array(ordered.prefix(3)), [.codex, .antigravity, .mistral])
        // The tail is displayName order: DeepSeek, GitHub Copilot, Glob.AI.
        XCTAssertEqual(ordered.dropFirst(3).map(\.displayName), ["DeepSeek", "GitHub Copilot", "Glob.AI"])
    }

    func testProviderOrderFollowsTheCuratedPrefix() {
        XCTAssertEqual(
            QuotaHUDPresenter.providerOrder(enabled: [.mistral, .codex, .kimi, .claude, .grok]),
            [.claude, .kimi, .grok, .codex, .mistral]
        )
    }

    func testProviderOrderTailUsesDisplayNameNotRawValue() {
        // None of these are curated, so the tail decides the whole order.
        let ordered = QuotaHUDPresenter.providerOrder(enabled: [.copilot, .deepSeek, .globAI])

        XCTAssertEqual(ordered, [.deepSeek, .copilot, .globAI])
        XCTAssertEqual(ordered.map(\.displayName), ["DeepSeek", "GitHub Copilot", "Glob.AI"])
        // The same input sorted by rawValue would start with "copilot".
        XCTAssertNotEqual(ordered.map(\.rawValue), ordered.map(\.rawValue).sorted())
    }

    func testProviderOrderOfEmptyInputIsEmpty() {
        XCTAssertEqual(QuotaHUDPresenter.providerOrder(enabled: []), [])
    }

    func testProviderOrderCollapsesDuplicatedInput() {
        let duplicated: [ProviderIdentifier] = [.mistral, .copilot, .mistral, .deepSeek, .copilot]
        let ordered = QuotaHUDPresenter.providerOrder(enabled: duplicated)

        XCTAssertEqual(ordered, [.mistral, .deepSeek, .copilot])
        XCTAssertEqual(Set(ordered).count, ordered.count)
    }

    // MARK: - Binding

    func testBindingCodableRoundTrip() throws {
        let binding = GlobalHotKeyBinding(keyCode: ansiQ, modifiers: commandKey | optionKey)
        let data = try JSONEncoder().encode(binding)
        let decoded = try JSONDecoder().decode(GlobalHotKeyBinding.self, from: data)

        XCTAssertEqual(decoded, binding)
        XCTAssertEqual(decoded.hashValue, binding.hashValue)

        // Persisted shape uses the declared property names.
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["keyCode"] as? UInt32, ansiQ)
        XCTAssertEqual(object["modifiers"] as? UInt32, commandKey | optionKey)
    }

    func testPresetRawValuesAreStableAndUnique() {
        let rawValues = HotKeyPreset.allCases.map(\.rawValue)
        XCTAssertEqual(Set(rawValues).count, rawValues.count)
        XCTAssertEqual(
            rawValues,
            ["disabled", "optionCommandQ", "controlOptionQ", "optionCommandShiftQ", "optionCommandO"]
        )
        for preset in HotKeyPreset.allCases {
            XCTAssertEqual(HotKeyPreset(rawValue: preset.rawValue), preset)
        }
    }

    func testEveryEnabledPresetHasItsOwnBinding() {
        XCTAssertNil(HotKeyPreset.disabled.binding)

        let enabled = HotKeyPreset.allCases.filter { $0 != .disabled }
        XCTAssertEqual(enabled.count, 4)

        let bindings = enabled.compactMap(\.binding)
        XCTAssertEqual(bindings.count, enabled.count)
        XCTAssertEqual(Set(bindings).count, enabled.count, "Each preset must own a distinct hot key")

        XCTAssertEqual(HotKeyPreset.optionCommandQ.binding, GlobalHotKeyBinding(keyCode: ansiQ, modifiers: 2_304))
        XCTAssertEqual(HotKeyPreset.controlOptionQ.binding, GlobalHotKeyBinding(keyCode: ansiQ, modifiers: 6_144))
        XCTAssertEqual(HotKeyPreset.optionCommandShiftQ.binding, GlobalHotKeyBinding(keyCode: ansiQ, modifiers: 2_816))
        XCTAssertEqual(HotKeyPreset.optionCommandO.binding, GlobalHotKeyBinding(keyCode: ansiO, modifiers: 2_304))
    }

    // MARK: - Labels and glyphs

    func testDescribeOrdersControlOptionShiftCommandThenLetter() {
        XCTAssertEqual(
            GlobalHotKeyManager.describe(keyCode: ansiQ, modifiers: controlKey | optionKey | shiftKey | commandKey),
            "⌃⌥⇧⌘Q"
        )
        XCTAssertEqual(GlobalHotKeyManager.describe(keyCode: ansiO, modifiers: commandKey | optionKey), "⌥⌘O")
        XCTAssertEqual(GlobalHotKeyManager.describe(keyCode: ansiQ, modifiers: controlKey | optionKey), "⌃⌥Q")
        XCTAssertEqual(GlobalHotKeyManager.describe(keyCode: ansiQ, modifiers: 0), "Q")
        // Unknown key codes stay renderable instead of dropping the modifiers.
        XCTAssertEqual(GlobalHotKeyManager.describe(keyCode: 99, modifiers: commandKey), "⌘?")
    }

    func testPresetGlyphTitlesMatchDescribe() {
        XCTAssertEqual(HotKeyPreset.disabled.glyphTitle, "")
        XCTAssertEqual(HotKeyPreset.optionCommandQ.glyphTitle, "⌥⌘Q")
        XCTAssertEqual(HotKeyPreset.controlOptionQ.glyphTitle, "⌃⌥Q")
        XCTAssertEqual(HotKeyPreset.optionCommandShiftQ.glyphTitle, "⌥⇧⌘Q")
        XCTAssertEqual(HotKeyPreset.optionCommandO.glyphTitle, "⌥⌘O")

        for preset in HotKeyPreset.allCases {
            guard let binding = preset.binding else { continue }
            XCTAssertEqual(
                preset.glyphTitle,
                GlobalHotKeyManager.describe(keyCode: binding.keyCode, modifiers: binding.modifiers)
            )
        }
    }

    func testMenuTitlesArePlainEnglishWithoutGlyphs() {
        XCTAssertEqual(HotKeyPreset.disabled.menuTitle, "Off")
        XCTAssertEqual(HotKeyPreset.optionCommandQ.menuTitle, "Option-Command-Q")
        XCTAssertEqual(HotKeyPreset.controlOptionQ.menuTitle, "Control-Option-Q")
        XCTAssertEqual(HotKeyPreset.optionCommandShiftQ.menuTitle, "Option-Shift-Command-Q")
        XCTAssertEqual(HotKeyPreset.optionCommandO.menuTitle, "Option-Command-O")

        for preset in HotKeyPreset.allCases {
            let title = preset.menuTitle
            for glyph in ["⌃", "⌥", "⇧", "⌘"] {
                XCTAssertFalse(title.contains(glyph), "menuTitle must stay plain words: \(title)")
            }
            let modifierCount = presentModifierCount(in: preset.binding?.modifiers ?? 0)
            // One word per modifier plus the key letter, or the single word "Off".
            XCTAssertEqual(title.split(separator: "-").count, modifierCount == 0 ? 1 : modifierCount + 1, title)
        }
    }

    /// Counts the Carbon modifier bits the presets are allowed to use.
    private func presentModifierCount(in modifiers: UInt32) -> Int {
        [commandKey, shiftKey, optionKey, controlKey].filter { modifiers & $0 != 0 }.count
    }

    func testCocoaModifiersMapping() {
        XCTAssertEqual(GlobalHotKeyManager.cocoaModifiers(commandKey | optionKey), [.command, .option])
        XCTAssertEqual(GlobalHotKeyManager.cocoaModifiers(controlKey | optionKey), [.control, .option])
        XCTAssertEqual(GlobalHotKeyManager.cocoaModifiers(commandKey | optionKey | shiftKey), [.command, .option, .shift])
        XCTAssertEqual(GlobalHotKeyManager.cocoaModifiers(controlKey), [.control])
        XCTAssertEqual(GlobalHotKeyManager.cocoaModifiers(shiftKey), [.shift])
        XCTAssertEqual(GlobalHotKeyManager.cocoaModifiers(0), [])
    }

    func testMenuShortcutMembersAgreeWithBinding() throws {
        XCTAssertEqual(HotKeyPreset.disabled.keyEquivalent, "")
        XCTAssertEqual(HotKeyPreset.disabled.modifierFlags, [])

        for preset in HotKeyPreset.allCases where preset != .disabled {
            let binding = try XCTUnwrap(preset.binding, "\(preset.rawValue) must expose a binding")
            let keyEquivalent = preset.keyEquivalent

            XCTAssertEqual(keyEquivalent.count, 1, "\(preset.rawValue) maps to a single character")
            XCTAssertEqual(keyEquivalent, keyEquivalent.lowercased())
            XCTAssertEqual(
                keyEquivalent.uppercased(),
                GlobalHotKeyManager.keyName(for: binding.keyCode),
                "\(preset.rawValue) keyEquivalent must match its Carbon key code"
            )
            XCTAssertEqual(
                preset.modifierFlags,
                GlobalHotKeyManager.cocoaModifiers(binding.modifiers),
                "\(preset.rawValue) modifierFlags must match its Carbon modifiers"
            )
            XCTAssertTrue(preset.modifierFlags.contains(.option), "\(preset.rawValue) always uses Option")
        }

        XCTAssertEqual(HotKeyPreset.optionCommandQ.keyEquivalent, "q")
        XCTAssertEqual(HotKeyPreset.optionCommandO.keyEquivalent, "o")
        XCTAssertEqual(HotKeyPreset.optionCommandQ.modifierFlags, [.command, .option])
        XCTAssertEqual(HotKeyPreset.controlOptionQ.modifierFlags, [.control, .option])
        XCTAssertEqual(HotKeyPreset.optionCommandShiftQ.modifierFlags, [.command, .option, .shift])
    }

    // MARK: - Presenter sizing

    func testRowHeightAccountsForDetailAndIndicator() {
        let titleOnly = makeRow(detailText: nil, percentUsed: nil)
        let withDetail = makeRow(detailText: "Reset Jan 1", percentUsed: nil)
        let withIndicator = makeRow(detailText: nil, percentUsed: 50)
        let blankDetail = makeRow(detailText: "   ", percentUsed: nil)

        XCTAssertFalse(QuotaHUDPresenter.showsDetail(for: titleOnly))
        XCTAssertTrue(QuotaHUDPresenter.showsDetail(for: withDetail))
        XCTAssertTrue(QuotaHUDPresenter.showsDetail(for: withIndicator))
        XCTAssertFalse(QuotaHUDPresenter.showsDetail(for: blankDetail))

        XCTAssertEqual(QuotaHUDPresenter.rowHeight(for: titleOnly), MenuDesignToken.QuotaHUD.titleOnlyRowHeight)
        XCTAssertEqual(QuotaHUDPresenter.rowHeight(for: withDetail), MenuDesignToken.QuotaHUD.rowHeight)
    }

    func testPanelSizeGrowsMonotonicallyThenClamps() {
        let row = makeRow(percentUsed: 20)
        var previous = QuotaHUDPresenter.panelSize(for: [])

        for count in 1...QuotaHUDPresenter.maxVisibleRows {
            let size = QuotaHUDPresenter.panelSize(for: Array(repeating: row, count: count))
            XCTAssertEqual(size.width, MenuDesignToken.QuotaHUD.panelWidth)
            XCTAssertGreaterThan(size.height, previous.height, "Height must grow with each row")
            previous = size
        }

        let overflow = QuotaHUDPresenter.panelSize(for: Array(repeating: row, count: QuotaHUDPresenter.maxVisibleRows + 6))
        XCTAssertEqual(overflow, previous, "Rows past maxVisibleRows must not grow the panel")
        XCTAssertEqual(QuotaHUDPresenter.visibleRows(from: Array(repeating: row, count: 30)).count, QuotaHUDPresenter.maxVisibleRows)
        XCTAssertEqual(QuotaHUDPresenter.hiddenRowCount(from: Array(repeating: row, count: 30)), 30 - QuotaHUDPresenter.maxVisibleRows)
    }

    func testPanelSizeAccountsForFooterLine() {
        let rows = Array(repeating: makeRow(detailText: "Reset Jan 1"), count: 3)
        let withoutFooter = QuotaHUDPresenter.panelSize(for: rows)
        let snapshot = QuotaHUDSnapshot(rows: rows, footerText: "Updated just now")
        let withFooter = QuotaHUDPresenter.panelSize(for: snapshot)

        XCTAssertEqual(
            withFooter.height,
            withoutFooter.height + MenuDesignToken.QuotaHUD.footerHeight + MenuDesignToken.QuotaHUD.footerGap
        )
        XCTAssertEqual(
            QuotaHUDPresenter.footerText(for: snapshot),
            "Updated just now"
        )
    }

    func testFooterCombinesCallerTextWithTruncationNote() {
        let rows = Array(repeating: makeRow(), count: QuotaHUDPresenter.maxVisibleRows + 3)
        XCTAssertEqual(
            QuotaHUDPresenter.footerText(for: QuotaHUDSnapshot(rows: rows, footerText: "Updated just now")),
            "Updated just now · 3 more providers hidden"
        )
        XCTAssertEqual(
            QuotaHUDPresenter.footerText(for: QuotaHUDSnapshot(rows: rows, footerText: nil)),
            "3 more providers hidden"
        )
        // Blank caller text is dropped, and no emoji is used for the note.
        XCTAssertNil(QuotaHUDPresenter.footerText(for: QuotaHUDSnapshot(rows: [], footerText: "   ")))
        XCTAssertFalse(QuotaHUDPresenter.footerText(for: QuotaHUDSnapshot(rows: rows, footerText: nil))?.contains("…") ?? true)
    }

    /// `QuotaHUDSnapshot.empty` is the reset value `QuotaHUDPanel.hide()` stores
    /// as its last snapshot, so it must describe a panel with no rows, no footer
    /// and no content height beyond the container padding.
    func testEmptySnapshotIsTheHiddenPanelResetValue() {
        XCTAssertEqual(QuotaHUDSnapshot.empty.rows.count, 0)
        XCTAssertNil(QuotaHUDSnapshot.empty.footerText)
        XCTAssertNil(QuotaHUDPresenter.footerText(for: .empty))
        XCTAssertEqual(QuotaHUDPresenter.hiddenRowCount(from: QuotaHUDSnapshot.empty.rows), 0)
        XCTAssertTrue(QuotaHUDPresenter.visibleRows(from: QuotaHUDSnapshot.empty.rows).isEmpty)

        let size = QuotaHUDPresenter.panelSize(for: QuotaHUDSnapshot.empty)
        XCTAssertEqual(size, QuotaHUDPresenter.panelSize(for: []))
        XCTAssertEqual(size.width, MenuDesignToken.QuotaHUD.panelWidth)
        XCTAssertEqual(size.height, MenuDesignToken.QuotaHUD.contentPadding * 2)

        // Even the reset layout keeps a usable on-screen origin.
        let origin = QuotaHUDPresenter.origin(
            screenWidth: size.width,
            menuBarHeight: 24,
            anchorX: nil,
            panelSize: size
        )
        XCTAssertEqual(origin.x, 0)
        XCTAssertGreaterThan(origin.y, 0)
    }

    // MARK: - Presenter placement

    func testOriginForTheThreeAnchorCases() {
        let size = NSSize(width: MenuDesignToken.QuotaHUD.panelWidth, height: 200)
        let margin = MenuDesignToken.QuotaHUD.minScreenMargin

        let centered = QuotaHUDPresenter.origin(screenWidth: 1512, menuBarHeight: 24, anchorX: nil, panelSize: size)
        XCTAssertEqual(centered.x, (1512 - size.width) / 2)
        XCTAssertEqual(centered.y, 24 + MenuDesignToken.QuotaHUD.topGap)

        let nearLeft = QuotaHUDPresenter.origin(screenWidth: 1512, menuBarHeight: 24, anchorX: 8, panelSize: size)
        XCTAssertEqual(nearLeft.x, margin)

        let nearRight = QuotaHUDPresenter.origin(screenWidth: 1512, menuBarHeight: 24, anchorX: 1508, panelSize: size)
        XCTAssertEqual(nearRight.x, 1512 - size.width - margin)

        // An anchor in the middle centers the panel under the status item.
        let anchored = QuotaHUDPresenter.origin(screenWidth: 1512, menuBarHeight: 24, anchorX: 800, panelSize: size)
        XCTAssertEqual(anchored.x, 800 - size.width / 2)
    }

    func testOriginStaysOnScreenForEveryAnchorIncludingNarrowScreens() {
        let size = NSSize(width: MenuDesignToken.QuotaHUD.panelWidth, height: 240)

        for screenWidth in stride(from: CGFloat(240), through: 2560, by: 80) {
            for anchor in stride(from: CGFloat(-400), through: screenWidth + 400, by: 40) {
                let origin = QuotaHUDPresenter.origin(
                    screenWidth: screenWidth,
                    menuBarHeight: 24,
                    anchorX: anchor,
                    panelSize: size
                )
                XCTAssertGreaterThanOrEqual(origin.x, 0, "Panel must not start left of the screen")
                XCTAssertLessThanOrEqual(
                    origin.x + size.width,
                    max(screenWidth, size.width),
                    "Panel must not spill past the right edge"
                )
            }

            let nilAnchor = QuotaHUDPresenter.origin(
                screenWidth: screenWidth,
                menuBarHeight: 24,
                anchorX: nil,
                panelSize: size
            )
            XCTAssertGreaterThanOrEqual(nilAnchor.x, 0)
            XCTAssertLessThanOrEqual(nilAnchor.x + size.width, max(screenWidth, size.width))
        }
    }

    func testOriginIgnoresNegativeMenuBarHeight() {
        let size = NSSize(width: 320, height: 200)
        let origin = QuotaHUDPresenter.origin(screenWidth: 1512, menuBarHeight: -12, anchorX: nil, panelSize: size)
        XCTAssertEqual(origin.y, MenuDesignToken.QuotaHUD.topGap)
    }

    // MARK: - Truncation

    func testTruncatedRespectsLimitAndSignalsCutWithoutEmoji() {
        XCTAssertEqual(QuotaHUDPresenter.truncated("OpenCode Zen", limit: 20), "OpenCode Zen")
        // limit counts the ellipsis, so 7 visible characters remain.
        XCTAssertEqual(QuotaHUDPresenter.truncated("OpenCode Zen", limit: 8), "OpenCod…")
        XCTAssertEqual(QuotaHUDPresenter.truncated("OpenCode Zen", limit: 12), "OpenCode Zen")
        XCTAssertEqual(QuotaHUDPresenter.truncated("abc", limit: 1), "…")
        XCTAssertEqual(QuotaHUDPresenter.truncated("abc", limit: 0), "")
        XCTAssertEqual(QuotaHUDPresenter.truncated("abc", limit: -5), "")
        XCTAssertEqual(QuotaHUDPresenter.truncated("", limit: 5), "")

        let cut = QuotaHUDPresenter.truncated("Antigravity Gemini", limit: 10)
        XCTAssertEqual(Array(cut).count, 10)
        XCTAssertTrue(cut.hasSuffix("…"))
        XCTAssertFalse(cut.contains("⚠"), "Truncation must not rely on emoji")
        // Production contract: the HUD detail line is capped at 58 characters and
        // the result never exceeds the requested limit.
        XCTAssertEqual(Array(QuotaHUDPresenter.truncated(String(repeating: "x", count: 90), limit: 58)).count, 58)
    }

    // MARK: - HUD rows

    func testStatusMappingUsesSymbolsAndSystemColors() throws {
        let expectedSymbols: [QuotaHUDStatus: String] = [
            .loading: "arrow.clockwise",
            .normal: "checkmark.circle",
            .caution: "exclamationmark.triangle",
            .critical: "exclamationmark.octagon",
            .unavailable: "questionmark.circle"
        ]
        let statuses = [QuotaHUDStatus.loading, .normal, .caution, .critical, .unavailable]
        XCTAssertEqual(Set(statuses).count, statuses.count)

        for status in statuses {
            let symbol = try XCTUnwrap(expectedSymbols[status])
            XCTAssertEqual(status.symbolName, symbol)
            XCTAssertFalse(status.symbolName.isEmpty)
            XCTAssertFalse(status.accessibilityLabel.isEmpty)
            // Every symbol must resolve, otherwise the row loses its status icon.
            XCTAssertNotNil(
                NSImage(systemSymbolName: status.symbolName, accessibilityDescription: status.accessibilityLabel),
                "Missing SF Symbol: \(status.symbolName)"
            )
        }

        // Indicator colors stay in the allowed system palette family, and the
        // critical state is visually distinct from the normal state.
        XCTAssertNotEqual(QuotaHUDStatus.normal.indicatorColor, QuotaHUDStatus.critical.indicatorColor)
        XCTAssertEqual(QuotaHUDStatus.critical.indicatorColor, .systemRed)
        XCTAssertEqual(QuotaHUDStatus.caution.indicatorColor, .systemOrange)
    }
}
