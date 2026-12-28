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

    // MARK: - Credential store

    func testFetchReadsKeyFromReadOnlyCredentialStore() async throws {
        try createCredentialDatabase(key: "FAKE_stored_key")
        let before = try Data(contentsOf: databaseURL)
        var seenAuthorization: String?
        MockURLProtocol.requestHandler = { request in
            seenAuthorization = request.value(forHTTPHeaderField: "Authorization")
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(self.liveJSON.utf8))
        }

        let result = try await VercelProvider(databaseURL: databaseURL, session: session).fetch()

        XCTAssertEqual(seenAuthorization, "Bearer FAKE_stored_key")
        XCTAssertEqual(result.details?.authSource, databaseURL.path)
        XCTAssertEqual(result.details?.creditsBalance, 5.0)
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
