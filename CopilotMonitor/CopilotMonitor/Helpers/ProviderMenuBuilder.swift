import AppKit
import Foundation

struct GroupedModelUsageWindow {
    let models: [String]
    let usedPercent: Double
    let resetDate: Date?

    var primaryModelForSort: String {
        models.first ?? ""
    }
}

enum ModelUsageGrouper {
    private struct GroupKey: Hashable {
        let remainingPercentBitPattern: UInt64
        let resetEpochMillisecond: Int64?
        // If reset time is missing, do not group models together (stricter and avoids false pooling).
        let modelWhenNoReset: String?
    }

    static func groupedUsageWindows(
        modelBreakdown: [String: Double],
        modelResetTimes: [String: Date]? = nil
    ) -> [GroupedModelUsageWindow] {
        var modelsByKey: [GroupKey: [String]] = [:]
        var groupDetailsByKey: [GroupKey: (remainingPercent: Double, resetDate: Date?)] = [:]

        for (model, remainingPercent) in modelBreakdown {
            let resetDate = modelResetTimes?[model]
            // Group only when quota usage and reset window are truly identical.
            let key = GroupKey(
                remainingPercentBitPattern: remainingPercent.bitPattern,
                resetEpochMillisecond: resetDate.map { Int64($0.timeIntervalSince1970 * 1000.0) },
                modelWhenNoReset: resetDate == nil ? model : nil
            )
            modelsByKey[key, default: []].append(model)
            groupDetailsByKey[key] = (remainingPercent: remainingPercent, resetDate: resetDate)
        }

        return modelsByKey
            .map { key, models in
                let sortedModels = models.sorted {
                    $0.localizedStandardCompare($1) == .orderedAscending
                }
                let detail = groupDetailsByKey[key]
                let remainingPercent = detail?.remainingPercent ?? 100.0
                return GroupedModelUsageWindow(
                    models: sortedModels,
                    usedPercent: max(0.0, 100.0 - remainingPercent),
                    resetDate: detail?.resetDate
                )
            }
            .sorted { lhs, rhs in
                if lhs.usedPercent != rhs.usedPercent {
                    return lhs.usedPercent > rhs.usedPercent
                }
                return lhs.primaryModelForSort.localizedStandardCompare(rhs.primaryModelForSort) == .orderedAscending
            }
    }
}

struct DeepSeekBalanceDetailRow: Equatable {
    let label: String
    let currency: String
    let currencySymbol: String
    let value: Double
}

extension StatusBarController {

    func createDetailSubmenu(
        _ details: DetailedUsage,
        identifier: ProviderIdentifier,
        accountId: String? = nil,
        balanceInfos: [ProviderBalanceInfo]? = nil,
        vercelCalibration: VercelTokenPassCalibration = .shared
    ) -> NSMenu {
        let submenu = NSMenu()
        let subscriptionAccountId = resolvedSubscriptionAccountId(details: details, fallback: accountId)

        switch identifier {
        case .deepSeek:
            if let balanceInfos, !balanceInfos.isEmpty {
                for row in Self.deepSeekBalanceRows(balanceInfos: balanceInfos) {
                    let item = NSMenuItem()
                    item.view = createDisabledLabelView(
                        text: "\(row.label) (\(row.currency)): \(row.currencySymbol)\(String(format: "%.2f", row.value))"
                    )
                    submenu.addItem(item)
                }
            } else {
                for (label, value) in Self.deepSeekBalanceRows(details: details) {
                    let item = NSMenuItem()
                    item.view = createDisabledLabelView(text: String(format: "%@: %@%.2f", label, details.balanceCurrencySymbol, value))
                    submenu.addItem(item)
                }
            }

        case .mistral:
            // Mistral reports an organization budget per billing period. The
            // Vibe budget is the primary quota (coding assistant usage); the
            // API budget is the secondary window. Both are rendered with the
            // reported currency instead of the generic USD-only rows.
            let currencySymbol = details.balanceCurrencySymbol
            let primaryLabel = details.mistralPrimaryBudgetLabel ?? "Budget"
            let primaryPercent: Double? = {
                guard let used = details.monthlyUsage,
                      let limit = details.limit,
                      limit > 0 else { return nil }
                return min(max((used / limit) * 100.0, 0), 100)
            }()

            if let primaryPercent {
                createUsageWindowRow(
                    label: primaryLabel,
                    usagePercent: primaryPercent,
                    resetDate: details.primaryReset,
                    isMonthly: true,
                    percentText: Self.subOnePercentText(primaryPercent)
                ).forEach { submenu.addItem($0) }
            }

            if let used = details.monthlyUsage, let limit = details.limit {
                let usedItem = NSMenuItem()
                usedItem.view = createDisabledLabelView(
                    text: String(format: "Used: %@%.2f / %@%.2f", currencySymbol, used, currencySymbol, limit),
                    icon: NSImage(systemSymbolName: "chart.bar", accessibilityDescription: "Budget Used")
                )
                submenu.addItem(usedItem)

                let remaining = details.limitRemaining ?? max(0, limit - used)
                let remainingItem = NSMenuItem()
                remainingItem.view = createDisabledLabelView(
                    text: String(format: "Remaining: %@%.2f", currencySymbol, remaining),
                    icon: NSImage(systemSymbolName: "creditcard", accessibilityDescription: "Budget Remaining")
                )
                submenu.addItem(remainingItem)
            }

            if let apiPercent = details.secondaryUsage {
                submenu.addItem(NSMenuItem.separator())
                createUsageWindowRow(
                    label: "API Budget",
                    usagePercent: apiPercent,
                    resetDate: details.secondaryReset,
                    isMonthly: true,
                    percentText: Self.subOnePercentText(apiPercent)
                ).forEach { submenu.addItem($0) }

                if let apiLimit = details.mistralAPIBudgetLimit, apiLimit > 0 {
                    let apiUsed = apiLimit * apiPercent / 100.0
                    let apiRemaining = max(0, apiLimit - apiUsed)

                    let apiUsedItem = NSMenuItem()
                    apiUsedItem.view = createDisabledLabelView(
                        text: String(format: "Used: %@%.2f / %@%.2f", currencySymbol, apiUsed, currencySymbol, apiLimit),
                        icon: NSImage(systemSymbolName: "chart.bar", accessibilityDescription: "API Budget Used")
                    )
                    submenu.addItem(apiUsedItem)

                    let apiRemainingItem = NSMenuItem()
                    apiRemainingItem.view = createDisabledLabelView(
                        text: String(format: "Remaining: %@%.2f", currencySymbol, apiRemaining),
                        icon: NSImage(systemSymbolName: "creditcard", accessibilityDescription: "API Budget Remaining")
                    )
                    submenu.addItem(apiRemainingItem)
                }
            }

            let trimmedEmail = details.email?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let trimmedPlan = details.planType?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let trimmedSummary = details.authUsageSummary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedEmail.isEmpty || !trimmedPlan.isEmpty || !trimmedSummary.isEmpty {
                submenu.addItem(NSMenuItem.separator())
            }

            if !trimmedEmail.isEmpty {
                let emailItem = NSMenuItem()
                emailItem.view = createDisabledLabelView(
                    text: "Email: \(trimmedEmail)",
                    icon: NSImage(systemSymbolName: "person.circle", accessibilityDescription: "User Email")
                )
                submenu.addItem(emailItem)
            }

            if !trimmedPlan.isEmpty {
                let planItem = NSMenuItem()
                planItem.view = createDisabledLabelView(
                    text: "Plan: \(trimmedPlan)",
                    icon: NSImage(systemSymbolName: "person.crop.circle", accessibilityDescription: "Plan")
                )
                submenu.addItem(planItem)
            }

            if !trimmedSummary.isEmpty {
                let summaryItem = NSMenuItem()
                summaryItem.view = createDisabledLabelView(
                    text: trimmedSummary,
                    icon: NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: "Billing Mode")
                )
                submenu.addItem(summaryItem)
            }

            if let authSource = details.authSource, !authSource.isEmpty {
                submenu.addItem(NSMenuItem.separator())
                let authItem = NSMenuItem()
                authItem.view = createDisabledLabelView(
                    text: "Token From: \(authSource)",
                    icon: NSImage(systemSymbolName: "key", accessibilityDescription: "Auth Source"),
                    multiline: true
                )
                submenu.addItem(authItem)
            }

            return submenu

        case .openRouter:
            if let remaining = details.creditsRemaining {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: String(format: "Credits: $%.0f", remaining))
                submenu.addItem(item)
            }

        case .vercel:
            var hasTokenPassRows = false

            if let granted = details.vercelTokenPassGranted,
               let remaining = details.vercelTokenPassRemaining,
               granted > 0 {
                let used = max(granted - remaining, 0)
                let usagePercent = min(max((used / granted) * 100.0, 0), 999)
                createUsageWindowRow(
                    label: "Token Pass (Monthly Allowance)",
                    usagePercent: usagePercent,
                    resetDate: details.vercelTokenPassReset,
                    isMonthly: true
                ).forEach { submenu.addItem($0) }

                let allowanceHint = NSMenuItem()
                allowanceHint.view = createDisabledLabelView(
                    text: "Shared monthly allowance for featured models.",
                    icon: NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Token Pass Allowance")
                )
                submenu.addItem(allowanceHint)

                let usedItem = NSMenuItem()
                usedItem.view = createDisabledLabelView(
                    text: String(format: "Used: $%.2f / $%.2f", used, granted),
                    icon: NSImage(systemSymbolName: "chart.bar", accessibilityDescription: "Token Pass Used")
                )
                submenu.addItem(usedItem)

                let remainingItem = NSMenuItem()
                remainingItem.view = createDisabledLabelView(
                    text: String(format: "Remaining: $%.2f", remaining),
                    icon: NSImage(systemSymbolName: "creditcard", accessibilityDescription: "Token Pass Remaining")
                )
                submenu.addItem(remainingItem)

                if let resetAt = details.vercelTokenPassReset {
                    if let pace = vercelCalibration.currentPace(
                        granted: granted,
                        remaining: remaining,
                        resetsAt: resetAt
                    ) {
                        let paceItem = NSMenuItem()
                        paceItem.view = createVercelPaceView(pace: pace, granted: granted)
                        submenu.addItem(paceItem)

                        if let days = pace.daysToExhaustion, days > 0 {
                            let runsOutItem = NSMenuItem()
                            runsOutItem.view = createDisabledLabelView(
                                text: Self.vercelRunsOutText(days: days),
                                icon: NSImage(systemSymbolName: "hourglass", accessibilityDescription: "Estimated Exhaustion")
                            )
                            submenu.addItem(runsOutItem)
                        }
                    } else {
                        let collectingItem = NSMenuItem()
                        collectingItem.view = createDisabledLabelView(text: "Pace: collecting samples")
                        submenu.addItem(collectingItem)
                    }
                }
                hasTokenPassRows = true
            } else {
                // Without both grant and remaining, omit the monthly usage math
                // and still show whatever the API reported.
                if let granted = details.vercelTokenPassGranted {
                    let item = NSMenuItem()
                    item.view = createDisabledLabelView(
                        text: String(format: "Token Pass allowance granted: $%.2f", granted),
                        icon: NSImage(systemSymbolName: "creditcard", accessibilityDescription: "Token Pass Granted")
                    )
                    submenu.addItem(item)
                    hasTokenPassRows = true
                }
                if let remaining = details.vercelTokenPassRemaining {
                    let item = NSMenuItem()
                    item.view = createDisabledLabelView(
                        text: String(format: "Token Pass allowance remaining: $%.2f", remaining),
                        icon: NSImage(systemSymbolName: "creditcard", accessibilityDescription: "Token Pass Remaining")
                    )
                    submenu.addItem(item)
                    hasTokenPassRows = true
                }
                if let resetDate = details.vercelTokenPassReset {
                    let formatter = DateFormatter()
                    formatter.dateFormat = "yyyy-MM-dd HH:mm zzz"
                    formatter.timeZone = TimeZone.current
                    let item = NSMenuItem()
                    item.view = createDisabledLabelView(
                        text: "Token Pass allowance resets: \(formatter.string(from: resetDate))",
                        icon: NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: "Token Pass Reset")
                    )
                    submenu.addItem(item)
                    hasTokenPassRows = true
                }
            }

            if let limit = details.vercelWindowLimit,
               let used = details.vercelWindowUsed,
               limit > 0 {
                let usagePercent = min(max((used / limit) * 100.0, 0), 999)
                if hasTokenPassRows {
                    submenu.addItem(NSMenuItem.separator())
                }
                createUsageWindowRow(
                    label: "5h",
                    usagePercent: usagePercent,
                    resetDate: details.vercelWindowReset,
                    windowHours: 5
                ).forEach { submenu.addItem($0) }

                let usedItem = NSMenuItem()
                usedItem.view = createDisabledLabelView(
                    text: String(format: "Used: $%.2f / $%.2f", used, limit),
                    icon: NSImage(systemSymbolName: "chart.bar", accessibilityDescription: "5h Window Used")
                )
                submenu.addItem(usedItem)

                let remainingItem = NSMenuItem()
                remainingItem.view = createDisabledLabelView(
                    text: String(format: "Remaining: $%.2f", max(limit - used, 0)),
                    icon: NSImage(systemSymbolName: "creditcard", accessibilityDescription: "5h Window Remaining")
                )
                submenu.addItem(remainingItem)
                hasTokenPassRows = true
            }

            if hasTokenPassRows {
                submenu.addItem(NSMenuItem.separator())
            }

            if let balance = details.creditsBalance {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(
                    text: String(format: "AI Gateway Credits: $%.2f", balance),
                    icon: NSImage(systemSymbolName: "creditcard", accessibilityDescription: "AI Gateway Credits")
                )
                submenu.addItem(item)

                // Separate pool from the Token Pass allowance above: these
                // prepaid credits cover non-featured models and are the fallback
                // once the pass runs out.
                let creditsHint = NSMenuItem()
                creditsHint.view = createDisabledLabelView(
                    text: "Pay-as-you-go fallback when the allowance runs out.",
                    icon: NSImage(systemSymbolName: "info.circle", accessibilityDescription: "AI Gateway Credits Fallback")
                )
                submenu.addItem(creditsHint)
            }

            if let lifetime = details.vercelLifetimeSpend {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(
                    text: String(format: "Lifetime spend: $%.2f", lifetime),
                    icon: NSImage(systemSymbolName: "chart.bar", accessibilityDescription: "Lifetime Spend")
                )
                submenu.addItem(item)
            }

        case .globAI:
            return createGlobAIDetailSubmenu(
                usedUSD: details.monthlyCost,
                hardLimitUSD: details.limit,
                remainingUSD: details.limitRemaining,
                updatedAt: details.resetPeriod,
                tokenExpiresAt: details.tokenExpiresAt,
                sessionVerifiedAt: details.sessionVerifiedAt,
                cookieCapturedAt: details.globAICookieCapturedAt,
                errorMessage: nil
            )

        case .openCodeZen:
            if let avg = details.avgCostPerDay {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: String(format: "Avg/Day: $%.2f", avg))
                submenu.addItem(item)
            }
            if let sessions = details.sessions {
                let formatted = NumberFormatter.localizedString(from: NSNumber(value: sessions), number: .decimal)
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "Sessions: \(formatted)")
                submenu.addItem(item)
            }
            if let messages = details.messages {
                let formatted = NumberFormatter.localizedString(from: NSNumber(value: messages), number: .decimal)
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "Messages: \(formatted)")
                submenu.addItem(item)
            }

            if let models = details.modelBreakdown, !models.isEmpty {
                submenu.addItem(NSMenuItem.separator())
                let headerItem = NSMenuItem()
                headerItem.view = createHeaderView(title: "Top Models")
                submenu.addItem(headerItem)

                let sortedModels = models.sorted { $0.value > $1.value }.prefix(5)
                for (model, cost) in sortedModels {
                    let shortName = model.components(separatedBy: "/").last ?? model
                    let item = NSMenuItem()
                    item.view = createDisabledLabelView(text: String(format: "  %@: $%.2f", shortName, cost))
                    submenu.addItem(item)
                }
            }

        case .copilot:
            // === Usage ===
            if let used = details.copilotUsedRequests, let limit = details.copilotLimitRequests, limit > 0 {
                let isUnlimitedPlan = limit == Int.max
                let usageRatio = isUnlimitedPlan ? 0.0 : (Double(used) / Double(max(limit, 1)))
                let normalizedUsageRatio = min(max(usageRatio, 0), 1)
                let filledBlocks = Int(normalizedUsageRatio * 10)
                let emptyBlocks = 10 - filledBlocks
                let progressBar = String(repeating: "═", count: filledBlocks) + String(repeating: "░", count: emptyBlocks)
                let limitText = isUnlimitedPlan ? "Unlimited" : "\(limit)"
                let progressItem = NSMenuItem()
                progressItem.view = createDisabledLabelView(text: "[\(progressBar)] \(used)/\(limitText)")
                submenu.addItem(progressItem)

                let usagePercent = isUnlimitedPlan ? 0.0 : ((Double(used) / Double(limit)) * 100)
                let items = createUsageWindowRow(label: "Monthly", usagePercent: usagePercent, resetDate: details.copilotQuotaResetDateUTC, isMonthly: true)
                items.forEach { submenu.addItem($0) }
            } else {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "Usage data unavailable")
                submenu.addItem(item)
            }

            // === Plan & Quota ===
            submenu.addItem(NSMenuItem.separator())

            if let planType = details.planType {
                // Replicate CopilotUsage.planDisplayName logic since DetailedUsage stores raw plan string
                let planName: String
                switch planType.lowercased() {
                case "individual_pro": planName = "Pro"
                case "individual_free": planName = "Free"
                case "business": planName = "Business"
                case "enterprise": planName = "Enterprise"
                default: planName = planType.replacingOccurrences(of: "_", with: " ").capitalized
                }
                let planItem = NSMenuItem()
                planItem.view = createDisabledLabelView(
                    text: "Plan: \(planName)",
                    icon: NSImage(systemSymbolName: "crown", accessibilityDescription: "Plan")
                )
                submenu.addItem(planItem)
            }

            if let limit = details.copilotLimitRequests {
                let freeItem = NSMenuItem()
                let limitText = (limit == Int.max) ? "Unlimited" : "\(limit)"
                freeItem.view = createDisabledLabelView(text: "Quota Limit: \(limitText)")
                submenu.addItem(freeItem)
            }

            // === Account Info ===
            submenu.addItem(NSMenuItem.separator())

            if let email = details.email {
                let emailItem = NSMenuItem()
                emailItem.view = createDisabledLabelView(
                    text: "Account: \(email)",
                    icon: NSImage(systemSymbolName: "person.circle", accessibilityDescription: "User Account"),
                    multiline: false
                )
                submenu.addItem(emailItem)
            }

            let authSource = details.authSource ?? "Browser Cookies (Chrome/Brave/Arc/Edge)"
            let authItem = NSMenuItem()
            authItem.view = createDisabledLabelView(
                text: "Token From: \(authSource)",
                icon: NSImage(systemSymbolName: "key", accessibilityDescription: "Auth Source"),
                multiline: true
            )
            submenu.addItem(authItem)

            // === Subscription ===
            addSubscriptionItems(to: submenu, provider: .copilot, accountId: subscriptionAccountId)

        case .claude:
            // === Usage Windows ===
            if let fiveHour = details.fiveHourUsage {
                let items = createUsageWindowRow(
                    label: "5h",
                    usagePercent: fiveHour,
                    resetDate: details.fiveHourReset,
                    windowHours: 5
                )
                items.forEach { submenu.addItem($0) }
            }
            if details.fiveHourUsage != nil, details.sevenDayUsage != nil {
                submenu.addItem(NSMenuItem.separator())
            }
            if let sevenDay = details.sevenDayUsage {
                let items = createUsageWindowRow(
                    label: "Weekly",
                    usagePercent: sevenDay,
                    resetDate: details.sevenDayReset,
                    windowHours: 168
                )
                items.forEach { submenu.addItem($0) }
            }

            // === Model Breakdown ===
            let hasModelBreakdown = details.sonnetUsage != nil || details.opusUsage != nil || details.fableUsage != nil
            if hasModelBreakdown {
                submenu.addItem(NSMenuItem.separator())
            }
            if let sonnet = details.sonnetUsage {
                let sonnetReset = details.sonnetReset ?? details.sevenDayReset
                if details.sonnetReset == nil, sonnetReset != nil {
                    debugLog("createDetailSubmenu(claude): Sonnet reset missing, using Weekly reset fallback")
                }
                let items = createUsageWindowRow(
                    label: "Sonnet (Weekly)",
                    usagePercent: sonnet,
                    resetDate: sonnetReset,
                    windowHours: 168
                )
                items.forEach { submenu.addItem($0) }
            }
            if details.sonnetUsage != nil, details.opusUsage != nil {
                submenu.addItem(NSMenuItem.separator())
            }
            if let opus = details.opusUsage {
                let opusReset = details.opusReset ?? details.sevenDayReset
                if details.opusReset == nil, opusReset != nil {
                    debugLog("createDetailSubmenu(claude): Opus reset missing, using Weekly reset fallback")
                }
                let items = createUsageWindowRow(
                    label: "Opus (Weekly)",
                    usagePercent: opus,
                    resetDate: opusReset,
                    windowHours: 168
                )
                items.forEach { submenu.addItem($0) }
            }
            if details.sonnetUsage != nil || details.opusUsage != nil, details.fableUsage != nil {
                submenu.addItem(NSMenuItem.separator())
            }
            if let fable = details.fableUsage {
                let fableReset = details.fableReset ?? details.sevenDayReset
                if details.fableReset == nil, fableReset != nil {
                    debugLog("createDetailSubmenu(claude): Fable reset missing, using Weekly reset fallback")
                }
                let items = createUsageWindowRow(
                    label: "Fable (Weekly)",
                    usagePercent: fable,
                    resetDate: fableReset,
                    windowHours: 168
                )
                items.forEach { submenu.addItem($0) }
            }

            // === Extra Usage ===
            if let extraUsageEnabled = details.extraUsageEnabled {
                if hasModelBreakdown {
                    submenu.addItem(NSMenuItem.separator())
                }
                let statusItem = NSMenuItem()
                statusItem.view = createDisabledLabelView(text: "Extra Usage: \(extraUsageEnabled ? "ON" : "OFF")")
                submenu.addItem(statusItem)

                if extraUsageEnabled,
                   let limitUSD = details.extraUsageMonthlyLimitUSD,
                   limitUSD > 0 {
                    let usedUSD = details.extraUsageUsedUSD ?? 0
                    let percent = details.extraUsageUtilizationPercent ?? ((usedUSD / limitUSD) * 100)

                    let rows = createUsageWindowRow(label: "Extra (Monthly)", usagePercent: percent)
                    rows.forEach { submenu.addItem($0) }
                    debugLog("createDetailSubmenu(claude): rendering Extra Usage limit rows without left indent")

                    let limitItem = NSMenuItem()
                    limitItem.view = createDisabledLabelView(
                        text: String(format: "Limit: $%.2f/m", limitUSD)
                    )
                    submenu.addItem(limitItem)

                    let usedItem = NSMenuItem()
                    usedItem.view = createDisabledLabelView(
                        text: String(format: "Used: $%.2f", usedUSD)
                    )
                    submenu.addItem(usedItem)
                }
            }

            if let email = details.email?.trimmingCharacters(in: .whitespacesAndNewlines),
               !email.isEmpty {
                submenu.addItem(NSMenuItem.separator())
                let emailItem = NSMenuItem()
                emailItem.view = createDisabledLabelView(
                    text: "Email: \(email)",
                    icon: NSImage(systemSymbolName: "person.circle", accessibilityDescription: "User Email")
                )
                submenu.addItem(emailItem)
            }

            // === Subscription (includes separator internally) ===
            addSubscriptionItems(to: submenu, provider: .claude, accountId: subscriptionAccountId)

        case .codex:
            // === Usage Windows ===
            let sparkLabel = {
                guard let rawLabel = details.sparkWindowLabel else { return "Spark" }
                let normalized = rawLabel
                    .replacingOccurrences(of: "_window", with: "", options: .caseInsensitive)
                    .replacingOccurrences(of: "-", with: " ")
                    .replacingOccurrences(of: "_", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !normalized.isEmpty else { return "Spark" }
                if normalized.lowercased() == normalized {
                    return normalized.capitalized
                }
                return normalized
            }()

            var baseUsageRows: [(label: String, usage: Double, resetDate: Date?, windowHours: Int?)] = []
            if let primary = details.dailyUsage {
                let hours = details.codexPrimaryWindowHours ?? 5
                let label = details.codexPrimaryWindowLabel ?? CodexProvider.windowLabel(forHours: hours)
                baseUsageRows.append((label: label, usage: primary, resetDate: details.primaryReset, windowHours: hours))
            }
            if let secondary = details.secondaryUsage {
                let hours = details.codexSecondaryWindowHours ?? 168
                let label = details.codexSecondaryWindowLabel ?? CodexProvider.windowLabel(forHours: hours)
                baseUsageRows.append((label: label, usage: secondary, resetDate: details.secondaryReset, windowHours: hours))
            }

            for (index, row) in baseUsageRows.enumerated() {
                if index > 0 {
                    submenu.addItem(NSMenuItem.separator())
                }
                let items = createUsageWindowRow(
                    label: row.label,
                    usagePercent: row.usage,
                    resetDate: row.resetDate,
                    windowHours: row.windowHours
                )
                items.forEach { submenu.addItem($0) }
            }

            var sparkUsageRows: [(label: String, usage: Double, resetDate: Date?, windowHours: Int?)] = []
            if let sparkPrimary = details.sparkUsage {
                let primaryHours = details.sparkPrimaryWindowHours ?? 5
                let primaryLabel = details.sparkPrimaryWindowLabel ?? CodexProvider.windowLabel(forHours: primaryHours)
                sparkUsageRows.append((label: "\(primaryLabel) (\(sparkLabel))", usage: sparkPrimary, resetDate: details.sparkReset, windowHours: primaryHours))
            }
            if let sparkSecondary = details.sparkSecondaryUsage {
                let secondaryHours = details.sparkSecondaryWindowHours ?? 168
                let secondaryLabel = details.sparkSecondaryWindowLabel ?? CodexProvider.windowLabel(forHours: secondaryHours)
                sparkUsageRows.append((label: "\(secondaryLabel) (\(sparkLabel))", usage: sparkSecondary, resetDate: details.sparkSecondaryReset, windowHours: secondaryHours))
            }
            if !sparkUsageRows.isEmpty, !baseUsageRows.isEmpty {
                submenu.addItem(NSMenuItem.separator())
            }
            for (index, row) in sparkUsageRows.enumerated() {
                if index > 0 {
                    submenu.addItem(NSMenuItem.separator())
                }
                let items = createUsageWindowRow(
                    label: row.label,
                    usagePercent: row.usage,
                    resetDate: row.resetDate,
                    windowHours: row.windowHours
                )
                items.forEach { submenu.addItem($0) }
            }

            // === Credits & Plan ===
            submenu.addItem(NSMenuItem.separator())
            if let plan = details.planType {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "Plan: \(plan)")
                submenu.addItem(item)
            }
            if let credits = details.creditsBalance {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: String(format: "Credits: $%.2f", credits))
                submenu.addItem(item)
            }
            if let serviceDisplayName = codexServiceDisplayName() {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(
                    text: "Service: \(serviceDisplayName)",
                    icon: NSImage(systemSymbolName: "server.rack", accessibilityDescription: "Codex Service")
                )
                submenu.addItem(item)
            } else if let email = details.email ?? codexEmail(for: accountId) {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(
                    text: "Email: \(email)",
                    icon: NSImage(systemSymbolName: "person.circle", accessibilityDescription: "User Email")
                )
                submenu.addItem(item)
            }

            // === Subscription ===
            addSubscriptionItems(to: submenu, provider: .codex, accountId: subscriptionAccountId)

        case .commandCode:
            if let total = details.creditsTotal,
               total > 0,
               let remaining = details.creditsRemaining {
                let usagePercent = max(0, min(((total - remaining) / total) * 100.0, 999.0))
                createUsageWindowRow(
                    label: "Monthly Credits",
                    usagePercent: usagePercent,
                    resetDate: details.primaryReset,
                    isMonthly: true
                ).forEach { submenu.addItem($0) }
            }

            if details.planType != nil || details.creditsTotal != nil || details.creditsRemaining != nil {
                submenu.addItem(NSMenuItem.separator())
            }

            if let plan = details.planType {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(
                    text: "Plan: \(plan)",
                    icon: NSImage(systemSymbolName: "crown", accessibilityDescription: "Plan")
                )
                submenu.addItem(item)
            }

            if let used = details.monthlyCost, let total = details.creditsTotal {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: String(format: "Monthly Used: $%.2f / $%.2f", used, total))
                submenu.addItem(item)
            }

            if let remaining = details.creditsRemaining {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: String(format: "Credits Left: $%.2f", remaining))
                submenu.addItem(item)
            }

            if let purchasedCredits = details.creditsBalance, purchasedCredits > 0 {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: String(format: "Purchased Credits: $%.2f", purchasedCredits))
                submenu.addItem(item)
            }

            addSubscriptionItems(to: submenu, provider: .commandCode, accountId: subscriptionAccountId)

        case .cursor:
            var hasUsageWindow = false
            func addCursorUsageWindow(label: String, usagePercent: Double?, resetDate: Date?) {
                guard let usagePercent else { return }
                if hasUsageWindow { submenu.addItem(NSMenuItem.separator()) }
                createUsageWindowRow(
                    label: label,
                    usagePercent: usagePercent,
                    resetDate: resetDate,
                    isMonthly: true
                ).forEach { submenu.addItem($0) }
                hasUsageWindow = true
            }

            addCursorUsageWindow(label: "Auto", usagePercent: details.cursorAutoUsage, resetDate: details.cursorAutoReset)
            addCursorUsageWindow(label: "API", usagePercent: details.cursorApiUsage, resetDate: details.cursorApiReset)

            if let plan = details.planType {
                if hasUsageWindow { submenu.addItem(NSMenuItem.separator()) }
                let item = NSMenuItem()
                item.view = createDisabledLabelView(
                    text: "Plan: \(plan.replacingOccurrences(of: "_", with: " ").capitalized)",
                    icon: NSImage(systemSymbolName: "crown", accessibilityDescription: "Plan")
                )
                submenu.addItem(item)
            }

            addSubscriptionItems(to: submenu, provider: .cursor, accountId: subscriptionAccountId)

        case .antigravity:
            // modelBreakdown stores remaining% — convert to used% at display layer
            if let models = details.modelBreakdown, !models.isEmpty {
                addGroupedModelUsageSection(
                    to: submenu,
                    modelBreakdown: models,
                    modelResetTimes: details.modelResetTimes,
                    paceWindowHours: 24,
                    debugContext: "createDetailSubmenu(antigravity \(details.email ?? "unknown"))"
                )
            }

            var accountItems: [(sfSymbol: String, text: String)] = []
            if let plan = details.planType {
                accountItems.append((sfSymbol: "crown", text: "Plan: \(plan)"))
            }
            if let email = details.email {
                accountItems.append((sfSymbol: "person.circle", text: "Email: \(email)"))
            }
            if !accountItems.isEmpty {
                createAccountInfoSection(items: accountItems).forEach { submenu.addItem($0) }
            }

            addSubscriptionItems(to: submenu, provider: .antigravity, accountId: subscriptionAccountId)

        case .kimi:
            // === Usage Windows ===
            if let fiveHour = details.fiveHourUsage {
                let items = createUsageWindowRow(
                    label: "5h",
                    usagePercent: fiveHour,
                    resetDate: details.fiveHourReset,
                    windowHours: 5
                )
                items.forEach { submenu.addItem($0) }
            }
            if details.fiveHourUsage != nil, details.sevenDayUsage != nil {
                submenu.addItem(NSMenuItem.separator())
            }
            if let weekly = details.sevenDayUsage {
                let items = createUsageWindowRow(
                    label: "Weekly",
                    usagePercent: weekly,
                    resetDate: details.sevenDayReset,
                    windowHours: 168
                )
                items.forEach { submenu.addItem($0) }
            }

            // === Plan ===
            if let plan = details.planType {
                submenu.addItem(NSMenuItem.separator())
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "Plan: \(plan)")
                submenu.addItem(item)
            }

            // === Subscription ===
            addSubscriptionItems(to: submenu, provider: .kimi, accountId: subscriptionAccountId)

        case .minimaxCodingPlan:
            if let fiveHour = details.fiveHourUsage {
                let items = createUsageWindowRow(
                    label: "5h",
                    usagePercent: fiveHour,
                    resetDate: details.fiveHourReset,
                    windowHours: 5
                )
                items.forEach { submenu.addItem($0) }
            }
            if details.fiveHourUsage != nil, details.sevenDayUsage != nil {
                submenu.addItem(NSMenuItem.separator())
            }
            if let weekly = details.sevenDayUsage {
                let items = createUsageWindowRow(
                    label: "Weekly",
                    usagePercent: weekly,
                    resetDate: details.sevenDayReset,
                    windowHours: 168
                )
                items.forEach { submenu.addItem($0) }
            }

            addSubscriptionItems(to: submenu, provider: .minimaxCodingPlan, accountId: subscriptionAccountId)

        case .openCodeGo:
            if let fiveHour = details.fiveHourUsage {
                let items = createUsageWindowRow(
                    label: "5h",
                    usagePercent: fiveHour,
                    resetDate: details.fiveHourReset,
                    windowHours: 5
                )
                items.forEach { submenu.addItem($0) }
            }
            if details.fiveHourUsage != nil, details.sevenDayUsage != nil {
                submenu.addItem(NSMenuItem.separator())
            }
            if let weekly = details.sevenDayUsage {
                let items = createUsageWindowRow(
                    label: "Weekly",
                    usagePercent: weekly,
                    resetDate: details.sevenDayReset,
                    windowHours: 168
                )
                items.forEach { submenu.addItem($0) }
            }
            if details.sevenDayUsage != nil, details.openCodeGoMonthlyUsage != nil {
                submenu.addItem(NSMenuItem.separator())
            }
            if let monthly = details.openCodeGoMonthlyUsage {
                let items = createUsageWindowRow(
                    label: "Monthly",
                    usagePercent: monthly,
                    resetDate: details.openCodeGoMonthlyReset,
                    isMonthly: true
                )
                items.forEach { submenu.addItem($0) }
            }

            if details.planType != nil || details.openCodeGoModelCount != nil {
                submenu.addItem(NSMenuItem.separator())
            }
            if let plan = details.planType {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "Plan: \(plan)")
                submenu.addItem(item)
            }
            if let modelCount = details.openCodeGoModelCount {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "Models: \(modelCount)")
                submenu.addItem(item)
            }

            addSubscriptionItems(to: submenu, provider: .openCodeGo, accountId: subscriptionAccountId)

        case .grok:
            if let monthly = details.monthlyUsage {
                let items = createUsageWindowRow(
                    label: "Monthly",
                    usagePercent: monthly,
                    resetDate: details.primaryReset,
                    isMonthly: true
                )
                items.forEach { submenu.addItem($0) }
            }

            if details.planType != nil || details.email != nil {
                submenu.addItem(NSMenuItem.separator())
            }
            if let plan = details.planType {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "Plan: \(plan)")
                submenu.addItem(item)
            }
            if let email = details.email {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(
                    text: "Account: \(email)",
                    icon: NSImage(systemSymbolName: "person.circle", accessibilityDescription: "User Account")
                )
                submenu.addItem(item)
            }

            if details.sessions != nil || details.messages != nil || details.modelBreakdown != nil {
                submenu.addItem(NSMenuItem.separator())
                let headerItem = NSMenuItem()
                headerItem.view = createHeaderView(title: "Local Activity (30d)")
                submenu.addItem(headerItem)
            }
            if let sessions = details.sessions {
                let formatted = NumberFormatter.localizedString(from: NSNumber(value: sessions), number: .decimal)
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "Sessions: \(formatted)")
                submenu.addItem(item)
            }
            if let tokens = details.messages {
                let formatted = NumberFormatter.localizedString(from: NSNumber(value: tokens), number: .decimal)
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "Tokens: \(formatted)")
                submenu.addItem(item)
            }
            if let models = details.modelBreakdown, !models.isEmpty {
                let sortedModels = models.sorted {
                    if $0.value != $1.value {
                        return $0.value > $1.value
                    }
                    return $0.key.localizedStandardCompare($1.key) == .orderedAscending
                }.prefix(5)
                for (model, count) in sortedModels {
                    let item = NSMenuItem()
                    item.view = createDisabledLabelView(text: "\(model): \(Int(count)) session(s)")
                    submenu.addItem(item)
                }
            }

            addSubscriptionItems(to: submenu, provider: .grok, accountId: subscriptionAccountId)

        case .zaiCodingPlan:
            // === Token Usage ===
            if let tokenUsage = details.tokenUsagePercent {
                let items = createUsageWindowRow(
                    label: "Tokens (5h)",
                    usagePercent: tokenUsage,
                    resetDate: details.tokenUsageReset,
                    windowHours: 5
                )
                items.forEach { submenu.addItem($0) }
            }
            if let tokenUsed = details.tokenUsageUsed, let tokenTotal = details.tokenUsageTotal {
                let item = createLimitRow(label: "Tokens", used: Double(tokenUsed), total: Double(tokenTotal))
                submenu.addItem(item)
            }

            // === MCP Usage ===
            if let mcpUsage = details.mcpUsagePercent {
                let items = createUsageWindowRow(
                    label: "MCP (Monthly)",
                    usagePercent: mcpUsage,
                    resetDate: details.mcpUsageReset,
                    isMonthly: true
                )
                items.forEach { submenu.addItem($0) }
            }
            if let mcpUsed = details.mcpUsageUsed, let mcpTotal = details.mcpUsageTotal {
                let item = createLimitRow(label: "MCP", used: Double(mcpUsed), total: Double(mcpTotal))
                submenu.addItem(item)
            }

            // === Weekly Usage (CREDIT_LIMIT unit=6, lite tier) ===
            if let weeklyUsage = details.weeklyUsagePercent {
                let items = createUsageWindowRow(
                    label: "Weekly (7d)",
                    usagePercent: weeklyUsage,
                    resetDate: details.weeklyUsageReset,
                    windowHours: 24 * 7,
                    isMonthly: false
                )
                items.forEach { submenu.addItem($0) }
            }
            if let weeklyUsed = details.weeklyUsageUsed, let weeklyTotal = details.weeklyUsageTotal {
                let item = createLimitRow(label: "Weekly", used: Double(weeklyUsed), total: Double(weeklyTotal))
                submenu.addItem(item)
            }

            // === Last 24h stats (provider-specific, keep as-is) ===
            let numberFormatter = NumberFormatter()
            numberFormatter.numberStyle = .decimal
            numberFormatter.maximumFractionDigits = 0

            if details.modelUsageTokens != nil || details.modelUsageCalls != nil {
                submenu.addItem(NSMenuItem.separator())
                let headerItem = NSMenuItem()
                headerItem.view = createHeaderView(title: "Last 24h")
                submenu.addItem(headerItem)
            }

            if let tokens = details.modelUsageTokens {
                let tokensText = numberFormatter.string(from: NSNumber(value: tokens)) ?? "\(tokens)"
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "Tokens Used: \(tokensText)")
                submenu.addItem(item)
            }

            if let calls = details.modelUsageCalls {
                let callsText = numberFormatter.string(from: NSNumber(value: calls)) ?? "\(calls)"
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "Model Calls: \(callsText)")
                submenu.addItem(item)
            }

            if details.toolNetworkSearchCount != nil || details.toolWebReadCount != nil || details.toolZreadCount != nil {
                submenu.addItem(NSMenuItem.separator())
                let headerItem = NSMenuItem()
                headerItem.view = createHeaderView(title: "Tool Usage (24h)")
                submenu.addItem(headerItem)
            }

            if let networkSearch = details.toolNetworkSearchCount {
                let countText = numberFormatter.string(from: NSNumber(value: networkSearch)) ?? "\(networkSearch)"
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "Network Search: \(countText)")
                submenu.addItem(item)
            }

            if let webRead = details.toolWebReadCount {
                let countText = numberFormatter.string(from: NSNumber(value: webRead)) ?? "\(webRead)"
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "Web Read: \(countText)")
                submenu.addItem(item)
            }

            if let zread = details.toolZreadCount {
                let countText = numberFormatter.string(from: NSNumber(value: zread)) ?? "\(zread)"
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "ZRead: \(countText)")
                submenu.addItem(item)
            }

            // === Subscription ===
            addSubscriptionItems(to: submenu, provider: .zaiCodingPlan, accountId: subscriptionAccountId)

        case .nanoGpt:
            if let weeklyUsage = details.sevenDayUsage {
                let rows = createUsageWindowRow(
                    label: "Weekly Input Tokens",
                    usagePercent: weeklyUsage,
                    resetDate: details.sevenDayReset,
                    windowHours: 24 * 7
                )
                rows.forEach { submenu.addItem($0) }
            }

            if details.creditsBalance != nil || details.totalCredits != nil {
                submenu.addItem(NSMenuItem.separator())
            }

            if let usdBalance = details.creditsBalance {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: String(format: "USD Balance: $%.2f", usdBalance))
                submenu.addItem(item)
            }

            if let nanoBalance = details.totalCredits {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: String(format: "NANO Balance: %.8f", nanoBalance))
                submenu.addItem(item)
            }

            addSubscriptionItems(to: submenu, provider: .nanoGpt, accountId: subscriptionAccountId)

        case .chutes:
            if let plan = details.planType {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: "Plan: \(plan)")
                submenu.addItem(item)
            }

            if let daily = details.dailyUsage,
               let limit = details.limit {
                let used = Int(daily)
                let total = Int(limit)
                let percentage = total > 0 ? Int((Double(used) / Double(total)) * 100) : 0

                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: String(format: "Daily Requests: %d / %d (%.0f%% used)", used, total, Double(percentage)))
                submenu.addItem(item)
            }

            let chutesMonthlyValue = resolvedChutesMonthlyValuePresentation(details: details)

            if let usedUSD = chutesMonthlyValue.usedUSD,
               let capUSD = chutesMonthlyValue.capUSD,
               let usedPercent = chutesMonthlyValue.usedPercent {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(
                    text: String(format: "Monthly Value Used: $%.2f / $%.2f (%.0f%% used)", usedUSD, capUSD, usedPercent)
                )
                submenu.addItem(item)
            } else if let capUSD = chutesMonthlyValue.capUSD {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(
                    text: String(format: "Monthly Cap: $%.2f (5× subscription)", capUSD)
                )
                submenu.addItem(item)
            }

            if let credits = details.creditsBalance {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: String(format: "Credits Balance: $%.2f", credits))
                submenu.addItem(item)
            }

            let overageItem = NSMenuItem()
            overageItem.view = createDisabledLabelView(text: "Overage: PAYGO after cap")
            submenu.addItem(overageItem)

            addSubscriptionItems(to: submenu, provider: .chutes, accountId: subscriptionAccountId)

        case .synthetic:
            if let fiveHour = details.fiveHourUsage {
                let rows = createUsageWindowRow(
                    label: "5h",
                    usagePercent: fiveHour,
                    resetDate: details.fiveHourReset,
                    windowHours: 5
                )
                rows.forEach { submenu.addItem($0) }
            }
            if let limit = details.limit, let remaining = details.limitRemaining {
                let item = NSMenuItem()
                item.view = createDisabledLabelView(
                    text: String(format: "Limit: %.1f/%.1f", remaining, limit),
                    icon: NSImage(systemSymbolName: "chart.bar", accessibilityDescription: "Limit")
                )
                submenu.addItem(item)
            }
            submenu.addItem(NSMenuItem.separator())
            addSubscriptionItems(to: submenu, provider: .synthetic, accountId: subscriptionAccountId)
            debugLog("createDetailSubmenu: added subscription items for Synthetic")

        case .kiro:
            if let total = details.creditsTotal, total > 0, let remaining = details.creditsRemaining {
                let used = max(total - remaining, 0)
                let usagePercent = min(max((used / total) * 100.0, 0), 999)
                let rows = createUsageWindowRow(
                    label: "Monthly Credits",
                    usagePercent: usagePercent,
                    resetDate: details.primaryReset,
                    isMonthly: true
                )
                rows.forEach { submenu.addItem($0) }

                let usedItem = NSMenuItem()
                usedItem.view = createDisabledLabelView(
                    text: String(format: "Credits Used: %.2f / %.2f", used, total),
                    icon: NSImage(systemSymbolName: "creditcard", accessibilityDescription: "Credits")
                )
                submenu.addItem(usedItem)

                let remainingItem = NSMenuItem()
                remainingItem.view = createDisabledLabelView(text: String(format: "Credits Left: %.2f", remaining))
                submenu.addItem(remainingItem)
            }

            if let bonusUsage = details.secondaryUsage {
                let rows = createUsageWindowRow(
                    label: "Bonus Credits",
                    usagePercent: bonusUsage,
                    resetDate: details.secondaryReset,
                    isMonthly: false
                )
                rows.forEach { submenu.addItem($0) }
            }

            if let plan = details.planType {
                let planItem = NSMenuItem()
                planItem.view = createDisabledLabelView(
                    text: "Plan: \(plan)",
                    icon: NSImage(systemSymbolName: "crown", accessibilityDescription: "Plan")
                )
                submenu.addItem(planItem)
            }

            submenu.addItem(NSMenuItem.separator())
            addSubscriptionItems(to: submenu, provider: .kiro, accountId: subscriptionAccountId)
            debugLog("createDetailSubmenu: added subscription items for Kiro")

        default:
            break
        }

        if let daily = details.dailyUsage {
            let item = NSMenuItem()
            item.view = createDisabledLabelView(
                text: String(format: "Daily: $%.2f", daily),
                icon: NSImage(systemSymbolName: "calendar", accessibilityDescription: "Daily")
            )
            submenu.addItem(item)
        }

        if let weekly = details.weeklyUsage {
            let item = NSMenuItem()
            item.view = createDisabledLabelView(
                text: String(format: "Weekly: $%.2f", weekly),
                icon: NSImage(systemSymbolName: "calendar", accessibilityDescription: "Weekly")
            )
            submenu.addItem(item)
        }

        if let monthly = details.monthlyUsage, identifier != .grok {
            let item = NSMenuItem()
            item.view = createDisabledLabelView(
                text: String(format: "Monthly: $%.2f", monthly),
                icon: NSImage(systemSymbolName: "calendar", accessibilityDescription: "Monthly")
            )
            submenu.addItem(item)
        }

        if let remaining = details.remainingCredits {
            let item = NSMenuItem()
            item.view = createDisabledLabelView(
                text: String(format: "Credits: $%.2f left", remaining),
                icon: NSImage(systemSymbolName: "creditcard", accessibilityDescription: "Credits")
            )
            submenu.addItem(item)
        }

        if let limit = details.limit, let remaining = details.limitRemaining {
            let item = NSMenuItem()
            item.view = createDisabledLabelView(
                text: String(format: "Limit: $%.2f / $%.2f", remaining, limit),
                icon: NSImage(systemSymbolName: "chart.bar", accessibilityDescription: "Limit")
            )
            submenu.addItem(item)
        }

        if let period = details.resetPeriod {
            let item = NSMenuItem()
            item.view = createDisabledLabelView(
                text: "Resets: \(period)",
                icon: NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: "Reset")
            )
            submenu.addItem(item)
        }

        // Skip generic "Token From:" for providers that already render it in their case block above.
        if let authSource = details.authSource, identifier != .copilot {
            submenu.addItem(NSMenuItem.separator())
            let authItem = NSMenuItem()
            authItem.view = createDisabledLabelView(
                text: "Token From: \(authSource)",
                icon: NSImage(systemSymbolName: "key", accessibilityDescription: "Auth Source"),
                multiline: true
            )
            submenu.addItem(authItem)
        }

        if let authUsageSummary = details.authUsageSummary, !authUsageSummary.isEmpty {
            if details.authSource == nil {
                submenu.addItem(NSMenuItem.separator())
            }
            let usageItem = NSMenuItem()
            usageItem.view = createDisabledLabelView(
                text: "Using in: \(authUsageSummary)",
                icon: NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: "Auth Usage")
            )
            submenu.addItem(usageItem)
        }

        return submenu
    }

    /// Sub-1% usage is real usage, but the shared formatter floors it to "1%"
    /// so small movements stay visible. Budgets use two decimals instead.
    private static func subOnePercentText(_ percent: Double) -> String? {
        guard percent > 0, percent < 1 else { return nil }
        return String(format: "%.2f%%", percent)
    }

    /// Label/value pairs for the DeepSeek balance detail rows, in display
    /// order. Extracted as a pure function so the menu rows are testable
    /// without instantiating StatusBarController.
    static func deepSeekBalanceRows(details: DetailedUsage) -> [(label: String, value: Double)] {
        let rows: [(String, Double?)] = [
            ("Balance", details.creditsBalance),
            ("Topped-up", details.balanceToppedUp),
            ("Granted", details.balanceGranted)
        ]
        return rows.compactMap { label, value -> (label: String, value: Double)? in
            value.map { (label: label, value: $0) }
        }
    }

    static func deepSeekBalanceRows(balanceInfos: [ProviderBalanceInfo]) -> [DeepSeekBalanceDetailRow] {
        let orderedBalances = balanceInfos.sorted { lhs, rhs in
            deepSeekCurrencySortOrder(lhs.currency) < deepSeekCurrencySortOrder(rhs.currency)
        }
        return orderedBalances.flatMap { balance in
            [
                DeepSeekBalanceDetailRow(
                    label: "Balance",
                    currency: balance.currency,
                    currencySymbol: balance.currencySymbol,
                    value: balance.totalBalance
                ),
                DeepSeekBalanceDetailRow(
                    label: "Topped-up",
                    currency: balance.currency,
                    currencySymbol: balance.currencySymbol,
                    value: balance.toppedUpBalance
                ),
                DeepSeekBalanceDetailRow(
                    label: "Granted",
                    currency: balance.currency,
                    currencySymbol: balance.currencySymbol,
                    value: balance.grantedBalance
                )
            ]
        }
    }

    static func compactTokenCount(_ value: Int) -> String {
        let magnitude = Double(value)
        if magnitude >= 1_000_000 {
            return String(format: "%.1fM", magnitude / 1_000_000)
        }
        if magnitude >= 1_000 {
            return String(format: "%.1fK", magnitude / 1_000)
        }
        return "\(value)"
    }

    /// Currencies to show in the main pay-as-you-go row: only funded balances,
    /// falling back to all when everything is zero so the account state is
    /// still visible. Pure/static for testing.
    static func deepSeekMainRowBalances(_ balanceInfos: [ProviderBalanceInfo]) -> [ProviderBalanceInfo] {
        let funded = balanceInfos.filter { $0.totalBalance > 0 }
        return funded.isEmpty ? balanceInfos : funded
    }

    private static func deepSeekCurrencySortOrder(_ currency: String) -> Int {
        switch currency.uppercased() {
        case "CNY": return 0
        case "USD": return 1
        default: return 2
        }
    }

    private func resolvedSubscriptionAccountId(details: DetailedUsage, fallback accountId: String?) -> String? {
        if let email = details.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !email.isEmpty {
            return email
        }

        if let accountId = accountId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !accountId.isEmpty {
            return accountId
        }

        return nil
    }

    private func addHorizontalDivider(to submenu: NSMenu) {
        submenu.addItem(NSMenuItem.separator())
    }

    private func codexEmail(for accountId: String?) -> String? {
        guard let accountId = accountId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !accountId.isEmpty else {
            return nil
        }

        return TokenManager.shared.getOpenAIAccounts().first { account in
            account.accountId == accountId
        }?.email
    }

    private func codexServiceDisplayName() -> String? {
        TokenManager.shared.getCodexEndpointConfiguration().externalServiceDisplayName
    }

    private func resolvedChutesMonthlyValuePresentation(details: DetailedUsage) -> (usedUSD: Double?, capUSD: Double?, usedPercent: Double?) {
        let configuredPlan = SubscriptionSettingsManager.shared.getPlan(for: .chutes)
        let configuredCapUSD = configuredPlan.isSet
            ? configuredPlan.cost * ChutesProvider.monthlyValueMultiplier
            : nil
        let capUSD = configuredCapUSD ?? details.chutesMonthlyValueCapUSD
        let usedUSD = details.chutesMonthlyValueUsedUSD

        let usedPercent: Double?
        if let usedUSD, let capUSD, capUSD > 0 {
            usedPercent = min(max((usedUSD / capUSD) * 100.0, 0), 999)
        } else {
            usedPercent = details.chutesMonthlyValueUsedPercent
        }

        return (usedUSD, capUSD, usedPercent)
    }

    private func addGroupedModelUsageSection(
        to submenu: NSMenu,
        modelBreakdown: [String: Double],
        modelResetTimes: [String: Date]?,
        paceWindowHours: Int,
        debugContext: String
    ) {
        let groupedUsageWindows = ModelUsageGrouper.groupedUsageWindows(
            modelBreakdown: modelBreakdown,
            modelResetTimes: modelResetTimes
        )

        debugLog(
            "\(debugContext): grouped \(modelBreakdown.count) model bucket(s) into \(groupedUsageWindows.count) group(s)"
        )

        let didGroup = groupedUsageWindows.count < modelBreakdown.count
        let dividerCount = didGroup ? max(0, groupedUsageWindows.count - 1) : 0
        debugLog("\(debugContext): adding \(dividerCount) divider(s) between model groups")

        let shouldAddWindowInfoDivider = groupedUsageWindows.count == 1
            && (groupedUsageWindows.first?.models.count ?? 0) > 1
            && groupedUsageWindows.first?.resetDate != nil
        if shouldAddWindowInfoDivider {
            debugLog("\(debugContext): adding divider between model list and pace/reset info")
        }

        // Keep one model per row to avoid long wrapped labels while still sharing reset/pace
        // for groups that have the same usage and quota reset window.
        for (groupIndex, grouped) in groupedUsageWindows.enumerated() {
            for model in grouped.models {
                let usageItem = NSMenuItem()
                usageItem.view = createDisabledLabelView(
                    text: String(format: "%@: %.0f%% used", model, grouped.usedPercent)
                )
                submenu.addItem(usageItem)
            }

            if let resetDate = grouped.resetDate {
                if groupIndex == 0, shouldAddWindowInfoDivider {
                    addHorizontalDivider(to: submenu)
                }

                let paceInfo = calculatePace(usage: grouped.usedPercent, resetTime: resetDate, windowHours: paceWindowHours)
                let paceItem = NSMenuItem()
                paceItem.view = createPaceView(paceInfo: paceInfo)
                submenu.addItem(paceItem)

                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd HH:mm zzz"
                formatter.timeZone = TimeZone.current

                let resetItem = NSMenuItem()
                resetItem.view = createDisabledLabelView(
                    text: "Resets: \(formatter.string(from: resetDate))",
                    indent: 0,
                    textColor: .secondaryLabelColor
                )
                submenu.addItem(resetItem)
                debugLog("\(debugContext): reset row tone aligned with pace text")
                debugLog("\(debugContext): group \(groupIndex) order applied -> pace row above reset row")
            }

            if groupIndex < groupedUsageWindows.count - 1 {
                addHorizontalDivider(to: submenu)
            }
        }
    }

    func addSubscriptionItems(to submenu: NSMenu, provider: ProviderIdentifier, accountId: String? = nil) {
        let subscriptionKey = SubscriptionSettingsManager.shared.subscriptionKey(for: provider, accountId: accountId)
        let currentPlan = SubscriptionSettingsManager.shared.getPlan(forKey: subscriptionKey)
        let presets = ProviderSubscriptionPresets.presets(for: provider)
        let subscriptionScope = subscriptionKey.hasSuffix(".\(SubscriptionSettingsManager.defaultAccountId)") ? "default" : "account"
        debugLog("addSubscriptionItems: provider=\(provider.rawValue), subscriptionScope=\(subscriptionScope)")

        submenu.addItem(NSMenuItem.separator())

        let headerItem = NSMenuItem()
        headerItem.view = createHeaderView(title: "Subscription")
        submenu.addItem(headerItem)

        let noneItem = NSMenuItem(title: "None ($0)", action: #selector(subscriptionPlanSelected(_:)), keyEquivalent: "")
        noneItem.target = self
        noneItem.representedObject = SubscriptionMenuAction(subscriptionKey: subscriptionKey, plan: .none)
        noneItem.state = (currentPlan == .none) ? .on : .off
        submenu.addItem(noneItem)

        for preset in presets {
            let item = NSMenuItem(
                title: "\(preset.name) ($\(Int(preset.cost))/m)",
                action: #selector(subscriptionPlanSelected(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = SubscriptionMenuAction(subscriptionKey: subscriptionKey, plan: .preset(preset.name, preset.cost))
            if case .preset(_, let currentCost) = currentPlan, currentCost == preset.cost {
                item.state = .on
            }
            submenu.addItem(item)
        }

        let customItem = NSMenuItem(title: "Set custom...", action: #selector(customSubscriptionSelected(_:)), keyEquivalent: "")
        customItem.target = self
        customItem.representedObject = subscriptionKey
        if case .custom(let amount) = currentPlan {
            customItem.state = .on
            customItem.title = "Set custom ($\(Int(amount))/m)"
        }
        submenu.addItem(customItem)
    }

    func createCopilotHistorySubmenu() -> NSMenu {
        debugLog("createCopilotHistorySubmenu: started")
        let submenu = NSMenu()
        debugLog("createCopilotHistorySubmenu: calling getHistoryUIState")
        let state = getHistoryUIState()
        debugLog("createCopilotHistorySubmenu: getHistoryUIState completed")

        if state.hasNoData {
            debugLog("createCopilotHistorySubmenu: hasNoData=true, returning early")
            let item = NSMenuItem()
            item.view = createDisabledLabelView(
                text: "No data",
                icon: NSImage(systemSymbolName: "tray", accessibilityDescription: "No data")
            )
            submenu.addItem(item)
            return submenu
        }
        debugLog("createCopilotHistorySubmenu: hasNoData=false, continuing")

        if state.isStale {
            debugLog("createCopilotHistorySubmenu: data is stale")
            let staleItem = NSMenuItem()
            staleItem.view = createDisabledLabelView(
                text: "Data is stale",
                icon: NSImage(systemSymbolName: "clock.badge.exclamationmark", accessibilityDescription: "Data is stale")
            )
            submenu.addItem(staleItem)
            debugLog("createCopilotHistorySubmenu: stale item added")
        }

        if let history = state.history {
            debugLog("createCopilotHistorySubmenu: history exists, processing \(history.recentDays.count) days")
            let dateFormatter = DateFormatter()
            dateFormatter.dateFormat = "MMM d"
            dateFormatter.timeZone = TimeZone(identifier: "UTC")

            var utcCalendar = Calendar(identifier: .gregorian)
            utcCalendar.timeZone = TimeZone(identifier: "UTC")!
            let today = utcCalendar.startOfDay(for: Date())

            let numberFormatter = NumberFormatter()
            numberFormatter.numberStyle = .decimal
            numberFormatter.maximumFractionDigits = 0

            for day in history.recentDays {
                let dayStart = utcCalendar.startOfDay(for: day.date)
                let isToday = dayStart == today
                let dateStr = dateFormatter.string(from: day.date)
                let billedAmount = day.billedAmount
                let overageReq = Int(day.billedRequests)
                let label: String
                if isToday {
                    label = String(format: "%@ (Today): %d overage ($%.2f)", dateStr, overageReq, billedAmount)
                } else {
                    label = String(format: "%@: %d overage ($%.2f)", dateStr, overageReq, billedAmount)
                }

                let item = NSMenuItem()
                item.view = createDisabledLabelView(text: label, monospaced: true)
                submenu.addItem(item)
            }
            debugLog("createCopilotHistorySubmenu: all history items added")
        } else {
            debugLog("createCopilotHistorySubmenu: no history")
        }

         debugLog("createCopilotHistorySubmenu: completed successfully")
         return submenu
    }

    enum PaceStatus {
        case usedUp
        case onTrack
        case slightlyFast
        case tooFast

        var color: NSColor {
            switch self {
            case .usedUp: return .systemRed
            case .onTrack: return .systemGreen
            case .slightlyFast: return .systemOrange
            case .tooFast: return .systemRed
            }
        }
    }

    struct PaceInfo {
        let elapsedRatio: Double
        let usageRatio: Double
        let predictedFinalUsage: Double
        let remainingSeconds: TimeInterval
        let isExhausted: Bool
        let elapsedSeconds: TimeInterval
        let totalSeconds: TimeInterval

        var status: PaceStatus {
            if isExhausted {
                return .usedUp
            }
            if usageRatio <= elapsedRatio {
                return .onTrack
            } else if predictedFinalUsage <= 130 {
                return .slightlyFast
            } else {
                return .tooFast
            }
        }

        private var paceUnitSuffix: String {
            // 5d+ => per day, otherwise per hour.
            if totalSeconds >= (5.0 * 24.0 * 3600.0) {
                return "d"
            }
            return "h"
        }

        var paceRateText: String {
            guard totalSeconds > 0 else { return "Unavailable" }

            let unitSeconds: Double = paceUnitSuffix == "d" ? 86400.0 : 3600.0
            let totalUnits = totalSeconds / unitSeconds
            guard totalUnits > 0 else { return "Unavailable" }

            let elapsedUnitsRaw = elapsedSeconds / unitSeconds
            let minElapsedUnits = max(0.0001, totalUnits * 0.01)
            let elapsedUnits = max(elapsedUnitsRaw, minElapsedUnits)

            let usagePercent = usageRatio * 100.0
            let pacePercentPerUnit = usagePercent / elapsedUnits
            guard pacePercentPerUnit.isFinite else { return "Unavailable" }

            let clamped = min(999.9, max(0.0, pacePercentPerUnit))
            return String(format: "%.1f%%/%@", clamped, paceUnitSuffix)
        }

        var predictText: String {
            return String(format: "%.0f%%", predictedFinalUsage)
        }
    }

    private func formatRemainingTime(seconds: TimeInterval) -> String {
        let totalSeconds = max(0, Int(seconds))
        let totalMinutes = totalSeconds / 60
        let totalHours = totalMinutes / 60
        let days = totalHours / 24
        let hours = totalHours % 24
        let minutes = totalMinutes % 60

        if days > 0 {
            return "\(days)d \(hours)h left"
        }
        if totalHours > 0 {
            return "\(totalHours)h left"
        }
        if totalMinutes == 0 {
            return "less than 1m left"
        }
        return "\(minutes)m left"
    }

    func calculatePace(usage: Double, resetTime: Date, windowHours: Int) -> PaceInfo {
        let windowSeconds = Double(windowHours) * 3600.0
        let now = Date()
        let remainingSeconds = resetTime.timeIntervalSince(now)
        let rawElapsedSeconds = windowSeconds - remainingSeconds
        let boundedElapsedSeconds = max(0, min(windowSeconds, rawElapsedSeconds))

        // Rolling windows (especially weekly) can show extreme spikes right after usage starts.
        // Use a stability floor so Speed/Predict are less noisy in very early phases.
        let minElapsedRatioForForecast: Double
        if windowHours >= 168 {
            minElapsedRatioForForecast = 0.5
        } else if windowHours >= 24 {
            minElapsedRatioForForecast = 0.25
        } else {
            minElapsedRatioForForecast = 0.05
        }

        let minElapsedSeconds = windowSeconds * minElapsedRatioForForecast
        let elapsedSeconds = max(boundedElapsedSeconds, minElapsedSeconds)
        let elapsedRatio = max(0, min(1, elapsedSeconds / windowSeconds))
        let usageRatio = usage / 100.0
        let isExhausted = usage >= 100 && remainingSeconds > 0

        let predictedFinalUsage: Double
        if elapsedRatio > 0.01 {
            predictedFinalUsage = min(999, (usageRatio / elapsedRatio) * 100.0)
        } else {
            predictedFinalUsage = usage
        }

        return PaceInfo(
            elapsedRatio: elapsedRatio,
            usageRatio: usageRatio,
            predictedFinalUsage: predictedFinalUsage,
            remainingSeconds: remainingSeconds,
            isExhausted: isExhausted,
            elapsedSeconds: elapsedSeconds,
            totalSeconds: windowSeconds
        )
    }

    func calculateMonthlyPace(usagePercent: Double, resetDate: Date) -> PaceInfo {
        let now = Date()
        var calendar = Calendar(identifier: .gregorian)
        if let utc = TimeZone(identifier: "UTC") {
            calendar.timeZone = utc
        }

        let remainingSeconds = resetDate.timeIntervalSince(now)
        let isExhausted = usagePercent >= 100 && remainingSeconds > 0

        guard let billingStart = calendar.date(byAdding: DateComponents(month: -1), to: resetDate) else {
            return PaceInfo(
                elapsedRatio: 0,
                usageRatio: usagePercent / 100.0,
                predictedFinalUsage: usagePercent,
                remainingSeconds: remainingSeconds,
                isExhausted: isExhausted,
                elapsedSeconds: 0,
                totalSeconds: 0
            )
        }

        let totalSeconds = max(0, resetDate.timeIntervalSince(billingStart))
        let elapsedSeconds = max(0, min(totalSeconds, now.timeIntervalSince(billingStart)))

        guard totalSeconds > 0 else {
            return PaceInfo(
                elapsedRatio: 0,
                usageRatio: usagePercent / 100.0,
                predictedFinalUsage: usagePercent,
                remainingSeconds: remainingSeconds,
                isExhausted: isExhausted,
                elapsedSeconds: elapsedSeconds,
                totalSeconds: totalSeconds
            )
        }

        let elapsedRatio = max(0, min(1, elapsedSeconds / totalSeconds))
        let usageRatio = usagePercent / 100.0

        let predictedFinalUsage: Double
        if elapsedRatio > 0.01 {
            predictedFinalUsage = min(999, (usageRatio / elapsedRatio) * 100.0)
        } else {
            predictedFinalUsage = usagePercent
        }

        return PaceInfo(
            elapsedRatio: elapsedRatio,
            usageRatio: usageRatio,
            predictedFinalUsage: predictedFinalUsage,
            remainingSeconds: remainingSeconds,
            isExhausted: isExhausted,
            elapsedSeconds: elapsedSeconds,
            totalSeconds: totalSeconds
        )
    }

    func createPaceView(paceInfo: PaceInfo) -> NSView {
        let menuWidth: CGFloat = MenuDesignToken.Dimension.menuWidth
        let itemHeight: CGFloat = MenuDesignToken.Dimension.itemHeight
        let leadingOffset: CGFloat = MenuDesignToken.Spacing.leadingOffset
        let trailingMargin: CGFloat = MenuDesignToken.Spacing.trailingMargin
        let statusDotSize: CGFloat = MenuDesignToken.Dimension.statusDotSize
        let fontSize: CGFloat = MenuDesignToken.Dimension.fontSize

        let view = NSView(frame: NSRect(x: 0, y: 0, width: menuWidth, height: itemHeight))

        let paceText = paceInfo.paceRateText
        debugLog("createPaceView: pace label computed: \(paceText)")
        let leftTextField = NSTextField(labelWithString: "Speed: \(paceText)")
        leftTextField.font = NSFont.systemFont(ofSize: fontSize)
        leftTextField.textColor = .secondaryLabelColor
        leftTextField.lineBreakMode = .byTruncatingTail
        leftTextField.maximumNumberOfLines = 1
        leftTextField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if paceInfo.isExhausted {
            leftTextField.stringValue = ""
            leftTextField.isHidden = true
            debugLog("createPaceView: hiding pace label for exhausted usage")
        }
        leftTextField.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(leftTextField)
        NSLayoutConstraint.activate([
            leftTextField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: leadingOffset),
            leftTextField.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])

        let hasTooFast = paceInfo.status == .tooFast
        var rightEdge = menuWidth - trailingMargin
        let emphasisColor = paceInfo.status.color

        if hasTooFast {
            let rabbitView = createRunningRabbitView()
            rabbitView.frame = NSRect(x: rightEdge - 14, y: 3, width: 14, height: 16)
            view.addSubview(rabbitView)
            rightEdge -= 18
        }

        let dotY: CGFloat = (itemHeight - statusDotSize) / 2
        let dotImageView = NSImageView(frame: NSRect(x: rightEdge - statusDotSize, y: dotY, width: statusDotSize, height: statusDotSize))
        if let dotImage = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Status") {
            let config = NSImage.SymbolConfiguration(pointSize: statusDotSize, weight: .regular)
            dotImageView.image = dotImage.withSymbolConfiguration(config)
            dotImageView.contentTintColor = emphasisColor
        }
        view.addSubview(dotImageView)
        let dotSpacing = MenuDesignToken.Spacing.trailingMargin - MenuDesignToken.Dimension.statusDotSize
        rightEdge -= (statusDotSize + dotSpacing)

        let rightTextField = NSTextField(labelWithString: "")
        let rightAttributedString = NSMutableAttributedString()
        let exhaustedStatusTextField = NSTextField(labelWithString: "")
        if paceInfo.isExhausted {
            let waitText = formatRemainingTime(seconds: paceInfo.remainingSeconds)
            debugLog("createPaceView: usage exhausted, showing wait message \(waitText)")
            let exhaustedStatusAttributedString = NSMutableAttributedString()
            exhaustedStatusAttributedString.append(NSAttributedString(
                string: "Status: ",
                attributes: [.font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: NSColor.secondaryLabelColor]
            ))
            exhaustedStatusAttributedString.append(NSAttributedString(
                string: "Used Up",
                attributes: [.font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: emphasisColor]
            ))
            exhaustedStatusTextField.attributedStringValue = exhaustedStatusAttributedString
            exhaustedStatusTextField.isBezeled = false
            exhaustedStatusTextField.isEditable = false
            exhaustedStatusTextField.isSelectable = false
            exhaustedStatusTextField.drawsBackground = false
            exhaustedStatusTextField.lineBreakMode = .byTruncatingTail
            exhaustedStatusTextField.maximumNumberOfLines = 1
            exhaustedStatusTextField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            exhaustedStatusTextField.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(exhaustedStatusTextField)

            rightAttributedString.append(NSAttributedString(
                string: "Wait ",
                attributes: [.font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: NSColor.secondaryLabelColor]
            ))
            rightAttributedString.append(NSAttributedString(
                string: waitText,
                attributes: [.font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: emphasisColor]
            ))
            rightTextField.isHidden = false
        } else {
            debugLog("createPaceView: predict label computed: \(paceInfo.predictText)")
            let isPredictWarning = paceInfo.status == .slightlyFast || paceInfo.status == .tooFast
            let predictValueColor: NSColor = isPredictWarning ? emphasisColor : .secondaryLabelColor
            debugLog("createPaceView: predict color mode = \(isPredictWarning ? "warning" : "default"), status = \(paceInfo.status)")
            rightAttributedString.append(NSAttributedString(
                string: "Predict: ",
                attributes: [.font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: NSColor.secondaryLabelColor]
            ))
            rightAttributedString.append(NSAttributedString(
                string: paceInfo.predictText,
                attributes: [.font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: predictValueColor]
            ))
            rightTextField.isHidden = false
        }
        rightTextField.attributedStringValue = rightAttributedString
        rightTextField.isBezeled = false
        rightTextField.isEditable = false
        rightTextField.isSelectable = false
        rightTextField.drawsBackground = false
        rightTextField.lineBreakMode = .byTruncatingTail
        rightTextField.maximumNumberOfLines = 1
        rightTextField.setContentCompressionResistancePriority(.required, for: .horizontal)
        rightTextField.setContentHuggingPriority(.required, for: .horizontal)
        rightTextField.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(rightTextField)
        if paceInfo.isExhausted {
            rightTextField.alignment = .right
            NSLayoutConstraint.activate([
                exhaustedStatusTextField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: leadingOffset),
                exhaustedStatusTextField.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                exhaustedStatusTextField.trailingAnchor.constraint(lessThanOrEqualTo: rightTextField.leadingAnchor, constant: -dotSpacing),
                rightTextField.trailingAnchor.constraint(equalTo: view.leadingAnchor, constant: rightEdge),
                rightTextField.centerYAnchor.constraint(equalTo: view.centerYAnchor)
            ])
            debugLog("createPaceView: exhausted row split layout (status left, wait right)")
        } else {
            rightTextField.alignment = .right
            NSLayoutConstraint.activate([
                rightTextField.trailingAnchor.constraint(equalTo: view.leadingAnchor, constant: rightEdge),
                rightTextField.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                leftTextField.trailingAnchor.constraint(lessThanOrEqualTo: rightTextField.leadingAnchor, constant: -dotSpacing)
            ])
        }

        return view
    }

    // MARK: - Vercel Token Pass Pace Rows

    static func vercelPaceText(_ pace: VercelTokenPassPace) -> String {
        String(format: "Pace: $%.2f/day", pace.burnRatePerDay)
    }

    static func vercelPredictText(_ pace: VercelTokenPassPace, granted: Double) -> String {
        if pace.predictedPercentOfGrant > 100 {
            let overagePercent = max(0, pace.predictedPercentOfGrant - 100)
            return String(format: "~$%.2f of $%.2f (+%.0f%% overage)", pace.predictedUsage, granted, overagePercent)
        }
        return String(format: "~$%.2f of $%.2f (%.0f%%)", pace.predictedUsage, granted, pace.predictedPercentOfGrant)
    }

    static func vercelRunsOutText(days: Double) -> String {
        String(format: "Runs out: ~%.1f days", days)
    }

    /// One-row burn-rate summary: "Pace: $X.XX/day" on the left and the
    /// projected share of the grant on the right. The predict value uses the
    /// warning color only when the projection exceeds the grant (slightlyFast
    /// up to 130%, tooFast above), matching the other providers' pace rows.
    private func createVercelPaceView(pace: VercelTokenPassPace, granted: Double) -> NSView {
        let menuWidth: CGFloat = MenuDesignToken.Dimension.menuWidth
        let itemHeight: CGFloat = MenuDesignToken.Dimension.itemHeight
        let leadingOffset: CGFloat = MenuDesignToken.Spacing.leadingOffset
        let trailingMargin: CGFloat = MenuDesignToken.Spacing.trailingMargin
        let minimumGap: CGFloat = MenuDesignToken.Spacing.submenuIndent
        let fontSize: CGFloat = MenuDesignToken.Dimension.fontSize

        let view = NSView(frame: NSRect(x: 0, y: 0, width: menuWidth, height: itemHeight))

        let leftTextField = NSTextField(labelWithString: Self.vercelPaceText(pace))
        leftTextField.font = NSFont.systemFont(ofSize: fontSize)
        leftTextField.textColor = .secondaryLabelColor
        leftTextField.lineBreakMode = .byTruncatingTail
        leftTextField.maximumNumberOfLines = 1
        leftTextField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        leftTextField.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(leftTextField)

        let rightTextField = NSTextField(labelWithString: "")
        let rightAttributedString = NSMutableAttributedString()
        rightAttributedString.append(NSAttributedString(
            string: "Predict: ",
            attributes: [.font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: NSColor.secondaryLabelColor]
        ))
        let predictValueColor: NSColor
        if pace.predictedPercentOfGrant > 130 {
            predictValueColor = PaceStatus.tooFast.color
        } else if pace.predictedPercentOfGrant > 100 {
            predictValueColor = PaceStatus.slightlyFast.color
        } else {
            predictValueColor = .secondaryLabelColor
        }
        rightAttributedString.append(NSAttributedString(
            string: Self.vercelPredictText(pace, granted: granted),
            attributes: [.font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: predictValueColor]
        ))
        rightTextField.attributedStringValue = rightAttributedString
        rightTextField.isBezeled = false
        rightTextField.isEditable = false
        rightTextField.isSelectable = false
        rightTextField.drawsBackground = false
        rightTextField.alignment = .right
        rightTextField.lineBreakMode = .byTruncatingTail
        rightTextField.maximumNumberOfLines = 1
        rightTextField.setContentCompressionResistancePriority(.required, for: .horizontal)
        rightTextField.setContentHuggingPriority(.required, for: .horizontal)
        rightTextField.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(rightTextField)

        NSLayoutConstraint.activate([
            leftTextField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: leadingOffset),
            leftTextField.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            rightTextField.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -trailingMargin),
            rightTextField.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            leftTextField.trailingAnchor.constraint(lessThanOrEqualTo: rightTextField.leadingAnchor, constant: -minimumGap)
        ])

        return view
    }

    func createRunningRabbitView() -> NSView {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 30, height: 16))
        view.wantsLayer = true

        let rabbitLabel = NSTextField(labelWithString: "🐰")
        rabbitLabel.font = NSFont.systemFont(ofSize: 11)
        rabbitLabel.frame = NSRect(x: 0, y: 0, width: 20, height: 16)
        rabbitLabel.wantsLayer = true
        view.addSubview(rabbitLabel)

        let bounceAnimation = CAKeyframeAnimation(keyPath: "position.y")
        bounceAnimation.values = [0, -3, 0, -2, 0]
        bounceAnimation.keyTimes = [0, 0.25, 0.5, 0.75, 1.0]
        bounceAnimation.duration = 0.4
        bounceAnimation.repeatCount = .infinity
        bounceAnimation.isAdditive = true

        let hopAnimation = CAKeyframeAnimation(keyPath: "position.x")
        hopAnimation.values = [0, 3, 0]
        hopAnimation.keyTimes = [0, 0.5, 1.0]
        hopAnimation.duration = 0.4
        hopAnimation.repeatCount = .infinity
        hopAnimation.isAdditive = true

        rabbitLabel.layer?.add(bounceAnimation, forKey: "bounce")
        rabbitLabel.layer?.add(hopAnimation, forKey: "hop")

        return view
    }

    private func usageColorForSummary(usagePercent: Double, paceInfo: PaceInfo?) -> NSColor {
        if let paceInfo {
            return paceInfo.status.color
        }
        if usagePercent >= 100 {
            return .systemRed
        }
        if usagePercent >= 80 {
            return .systemOrange
        }
        return .systemGreen
    }

    func createUsageSummaryView(
        label: String,
        usagePercent: Double,
        valueColor: NSColor,
        percentText: String? = nil
    ) -> NSView {
        let menuWidth: CGFloat = MenuDesignToken.Dimension.menuWidth
        let itemHeight: CGFloat = MenuDesignToken.Dimension.itemHeight
        let leadingOffset: CGFloat = MenuDesignToken.Spacing.leadingOffset
        let trailingMargin: CGFloat = MenuDesignToken.Spacing.trailingMargin
        let minimumGap: CGFloat = MenuDesignToken.Spacing.submenuIndent
        let headerFontSize: CGFloat = 11

        let view = NSView(frame: NSRect(x: 0, y: 0, width: menuWidth, height: itemHeight))

        let leftTextField = NSTextField(labelWithString: label)
        leftTextField.font = NSFont.systemFont(ofSize: headerFontSize, weight: .bold)
        leftTextField.textColor = .secondaryLabelColor
        leftTextField.lineBreakMode = .byTruncatingTail
        leftTextField.maximumNumberOfLines = 1
        leftTextField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        leftTextField.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(leftTextField)

        let rightTextField = NSTextField(labelWithString: "")
        let rightAttributedString = NSMutableAttributedString()
        rightAttributedString.append(NSAttributedString(
            string: "Used: ",
            attributes: [.font: NSFont.boldSystemFont(ofSize: headerFontSize), .foregroundColor: NSColor.disabledControlTextColor]
        ))
        rightAttributedString.append(NSAttributedString(
            string: percentText ?? UsagePercentDisplayFormatter.string(from: usagePercent),
            attributes: [.font: NSFont.boldSystemFont(ofSize: headerFontSize), .foregroundColor: valueColor]
        ))
        rightTextField.attributedStringValue = rightAttributedString
        rightTextField.alignment = .right
        rightTextField.lineBreakMode = .byTruncatingTail
        rightTextField.maximumNumberOfLines = 1
        rightTextField.setContentCompressionResistancePriority(.required, for: .horizontal)
        rightTextField.setContentHuggingPriority(.required, for: .horizontal)
        rightTextField.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(rightTextField)

        NSLayoutConstraint.activate([
            leftTextField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: leadingOffset),
            leftTextField.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            rightTextField.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -trailingMargin),
            rightTextField.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            leftTextField.trailingAnchor.constraint(lessThanOrEqualTo: rightTextField.leadingAnchor, constant: -minimumGap)
        ])

        debugLog("createUsageSummaryView: \(label) -> Used \(Int(usagePercent.rounded()))%")
        return view
    }

    // MARK: - Shared UI Helpers for Unified Provider Menus

    /// Creates unified usage window display with optional pace indicator and reset time.
    /// Returns array of NSMenuItems: [usage row, pace row (optional), reset row (optional)]
    func createUsageWindowRow(
        label: String,
        usagePercent: Double,
        resetDate: Date? = nil,
        windowHours: Int? = nil,
        isMonthly: Bool = false,
        percentText: String? = nil
    ) -> [NSMenuItem] {
        var items: [NSMenuItem] = []

        let paceInfoForColor: PaceInfo?
        if let resetDate = resetDate {
            if isMonthly {
                paceInfoForColor = calculateMonthlyPace(usagePercent: usagePercent, resetDate: resetDate)
            } else if let windowHours = windowHours {
                paceInfoForColor = calculatePace(usage: usagePercent, resetTime: resetDate, windowHours: windowHours)
            } else {
                paceInfoForColor = nil
            }
        } else {
            paceInfoForColor = nil
        }

        let usageColor = usageColorForSummary(usagePercent: usagePercent, paceInfo: paceInfoForColor)
        debugLog("createUsageWindowRow: usage row \(label) = \(usagePercent)%")

        let usageItem = NSMenuItem()
        usageItem.view = createUsageSummaryView(
            label: label,
            usagePercent: usagePercent,
            valueColor: usageColor,
            percentText: percentText
        )
        items.append(usageItem)

        guard let resetDate = resetDate else {
            return items
        }

        guard let paceInfo = paceInfoForColor else {
            return items
        }

        let paceItem = NSMenuItem()
        paceItem.view = createPaceView(paceInfo: paceInfo)
        items.append(paceItem)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm zzz"
        formatter.timeZone = TimeZone.current
        let resetItem = NSMenuItem()
        resetItem.view = createDisabledLabelView(
            text: "Resets: \(formatter.string(from: resetDate))",
            indent: 0,
            textColor: .secondaryLabelColor
        )
        items.append(resetItem)
        debugLog("createUsageWindowRow: reset row tone aligned with pace text for \(label)")
        debugLog("createUsageWindowRow: order applied for \(label) -> usage, pace, reset")

        return items
    }

    /// Creates a "used/total" display row with optional unit prefix.
    /// Example: "Tokens: 12,345 / 100,000", "Credits: $3.50 / $10.00"
    func createLimitRow(label: String, used: Double, total: Double, unitPrefix: String = "") -> NSMenuItem {
        let numberFormatter = NumberFormatter()
        numberFormatter.numberStyle = .decimal
        numberFormatter.maximumFractionDigits = 0

        let formattedUsed = numberFormatter.string(from: NSNumber(value: used)) ?? "\(Int(used))"
        let formattedTotal = numberFormatter.string(from: NSNumber(value: total)) ?? "\(Int(total))"

        let item = NSMenuItem()
        item.view = createDisabledLabelView(
            text: "\(label): \(unitPrefix)\(formattedUsed) / \(unitPrefix)\(formattedTotal)"
        )
        return item
    }

    /// Creates unified account info section with SF Symbol icons.
    /// Returns [separator, item1, item2, ...]. Enables multiline for "Token From:" items.
    func createAccountInfoSection(items: [(sfSymbol: String, text: String)]) -> [NSMenuItem] {
        var menuItems: [NSMenuItem] = []
        menuItems.append(NSMenuItem.separator())

        for item in items {
            let menuItem = NSMenuItem()
            let needsMultiline = item.text.hasPrefix("Token From:")
            menuItem.view = createDisabledLabelView(
                text: item.text,
                icon: NSImage(systemSymbolName: item.sfSymbol, accessibilityDescription: nil),
                multiline: needsMultiline
            )
            menuItems.append(menuItem)
        }

        return menuItems
    }

}
