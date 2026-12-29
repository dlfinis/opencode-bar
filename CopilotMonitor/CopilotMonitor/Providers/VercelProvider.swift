import Foundation
import SQLite3
import os.log

private let logger = Logger(subsystem: "com.opencodeproviders", category: "VercelProvider")

/// One point-in-time Token Pass reading used for local burn-rate pacing.
struct VercelTokenPassSample: Codable, Equatable {
    let date: Date
    let remaining: Double
    let granted: Double
    let resetsAt: Date
}

/// Locally derived pace metrics for the Token Pass monthly allowance.
struct VercelTokenPassPace: Equatable {
    let burnRatePerDay: Double
    let usedSoFar: Double
    let predictedUsage: Double
    let predictedPercentOfGrant: Double
    let daysToExhaustion: Double?
}

/// Persists Token Pass samples and derives burn-rate pacing locally.
///
/// The credits endpoint is point-in-time, so pacing comes from samples recorded
/// on each successful fetch. Samples are scoped to the billing period identified
/// by `resets_at`: a new period discards the old samples so pace never mixes
/// periods.
final class VercelTokenPassCalibration {
    static let shared = VercelTokenPassCalibration()

    static let maximumSampleCount = 200
    static let minimumRecordSpacing: TimeInterval = 15 * 60
    static let minimumPaceSpan: TimeInterval = 2 * 60 * 60

    private static let samplesKey = "vercel_token_pass_v1.samples"

    private let defaults: UserDefaults
    private let queue = DispatchQueue(label: "com.opencodeproviders.VercelTokenPassCalibration")
    private var samples: [VercelTokenPassSample] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.samplesKey),
           let decoded = try? JSONDecoder().decode([VercelTokenPassSample].self, from: data) {
            let sorted = decoded.sorted { $0.date < $1.date }
            if let latestPeriod = sorted.last?.resetsAt {
                samples = sorted.filter { $0.resetsAt == latestPeriod }
            }
        }
    }

    func recordedSamples() -> [VercelTokenPassSample] {
        queue.sync { samples }
    }

    /// Records one official reading. Identical readings are only kept as a
    /// periodic heartbeat so polling does not fill storage; a changed remaining
    /// value is recorded immediately.
    func record(_ sample: VercelTokenPassSample) {
        queue.sync {
            // A new `resets_at` means a new billing period; never mix periods.
            samples.removeAll { $0.resetsAt != sample.resetsAt }

            if let last = samples.last,
               last.remaining == sample.remaining,
               sample.date.timeIntervalSince(last.date) < Self.minimumRecordSpacing {
                return
            }

            samples.append(sample)
            samples.sort { $0.date < $1.date }
            if samples.count > Self.maximumSampleCount {
                samples.removeFirst(samples.count - Self.maximumSampleCount)
            }
            if let data = try? JSONEncoder().encode(samples) {
                defaults.set(data, forKey: Self.samplesKey)
            }
        }
    }

    func currentPace(
        granted: Double,
        remaining: Double,
        resetsAt: Date,
        now: Date = Date()
    ) -> VercelTokenPassPace? {
        Self.pace(
            samples: recordedSamples(),
            granted: granted,
            remaining: remaining,
            resetsAt: resetsAt,
            now: now
        )
    }

    /// Pure burn-rate projection from local samples. Requires at least two
    /// same-period samples spanning `minimumSpan`; shorter spans return nil so
    /// the UI shows the collecting state instead of a noisy forecast.
    static func pace(
        samples: [VercelTokenPassSample],
        granted: Double,
        remaining: Double,
        resetsAt: Date,
        now: Date = Date(),
        minimumSpan: TimeInterval = VercelTokenPassCalibration.minimumPaceSpan
    ) -> VercelTokenPassPace? {
        guard granted > 0, granted.isFinite, remaining.isFinite else { return nil }

        let periodSamples = samples
            .filter { $0.resetsAt == resetsAt }
            .sorted { $0.date < $1.date }
        guard periodSamples.count >= 2,
              let oldest = periodSamples.first,
              let newest = periodSamples.last else {
            return nil
        }

        let elapsedSeconds = newest.date.timeIntervalSince(oldest.date)
        guard elapsedSeconds > 0, elapsedSeconds >= minimumSpan else { return nil }

        let consumed = oldest.remaining - newest.remaining
        let burnRatePerSecond = max(0, consumed / elapsedSeconds)
        let burnRatePerDay = burnRatePerSecond * 86_400

        let usedSoFar = max(0, granted - remaining)
        let secondsUntilReset = max(0, resetsAt.timeIntervalSince(now))
        let predictedUsage = usedSoFar + burnRatePerSecond * secondsUntilReset
        let predictedPercent = (predictedUsage / granted) * 100
        let daysToExhaustion: Double? = burnRatePerDay > 0 ? remaining / burnRatePerDay : nil

        return VercelTokenPassPace(
            burnRatePerDay: burnRatePerDay,
            usedSoFar: usedSoFar,
            predictedUsage: predictedUsage,
            predictedPercentOfGrant: predictedPercent,
            daysToExhaustion: daysToExhaustion
        )
    }
}

/// Provider for Vercel AI Gateway credits.
///
/// Reads the API key from OpenCode's SQLite credential store (read-only) and
/// queries the public credits endpoint. The account has two separate USD pools:
/// - Token Pass allowance (`token_pass`): the headline monthly subscription
///   grant, shared across all featured models. It is not billed against the
///   gateway credits.
/// - AI Gateway credits (`balance`): prepaid pay-as-you-go credits that pay for
///   non-featured models and fast variants, and act as the fallback once the
///   Token Pass allowance runs out.
///
/// `token_pass` may be null (no active pass), so the UI shows the pass remaining
/// when available and falls back to the gateway credits otherwise. `total_used`
/// is lifetime spend. `payAsYouGo.cost` stays nil because neither a remaining
/// balance nor lifetime spend is current-period spend and must not enter the
/// aggregate spend total.
final class VercelProvider: ProviderProtocol {
    let identifier: ProviderIdentifier = .vercel
    let type: ProviderType = .payAsYouGo
    let fetchTimeout: TimeInterval = 10
    let minimumFetchInterval: TimeInterval = 300

    private let databaseURL: URL
    private let session: URLSession
    /// Optional injected API key for tests; falls back to the credential store.
    private let apiKeyOverride: String?
    private let calibration: VercelTokenPassCalibration

    private static let creditsEndpoint = "https://ai-gateway.vercel.sh/v1/credits"

    init(
        databaseURL: URL? = nil,
        session: URLSession = .shared,
        apiKey: String? = nil,
        calibration: VercelTokenPassCalibration = .shared
    ) {
        self.databaseURL = databaseURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/opencode/opencode.db")
        self.session = session
        self.apiKeyOverride = apiKey
        self.calibration = calibration
    }

    // MARK: - API Models

    /// Parsed credits payload. Amounts are USD decimals; API responses encode
    /// them as decimal strings, but plain JSON numbers are accepted too.
    struct VercelCredits: Equatable {
        struct TokenPass: Equatable {
            struct Window: Equatable {
                let limit: Double?
                let used: Double?
                let startedAt: Date?
                let resetsAt: Date?
            }

            let granted: Double?
            let remaining: Double?
            let resetsAt: Date?
            let window: Window?
        }

        let balance: Double?
        let tokenPass: TokenPass?
        let totalUsed: Double?
    }

    /// Accepts either a decimal string or a JSON number for money and token
    /// amounts. Null, absent, or unreadable values become nil so one missing
    /// field cannot hide the rest of the response.
    private struct FlexibleDecimal: Decodable {
        let value: Double?

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                value = nil
                return
            }
            if let string = try? container.decode(String.self) {
                let parsed = Double(string.trimmingCharacters(in: .whitespacesAndNewlines))
                value = parsed.flatMap { $0.isFinite ? $0 : nil }
                return
            }
            if let double = try? container.decode(Double.self) {
                value = double.isFinite ? double : nil
                return
            }
            value = nil
        }
    }

    private struct CreditsResponse: Decodable {
        let balance: FlexibleDecimal?
        let tokenPass: TokenPassPayload?
        let totalUsed: FlexibleDecimal?

        enum CodingKeys: String, CodingKey {
            case balance
            case tokenPass = "token_pass"
            case totalUsed = "total_used"
        }

        struct TokenPassPayload: Decodable {
            let granted: FlexibleDecimal?
            let remaining: FlexibleDecimal?
            let resetsAt: String?
            let window: WindowPayload?

            enum CodingKeys: String, CodingKey {
                case granted, remaining, window
                case resetsAt = "resets_at"
            }

            struct WindowPayload: Decodable {
                let limit: FlexibleDecimal?
                let used: FlexibleDecimal?
                let startedAt: String?
                let resetsAt: String?

                enum CodingKeys: String, CodingKey {
                    case limit, used
                    case startedAt = "started_at"
                    case resetsAt = "resets_at"
                }
            }
        }
    }

    private struct CredentialPayload: Decodable {
        let key: String?
    }

    // MARK: - ProviderProtocol

    func fetch() async throws -> ProviderResult {
        logger.info("Vercel AI Gateway credits fetch started")

        let apiKey: String
        if let apiKeyOverride {
            apiKey = apiKeyOverride
        } else {
            apiKey = try readAPIKey()
        }

        guard let url = URL(string: Self.creditsEndpoint) else {
            throw ProviderError.networkError("Invalid Vercel credits endpoint URL")
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: fetchTimeout)
        request.httpMethod = "GET"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProviderError.networkError("Vercel returned an invalid response.")
        }
        if let error = Self.errorForHTTPStatus(httpResponse.statusCode) {
            logger.error("Vercel AI Gateway request failed with status code: \(httpResponse.statusCode)")
            throw error
        }

        let credits = try Self.parseCredits(data)
        if let tokenPass = credits.tokenPass,
           let granted = tokenPass.granted,
           let remaining = tokenPass.remaining,
           let resetsAt = tokenPass.resetsAt {
            calibration.record(VercelTokenPassSample(
                date: Date(),
                remaining: remaining,
                granted: granted,
                resetsAt: resetsAt
            ))
        }
        let result = Self.makeResult(from: credits, authSource: databaseURL.path)
        logger.info("Vercel AI Gateway credits fetched")
        return result
    }

    // MARK: - Credential Store

    private func readAPIKey() throws -> String {
        var database: OpaquePointer?
        // OpenCode owns the credential store. Read-only mode also prevents
        // creating an empty database when the file is missing.
        let status = sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(database) }
        guard status == SQLITE_OK else {
            throw ProviderError.authenticationFailed("Vercel credentials are unavailable. Sign in to Vercel in OpenCode first.")
        }
        sqlite3_busy_timeout(database, 1_000)

        var statement: OpaquePointer?
        let query = "SELECT value FROM credential WHERE integration_id = 'vercel' AND active = 1 LIMIT 1"
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else {
            throw ProviderError.authenticationFailed("Vercel credential database could not be read.")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let valueColumn = sqlite3_column_text(statement, 0) else {
            throw ProviderError.authenticationFailed("Vercel credentials are missing. Sign in to Vercel in OpenCode first.")
        }

        let value = String(cString: valueColumn)
        guard let data = value.data(using: .utf8),
              let payload = try? JSONDecoder().decode(CredentialPayload.self, from: data),
              let key = payload.key?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            throw ProviderError.authenticationFailed("Vercel credentials are incomplete or invalid. Sign in to Vercel in OpenCode to update them.")
        }
        return key
    }

    // MARK: - Response Parsing

    /// Maps the credits endpoint status to the provider error the UI expects.
    /// A rejected key is an authentication error so the row reads "No Credentials"
    /// instead of a generic network failure.
    static func errorForHTTPStatus(_ statusCode: Int) -> ProviderError? {
        switch statusCode {
        case 200:
            return nil
        case 401:
            return .authenticationFailed("Vercel rejected the stored API key. Sign in to Vercel in OpenCode to update it.")
        default:
            return .networkError("HTTP \(statusCode)")
        }
    }

    /// Parses ISO 8601 timestamps, trying fractional seconds first because the
    /// API may or may not include them.
    static func parseISO8601Date(_ value: String?) -> Date? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractionalFormatter.date(from: trimmed) {
            return date
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: trimmed)
    }

    static func parseCredits(_ data: Data) throws -> VercelCredits {
        let response: CreditsResponse
        do {
            response = try JSONDecoder().decode(CreditsResponse.self, from: data)
        } catch {
            throw ProviderError.decodingError("Vercel credits response could not be decoded.")
        }

        let tokenPass = response.tokenPass.map { pass in
            VercelCredits.TokenPass(
                granted: pass.granted?.value,
                remaining: pass.remaining?.value,
                resetsAt: parseISO8601Date(pass.resetsAt),
                window: pass.window.map { window in
                    VercelCredits.TokenPass.Window(
                        limit: window.limit?.value,
                        used: window.used?.value,
                        startedAt: parseISO8601Date(window.startedAt),
                        resetsAt: parseISO8601Date(window.resetsAt)
                    )
                }
            )
        }

        return VercelCredits(
            balance: response.balance?.value,
            tokenPass: tokenPass,
            totalUsed: response.totalUsed?.value
        )
    }

    static func makeResult(from credits: VercelCredits, authSource: String) -> ProviderResult {
        let tokenPass = credits.tokenPass
        let details = DetailedUsage(
            creditsBalance: credits.balance,
            balanceCurrency: "USD",
            authSource: authSource,
            vercelTokenPassGranted: tokenPass?.granted,
            vercelTokenPassRemaining: tokenPass?.remaining,
            vercelTokenPassReset: tokenPass?.resetsAt,
            vercelLifetimeSpend: credits.totalUsed,
            vercelWindowLimit: tokenPass?.window?.limit,
            vercelWindowUsed: tokenPass?.window?.used,
            vercelWindowReset: tokenPass?.window?.resetsAt
        )

        var utilization = 0.0
        if let granted = tokenPass?.granted, granted > 0, let remaining = tokenPass?.remaining {
            utilization = min(max(((granted - remaining) / granted) * 100.0, 0), 999)
        }

        // `cost` stays nil: `total_used` is lifetime spend and must not enter
        // the pay-as-you-go aggregate total.
        return ProviderResult(
            usage: .payAsYouGo(utilization: utilization, cost: nil, resetsAt: nil),
            details: details
        )
    }
}
