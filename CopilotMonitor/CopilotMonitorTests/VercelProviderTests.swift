import XCTest
import SQLite3
@testable import OpenCode_Bar

final class VercelProviderTests: XCTestCase {
    private final class MockURLProtocol: URLProtocol {
        static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

        override static func canInit(with request: URLRequest) -> Bool {
            true
        }

        override static func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let handler = MockURLProtocol.requestHandler else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }

            do {
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private var directory: URL!
    private var databaseURL: URL { directory.appendingPathComponent("opencode.db") }
    private var session: URLSession!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        session = URLSession(configuration: configuration)
        MockURLProtocol.requestHandler = nil
    }

    override func tearDownWithError() throws {
        MockURLProtocol.requestHandler = nil
        session.invalidateAndCancel()
        try FileManager.default.removeItem(at: directory)
    }

    // MARK: - Identity

    func testProviderIdentifier() {
        let provider = VercelProvider()
        XCTAssertEqual(provider.identifier, .vercel)
        XCTAssertEqual(ProviderIdentifier.vercel.rawValue, "vercel")
        XCTAssertEqual(ProviderIdentifier.vercel.displayName, "Vercel AI Gateway")
    }

    func testProviderTypeAndThrottling() {
        let provider = VercelProvider()
        XCTAssertEqual(provider.type, .payAsYouGo)
        XCTAssertEqual(provider.minimumFetchInterval, 300)
    }

    // MARK: - Response parsing

    /// Verified live payload for a Token Pass Plus account.
    private let liveJSON = """
    {"balance":"5","token_pass":{"granted":"20","remaining":"19.648900726","resets_at":"2027-01-28T08:00:00.000Z","window":null},"total_used":"0.351099274"}
    """

    func testParseLiveResponseHappyPath() throws {
        let credits = try VercelProvider.parseCredits(Data(liveJSON.utf8))

        XCTAssertEqual(credits.balance ?? .nan, 5.0, accuracy: 0.000001)
        XCTAssertEqual(credits.totalUsed ?? .nan, 0.351099274, accuracy: 0.000000001)
        let tokenPass = try XCTUnwrap(credits.tokenPass)
        XCTAssertEqual(tokenPass.granted ?? .nan, 20.0, accuracy: 0.000001)
        XCTAssertEqual(tokenPass.remaining ?? .nan, 19.648900726, accuracy: 0.000000001)
        XCTAssertEqual(tokenPass.resetsAt, VercelProvider.parseISO8601Date("2027-01-28T08:00:00.000Z"))
        XCTAssertNil(tokenPass.window)

        let result = VercelProvider.makeResult(from: credits, authSource: "/tmp/opencode.db")
        guard case .payAsYouGo(let utilization, let cost, let resetsAt) = result.usage else {
            return XCTFail("Expected payAsYouGo usage")
        }
        XCTAssertEqual(utilization, (20.0 - 19.648900726) / 20.0 * 100.0, accuracy: 0.000001)
        // Lifetime spend and remaining balance are not pay-as-you-go spend.
        XCTAssertNil(cost)
        XCTAssertNil(resetsAt)

        let details = try XCTUnwrap(result.details)
        XCTAssertEqual(details.creditsBalance, 5.0)
        XCTAssertEqual(details.balanceCurrency, "USD")
        XCTAssertEqual(details.balanceCurrencySymbol, "$")
        XCTAssertEqual(details.vercelTokenPassGranted, 20.0)
        XCTAssertEqual(details.vercelTokenPassRemaining ?? .nan, 19.648900726, accuracy: 0.000000001)
        XCTAssertEqual(details.vercelTokenPassReset, VercelProvider.parseISO8601Date("2027-01-28T08:00:00.000Z"))
        XCTAssertEqual(details.vercelLifetimeSpend ?? .nan, 0.351099274, accuracy: 0.000000001)
        XCTAssertNil(details.vercelWindowLimit)
        XCTAssertNil(details.vercelWindowUsed)
        XCTAssertNil(details.vercelWindowReset)
        XCTAssertEqual(details.authSource, "/tmp/opencode.db")
    }

    func testParseNullTokenPassKeepsBalanceAndLifetimeSpend() throws {
        let json = #"{"balance":"5","token_pass":null,"total_used":"0.351099274"}"#
        let credits = try VercelProvider.parseCredits(Data(json.utf8))

        XCTAssertEqual(credits.balance, 5.0)
        XCTAssertEqual(credits.totalUsed ?? .nan, 0.351099274, accuracy: 0.000000001)
        XCTAssertNil(credits.tokenPass)

        let result = VercelProvider.makeResult(from: credits, authSource: "/tmp/opencode.db")
        guard case .payAsYouGo(let utilization, let cost, _) = result.usage else {
            return XCTFail("Expected payAsYouGo usage")
        }
        XCTAssertEqual(utilization, 0)
        XCTAssertNil(cost)
        let details = try XCTUnwrap(result.details)
        XCTAssertEqual(details.creditsBalance, 5.0)
        XCTAssertEqual(details.vercelLifetimeSpend ?? .nan, 0.351099274, accuracy: 0.000000001)
        XCTAssertNil(details.vercelTokenPassGranted)
        XCTAssertNil(details.vercelTokenPassRemaining)
        XCTAssertNil(details.vercelTokenPassReset)
        XCTAssertTrue(details.hasAnyValue)
    }

    func testParseNullRemainingOmitsMonthlyUsageMath() throws {
        let json = """
        {"balance":"5","token_pass":{"granted":"20","remaining":null,"resets_at":"2027-01-28T08:00:00.000Z","window":null},"total_used":"0.35"}
        """
        let credits = try VercelProvider.parseCredits(Data(json.utf8))
        let tokenPass = try XCTUnwrap(credits.tokenPass)

        XCTAssertEqual(tokenPass.granted, 20.0)
        XCTAssertNil(tokenPass.remaining)
        XCTAssertNotNil(tokenPass.resetsAt)

        let result = VercelProvider.makeResult(from: credits, authSource: "/tmp/opencode.db")
        guard case .payAsYouGo(let utilization, _, _) = result.usage else {
            return XCTFail("Expected payAsYouGo usage")
        }
        XCTAssertEqual(utilization, 0, "No usage percentage without a remaining amount")
        let details = try XCTUnwrap(result.details)
        XCTAssertEqual(details.vercelTokenPassGranted, 20.0)
        XCTAssertNil(details.vercelTokenPassRemaining)
        XCTAssertEqual(details.creditsBalance, 5.0)
    }

    func testParseMissingGrantedKeepsRemaining() throws {
        let json = #"{"balance":"5","token_pass":{"remaining":"19.65"},"total_used":"0.35"}"#
        let credits = try VercelProvider.parseCredits(Data(json.utf8))
        let tokenPass = try XCTUnwrap(credits.tokenPass)

        XCTAssertNil(tokenPass.granted)
        XCTAssertEqual(tokenPass.remaining, 19.65)
        XCTAssertNil(tokenPass.resetsAt)
        XCTAssertNil(tokenPass.window)

        let result = VercelProvider.makeResult(from: credits, authSource: "/tmp/opencode.db")
        let details = try XCTUnwrap(result.details)
        XCTAssertNil(details.vercelTokenPassGranted)
        XCTAssertEqual(details.vercelTokenPassRemaining, 19.65)
    }

    func testParseNumberAndStringTolerance() throws {
        let json = """
        {"balance":5,"token_pass":{"granted":20,"remaining":"19.65","resets_at":"2027-01-28T08:00:00Z","window":{"limit":10,"used":"2.5","started_at":"2026-12-28T03:00:00.000Z","resets_at":"2026-12-28T08:00:00Z"}},"total_used":0.35}
        """
        let credits = try VercelProvider.parseCredits(Data(json.utf8))
        let tokenPass = try XCTUnwrap(credits.tokenPass)

        XCTAssertEqual(credits.balance, 5.0)
        XCTAssertEqual(credits.totalUsed, 0.35)
        XCTAssertEqual(tokenPass.granted, 20.0)
        XCTAssertEqual(tokenPass.remaining, 19.65)

        let window = try XCTUnwrap(tokenPass.window)
        XCTAssertEqual(window.limit, 10.0)
        XCTAssertEqual(window.used, 2.5)
        XCTAssertEqual(window.startedAt, VercelProvider.parseISO8601Date("2026-12-28T03:00:00.000Z"))
        XCTAssertEqual(window.resetsAt, VercelProvider.parseISO8601Date("2026-12-28T08:00:00Z"))

        let result = VercelProvider.makeResult(from: credits, authSource: "/tmp/opencode.db")
        let details = try XCTUnwrap(result.details)
        XCTAssertEqual(details.vercelWindowLimit, 10.0)
        XCTAssertEqual(details.vercelWindowUsed, 2.5)
        XCTAssertEqual(details.vercelWindowReset, VercelProvider.parseISO8601Date("2026-12-28T08:00:00Z"))
    }

    func testParseNumberOnlyTokenPassAmounts() throws {
        let json = #"{"balance":5,"token_pass":{"granted":20,"remaining":19.65},"total_used":0.35}"#
        let credits = try VercelProvider.parseCredits(Data(json.utf8))

        XCTAssertEqual(credits.balance, 5.0)
        XCTAssertEqual(credits.tokenPass?.granted, 20.0)
        XCTAssertEqual(credits.tokenPass?.remaining, 19.65)
        XCTAssertEqual(credits.totalUsed, 0.35)
    }

    func testParseMalformedJSONThrowsDecodingError() {
        XCTAssertThrowsError(try VercelProvider.parseCredits(Data("not-json".utf8))) { error in
            guard case ProviderError.decodingError = error else {
                return XCTFail("Expected decodingError, got \(error)")
            }
        }
    }

    // MARK: - HTTP error classification

    func testUnauthorizedResponseIsAuthenticationError() {
        let error = VercelProvider.errorForHTTPStatus(401)
        guard case .authenticationFailed(let message)? = error else {
            return XCTFail("Expected authenticationFailed, got \(String(describing: error))")
        }
        XCTAssertTrue(error?.localizedDescription.contains("Authentication failed") == true)
        XCTAssertTrue(message.contains("Vercel"), message)
    }

    func testOtherHTTPStatusIsNetworkError() {
        guard case .networkError(let message)? = VercelProvider.errorForHTTPStatus(500) else {
            return XCTFail("Expected networkError for 500")
        }
        XCTAssertTrue(message.contains("500"), message)
        XCTAssertNil(VercelProvider.errorForHTTPStatus(200))
    }

    func testFetchUnauthorizedThrowsAuthenticationFailed() async throws {
        MockURLProtocol.requestHandler = { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.absoluteString, "https://ai-gateway.vercel.sh/v1/credits")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer FAKE_vercel_key")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            let response = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        let provider = VercelProvider(databaseURL: databaseURL, session: session, apiKey: "FAKE_vercel_key")
        do {
            _ = try await provider.fetch()
            XCTFail("Expected authenticationFailed for 401")
        } catch let error as ProviderError {
            guard case .authenticationFailed(let message) = error else {
                return XCTFail("Expected authenticationFailed, got \(error)")
            }
            XCTAssertFalse(message.contains("FAKE_vercel_key"), "The error message must never include the API key")
        }
    }

    // MARK: - Headline metric

    @MainActor
    func testHeadlinePrefersTokenPassRemainingOverGatewayCredits() throws {
        let credits = try VercelProvider.parseCredits(Data(liveJSON.utf8))
        let result = VercelProvider.makeResult(from: credits, authSource: "/tmp/opencode.db")
        let details = try XCTUnwrap(result.details)

        let headline = StatusBarController.payAsYouGoHeadlineBalance(
            identifier: .vercel,
            cost: nil,
            details: details
        )
        XCTAssertEqual(headline, 19.648900726, accuracy: 0.000000001)
        XCTAssertEqual(String(format: "$%.2f", headline), "$19.65")
    }

    @MainActor
    func testHeadlineFallsBackToGatewayCreditsWhenTokenPassIsNull() throws {
        let json = #"{"balance":"5","token_pass":null,"total_used":"0.35"}"#
        let credits = try VercelProvider.parseCredits(Data(json.utf8))
        let result = VercelProvider.makeResult(from: credits, authSource: "/tmp/opencode.db")
        let details = try XCTUnwrap(result.details)

        let headline = StatusBarController.payAsYouGoHeadlineBalance(
            identifier: .vercel,
            cost: nil,
            details: details
        )
        XCTAssertEqual(headline, 5.0)
        XCTAssertEqual(String(format: "$%.2f", headline), "$5.00")
    }

    @MainActor
    func testHeadlineFallsBackToGatewayCreditsWhenRemainingIsNil() throws {
        let json = """
        {"balance":"5","token_pass":{"granted":"20","remaining":null,"resets_at":"2027-01-28T08:00:00.000Z","window":null},"total_used":"0.35"}
        """
        let credits = try VercelProvider.parseCredits(Data(json.utf8))
        let result = VercelProvider.makeResult(from: credits, authSource: "/tmp/opencode.db")
        let details = try XCTUnwrap(result.details)

        let headline = StatusBarController.payAsYouGoHeadlineBalance(
            identifier: .vercel,
            cost: nil,
            details: details
        )
        XCTAssertEqual(headline, 5.0)
        XCTAssertEqual(String(format: "$%.2f", headline), "$5.00")
    }

    @MainActor
    func testHeadlineKeepsReportedCostAndOtherBalanceProviders() {
        XCTAssertEqual(
            StatusBarController.payAsYouGoHeadlineBalance(
                identifier: .vercel,
                cost: 2.5,
                details: DetailedUsage(creditsBalance: 5.0, vercelTokenPassRemaining: 19.65)
            ),
            2.5,
            "An explicit pay-as-you-go cost still wins over balance details"
        )
        XCTAssertEqual(
            StatusBarController.payAsYouGoHeadlineBalance(
                identifier: .deepSeek,
                cost: nil,
                details: DetailedUsage(creditsBalance: 103.49)
            ),
            103.49,
            accuracy: 0.0001,
            "Non-Vercel balance providers keep using their reported balance"
        )
        XCTAssertEqual(
            StatusBarController.payAsYouGoHeadlineBalance(identifier: .vercel, cost: nil, details: nil),
            0
        )
    }

    // MARK: - Detail menu

    @MainActor
    func testVercelMenuLabelsSeparateTokenPassFromGatewayCredits() throws {
        let (calibration, defaults, suiteName) = makeCalibration()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let credits = try VercelProvider.parseCredits(Data(liveJSON.utf8))
        let result = VercelProvider.makeResult(from: credits, authSource: "/tmp/opencode.db")
        let details = try XCTUnwrap(result.details)
        let submenu = StatusBarController(startBackgroundServices: false)
            .createDetailSubmenu(details, identifier: .vercel, vercelCalibration: calibration)
        let texts = submenu.items.flatMap { item in
            [item.title] + (item.view?.subviews.compactMap { ($0 as? NSTextField)?.stringValue } ?? [])
        }

        XCTAssertTrue(texts.contains("Token Pass (Monthly Allowance)"), "\(texts)")
        XCTAssertTrue(texts.contains("Shared monthly allowance for featured models."), "\(texts)")
        XCTAssertTrue(texts.contains("Pace: collecting samples"), "\(texts)")
        XCTAssertTrue(texts.contains("AI Gateway Credits: $5.00"), "\(texts)")
        XCTAssertTrue(texts.contains("Non-Pass usage; Token Pass-scoped keys cannot fall back."), "\(texts)")
        XCTAssertTrue(texts.contains("Lifetime spend: $0.35"), "\(texts)")
        XCTAssertFalse(texts.contains("Team balance: $5.00"), "\(texts)")
    }

    // MARK: - Token Pass sampling and pacing

    private func makeCalibration() -> (calibration: VercelTokenPassCalibration, defaults: UserDefaults, suiteName: String) {
        let suiteName = "VercelTokenPassCalibrationTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fatalError("Unable to create a test defaults suite")
        }
        return (VercelTokenPassCalibration(defaults: defaults), defaults, suiteName)
    }

    func testRecordAppendsChangedReadingAndThrottlesIdenticalHeartbeat() {
        let (calibration, defaults, suiteName) = makeCalibration()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let periodEnd = Date(timeIntervalSince1970: 2_000_000_000)
        let t0 = Date(timeIntervalSince1970: 1_900_000_000)

        calibration.record(VercelTokenPassSample(date: t0, remaining: 19, granted: 20, resetsAt: periodEnd))
        // Identical reading inside the spacing window is dropped.
        calibration.record(VercelTokenPassSample(date: t0.addingTimeInterval(5 * 60), remaining: 19, granted: 20, resetsAt: periodEnd))
        XCTAssertEqual(calibration.recordedSamples().count, 1)

        // Changed remaining is recorded immediately.
        calibration.record(VercelTokenPassSample(date: t0.addingTimeInterval(6 * 60), remaining: 18.5, granted: 20, resetsAt: periodEnd))
        XCTAssertEqual(calibration.recordedSamples().count, 2)

        // Identical reading after the spacing window is kept as a heartbeat.
        calibration.record(VercelTokenPassSample(
            date: t0.addingTimeInterval(6 * 60 + VercelTokenPassCalibration.minimumRecordSpacing),
            remaining: 18.5,
            granted: 20,
            resetsAt: periodEnd
        ))
        XCTAssertEqual(calibration.recordedSamples().count, 3)
        XCTAssertEqual(calibration.recordedSamples().map(\.remaining), [19, 18.5, 18.5])
    }

    func testRecordDiscardsSamplesWhenBillingPeriodChanges() {
        let (calibration, defaults, suiteName) = makeCalibration()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let t0 = Date(timeIntervalSince1970: 1_900_000_000)
        let oldPeriodEnd = Date(timeIntervalSince1970: 2_000_000_000)
        let newPeriodEnd = oldPeriodEnd.addingTimeInterval(30 * 86_400)

        calibration.record(VercelTokenPassSample(date: t0, remaining: 20, granted: 20, resetsAt: oldPeriodEnd))
        calibration.record(VercelTokenPassSample(date: t0.addingTimeInterval(86_400), remaining: 19, granted: 20, resetsAt: oldPeriodEnd))
        XCTAssertEqual(calibration.recordedSamples().count, 2)

        calibration.record(VercelTokenPassSample(date: t0.addingTimeInterval(31 * 86_400), remaining: 20, granted: 20, resetsAt: newPeriodEnd))
        let samples = calibration.recordedSamples()
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.first?.resetsAt, newPeriodEnd)

        // Persisted state reloads only the current period.
        let reloaded = VercelTokenPassCalibration(defaults: defaults)
        XCTAssertEqual(reloaded.recordedSamples(), samples)
    }

    func testRecordCapsStoredSampleHistory() {
        let (calibration, defaults, suiteName) = makeCalibration()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let t0 = Date(timeIntervalSince1970: 1_900_000_000)
        let periodEnd = Date(timeIntervalSince1970: 2_000_000_000)
        let count = VercelTokenPassCalibration.maximumSampleCount + 15

        for index in 0..<count {
            calibration.record(VercelTokenPassSample(
                date: t0.addingTimeInterval(Double(index) * 60),
                remaining: 20 - Double(index) * 0.01,
                granted: 20,
                resetsAt: periodEnd
            ))
        }

        let samples = calibration.recordedSamples()
        XCTAssertEqual(samples.count, VercelTokenPassCalibration.maximumSampleCount)
        XCTAssertEqual(samples.first?.remaining ?? 0, 20 - 15 * 0.01, accuracy: 0.000001)
        XCTAssertEqual(samples.last?.remaining ?? 0, 20 - Double(count - 1) * 0.01, accuracy: 0.000001)
    }

    func testPaceMathDerivesOneDollarPerDayFromKnownSamples() throws {
        let t0 = Date(timeIntervalSince1970: 1_900_000_000)
        let resetAt = t0.addingTimeInterval(13 * 86_400)
        let samples = [
            VercelTokenPassSample(date: t0, remaining: 20, granted: 20, resetsAt: resetAt),
            VercelTokenPassSample(date: t0.addingTimeInterval(86_400), remaining: 19, granted: 20, resetsAt: resetAt)
        ]

        let pace = try XCTUnwrap(VercelTokenPassCalibration.pace(
            samples: samples,
            granted: 20,
            remaining: 19,
            resetsAt: resetAt,
            now: t0.addingTimeInterval(86_400)
        ))

        XCTAssertEqual(pace.burnRatePerDay, 1.0, accuracy: 0.000001)
        XCTAssertEqual(pace.usedSoFar, 1.0, accuracy: 0.000001)
        // 12 days until reset at $1/day on top of $1 already used.
        XCTAssertEqual(pace.predictedUsage, 13.0, accuracy: 0.000001)
        XCTAssertEqual(pace.predictedPercentOfGrant, 65.0, accuracy: 0.000001)
        XCTAssertEqual(pace.daysToExhaustion ?? 0, 19.0, accuracy: 0.000001)
    }

    func testPaceRequiresMinimumSampleSpan() throws {
        let t0 = Date(timeIntervalSince1970: 1_900_000_000)
        let resetAt = t0.addingTimeInterval(30 * 86_400)
        func samples(span: TimeInterval) -> [VercelTokenPassSample] {
            [
                VercelTokenPassSample(date: t0, remaining: 20, granted: 20, resetsAt: resetAt),
                VercelTokenPassSample(date: t0.addingTimeInterval(span), remaining: 19, granted: 20, resetsAt: resetAt)
            ]
        }

        XCTAssertNil(VercelTokenPassCalibration.pace(
            samples: samples(span: 60 * 60),
            granted: 20,
            remaining: 19,
            resetsAt: resetAt,
            now: t0.addingTimeInterval(60 * 60)
        ))
        XCTAssertNil(VercelTokenPassCalibration.pace(
            samples: [VercelTokenPassSample(date: t0, remaining: 20, granted: 20, resetsAt: resetAt)],
            granted: 20,
            remaining: 20,
            resetsAt: resetAt,
            now: t0
        ))
        XCTAssertNotNil(VercelTokenPassCalibration.pace(
            samples: samples(span: VercelTokenPassCalibration.minimumPaceSpan),
            granted: 20,
            remaining: 19,
            resetsAt: resetAt,
            now: t0.addingTimeInterval(VercelTokenPassCalibration.minimumPaceSpan)
        ))
        // Samples from another billing period are ignored.
        let otherReset = resetAt.addingTimeInterval(30 * 86_400)
        XCTAssertNil(VercelTokenPassCalibration.pace(
            samples: [
                VercelTokenPassSample(date: t0, remaining: 20, granted: 20, resetsAt: otherReset),
                VercelTokenPassSample(date: t0.addingTimeInterval(86_400), remaining: 19, granted: 20, resetsAt: otherReset)
            ],
            granted: 20,
            remaining: 19,
            resetsAt: resetAt,
            now: t0.addingTimeInterval(86_400)
        ))
    }

    @MainActor
    func testPaceZeroRateHandling() throws {
        let t0 = Date(timeIntervalSince1970: 1_900_000_000)
        let resetAt = t0.addingTimeInterval(13 * 86_400)
        let samples = [
            VercelTokenPassSample(date: t0, remaining: 19, granted: 20, resetsAt: resetAt),
            VercelTokenPassSample(date: t0.addingTimeInterval(86_400), remaining: 19, granted: 20, resetsAt: resetAt)
        ]

        let pace = try XCTUnwrap(VercelTokenPassCalibration.pace(
            samples: samples,
            granted: 20,
            remaining: 19,
            resetsAt: resetAt,
            now: t0.addingTimeInterval(86_400)
        ))
        XCTAssertEqual(pace.burnRatePerDay, 0.0, accuracy: 0.000001)
        XCTAssertEqual(pace.predictedUsage, 1.0, accuracy: 0.000001)
        XCTAssertEqual(pace.predictedPercentOfGrant, 5.0, accuracy: 0.000001)
        XCTAssertNil(pace.daysToExhaustion)
        XCTAssertEqual(StatusBarController.vercelPaceText(pace), "Pace: $0.00/day")
    }

    @MainActor
    func testVercelPaceTextFormattingAndOverage() {
        let normal = VercelTokenPassPace(
            burnRatePerDay: 1,
            usedSoFar: 1,
            predictedUsage: 13,
            predictedPercentOfGrant: 65,
            daysToExhaustion: 19
        )
        XCTAssertEqual(StatusBarController.vercelPaceText(normal), "Pace: $1.00/day")
        XCTAssertEqual(StatusBarController.vercelPredictText(normal, granted: 20), "~$13.00 of $20.00 (65%)")
        XCTAssertEqual(StatusBarController.vercelRunsOutText(days: 19), "Runs out: ~19.0 days")

        let over = VercelTokenPassPace(
            burnRatePerDay: 2,
            usedSoFar: 10,
            predictedUsage: 26,
            predictedPercentOfGrant: 130,
            daysToExhaustion: 5
        )
        XCTAssertEqual(StatusBarController.vercelPredictText(over, granted: 20), "~$26.00 of $20.00 (+30% overage)")
    }

    func testFetchRecordsTokenPassSampleAndSkipsNullPass() async throws {
        let (calibration, defaults, suiteName) = makeCalibration()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let provider = VercelProvider(
            databaseURL: databaseURL,
            session: session,
            apiKey: "FAKE_vercel_key",
            calibration: calibration
        )
        MockURLProtocol.requestHandler = { request in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(self.liveJSON.utf8))
        }

        _ = try await provider.fetch()
        let samples = calibration.recordedSamples()
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.first?.granted, 20)
        XCTAssertEqual(samples.first?.remaining ?? .nan, 19.648900726, accuracy: 0.000000001)
        XCTAssertEqual(samples.first?.resetsAt, VercelProvider.parseISO8601Date("2027-01-28T08:00:00.000Z"))

        // A repeated identical reading is throttled instead of stacking samples.
        _ = try await provider.fetch()
        XCTAssertEqual(calibration.recordedSamples().count, 1)

        // No active pass: no sample is recorded.
        MockURLProtocol.requestHandler = { request in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"balance":"5","token_pass":null,"total_used":"0.35"}"#.utf8))
        }
        _ = try await provider.fetch()
        XCTAssertEqual(calibration.recordedSamples().count, 1)
    }

    @MainActor
    func testVercelMenuShowsPaceRowsFromLocalSamples() throws {
        let (calibration, defaults, suiteName) = makeCalibration()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now = Date()
        let resetAt = now.addingTimeInterval(12 * 86_400)
        calibration.record(VercelTokenPassSample(date: now.addingTimeInterval(-86_400), remaining: 20, granted: 20, resetsAt: resetAt))
        calibration.record(VercelTokenPassSample(date: now, remaining: 19, granted: 20, resetsAt: resetAt))

        let details = DetailedUsage(
            creditsBalance: 5,
            vercelTokenPassGranted: 20,
            vercelTokenPassRemaining: 19,
            vercelTokenPassReset: resetAt,
            vercelLifetimeSpend: 0.35
        )
        let submenu = StatusBarController(startBackgroundServices: false)
            .createDetailSubmenu(details, identifier: .vercel, vercelCalibration: calibration)
        let texts = submenu.items.flatMap { item in
            [item.title] + (item.view?.subviews.compactMap { ($0 as? NSTextField)?.stringValue } ?? [])
        }

        XCTAssertTrue(texts.contains("Pace: $1.00/day"), "\(texts)")
        XCTAssertTrue(texts.contains("Predict: ~$13.00 of $20.00 (65%)"), "\(texts)")
        XCTAssertTrue(texts.contains("Runs out: ~19.0 days"), "\(texts)")

        // Exactly one burn-rate row: the explicit USD/day Pace replaces the
        // generic percentage Speed row from createUsageWindowRow.
        XCTAssertEqual(texts.filter { $0.hasPrefix("Pace:") }.count, 1, "\(texts)")
        XCTAssertFalse(texts.contains { $0.hasPrefix("Speed:") }, "\(texts)")
        XCTAssertTrue(texts.contains { $0.hasPrefix("Resets: ") }, "\(texts)")

        // Where the generic bar + reset rows render, then the explicit
        // Token Pass details, pace/predict rows, hint last, then the credits pool.
        let expectedOrder = [
            "Token Pass (Monthly Allowance)",
            "Used: $1.00 / $20.00",
            "Remaining: $19.00",
            "Pace: $1.00/day",
            "Predict: ~$13.00 of $20.00 (65%)",
            "Runs out: ~19.0 days",
            "Shared monthly allowance for featured models.",
            "AI Gateway Credits: $5.00",
            "Non-Pass usage; Token Pass-scoped keys cannot fall back.",
            "Lifetime spend: $0.35"
        ]
        let indices = expectedOrder.compactMap { texts.firstIndex(of: $0) }
        XCTAssertEqual(indices.count, expectedOrder.count, "Missing expected row in \(texts)")
        XCTAssertEqual(indices, indices.sorted(), "Rows out of order in \(texts)")

        if let resetIndex = texts.firstIndex(where: { $0.hasPrefix("Resets: ") }),
           let usedIndex = texts.firstIndex(of: "Used: $1.00 / $20.00") {
            XCTAssertLessThan(resetIndex, usedIndex, "Reset row stays with the usage bar row")
        }
    }

    // MARK: - Credential store

    func testFetchReadsKeyFromReadOnlyCredentialStore() async throws {
        let (calibration, defaults, suiteName) = makeCalibration()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try createCredentialDatabase(key: "FAKE_stored_key")
        let before = try Data(contentsOf: databaseURL)
        var seenAuthorization: String?
        MockURLProtocol.requestHandler = { request in
            seenAuthorization = request.value(forHTTPHeaderField: "Authorization")
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(self.liveJSON.utf8))
        }

        let result = try await VercelProvider(
            databaseURL: databaseURL,
            session: session,
            calibration: calibration
        ).fetch()

        XCTAssertEqual(seenAuthorization, "Bearer FAKE_stored_key")
        XCTAssertEqual(result.details?.authSource, databaseURL.path)
        XCTAssertEqual(result.details?.creditsBalance, 5.0)
        XCTAssertEqual(calibration.recordedSamples().count, 1)
        XCTAssertEqual(try Data(contentsOf: databaseURL), before, "Credential database must stay unchanged")
    }

    func testMissingDatabaseIsAuthenticationErrorAndNotCreated() async throws {
        MockURLProtocol.requestHandler = { _ in
            XCTFail("No network request should run without credentials")
            throw URLError(.badServerResponse)
        }

        let provider = VercelProvider(databaseURL: databaseURL, session: session)
        do {
            _ = try await provider.fetch()
            XCTFail("Expected authenticationFailed for missing database")
        } catch let error as ProviderError {
            guard case .authenticationFailed = error else {
                return XCTFail("Expected authenticationFailed, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: databaseURL.path))
    }

    func testMissingVercelRowIsAuthenticationError() async throws {
        try createCredentialDatabase(key: nil)

        let provider = VercelProvider(databaseURL: databaseURL, session: session)
        do {
            _ = try await provider.fetch()
            XCTFail("Expected authenticationFailed for missing credential row")
        } catch let error as ProviderError {
            guard case .authenticationFailed = error else {
                return XCTFail("Expected authenticationFailed, got \(error)")
            }
        }
    }

    func testInactiveVercelRowIsAuthenticationError() async throws {
        try createCredentialDatabase(key: "FAKE_stored_key", active: 0)

        let provider = VercelProvider(databaseURL: databaseURL, session: session)
        do {
            _ = try await provider.fetch()
            XCTFail("Expected authenticationFailed for inactive credential row")
        } catch let error as ProviderError {
            guard case .authenticationFailed = error else {
                return XCTFail("Expected authenticationFailed, got \(error)")
            }
        }
    }

    private func createCredentialDatabase(key: String?, active: Int = 1) throws {
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }

        let schema = """
        CREATE TABLE credential (
            integration_id TEXT NOT NULL,
            active INTEGER NOT NULL,
            value TEXT NOT NULL
        );
        """
        XCTAssertEqual(sqlite3_exec(database, schema, nil, nil, nil), SQLITE_OK)

        guard let key else { return }
        var statement: OpaquePointer?
        let insert = "INSERT INTO credential (integration_id, active, value) VALUES ('vercel', ?, ?)"
        XCTAssertEqual(sqlite3_prepare_v2(database, insert, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(active))
        let json = #"{"key":"\#(key)"}"#
        sqlite3_bind_text(statement, 2, json, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
    }
}
