import XCTest
@testable import OpenCode_Bar

final class CodexProviderTests: XCTestCase {
    
    var provider: CodexProvider!
    
    /// Stubs every request from the injected ephemeral session: OAuth refresh on
    /// auth.openai.com, usage fetch on any other host (direct ChatGPT endpoint or
    /// an external codex-lb endpoint resolved from local config).
    private final class StubURLProtocol: URLProtocol {
        static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
        static var refreshRequests: [URLRequest] = []
        static var usageRequests: [URLRequest] = []

        static func reset() {
            requestHandler = nil
            refreshRequests = []
            usageRequests = []
        }

        override static func canInit(with request: URLRequest) -> Bool {
            true
        }

        override static func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let handler = StubURLProtocol.requestHandler else {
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
    
    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        provider = CodexProvider()
    }
    
    override func tearDown() {
        StubURLProtocol.reset()
        provider = nil
        super.tearDown()
    }
    
    func testProviderIdentifier() {
        XCTAssertEqual(provider.identifier, .codex)
    }
    
    func testProviderType() {
        XCTAssertEqual(provider.type, .quotaBased)
    }

    func testSelfServiceUsagePrefersAndDeduplicatesUpstreamLimits() throws {
        let json = #"""
        {
          "limits": [
            {
              "limit_type": "requests",
              "limit_window": "168h",
              "max_value": 100,
              "current_value": 90
            }
          ],
          "upstream_limits": [
            {
              "limit_type": "requests",
              "limit_window": "5h",
              "max_value": 100,
              "current_value": 10
            },
            {
              "limit_type": "requests",
              "limit_window": "5h",
              "max_value": 100,
              "current_value": 20
            },
            {
              "limit_type": "requests",
              "limit_window": "168h",
              "max_value": 100,
              "current_value": 30
            }
          ]
        }
        """#

        let response = try JSONDecoder().decode(
            CodexProvider.SelfServiceUsageResponse.self,
            from: Data(json.utf8)
        )

        XCTAssertEqual(response.limits.count, 2)
        XCTAssertEqual(response.limits.map(\.limitWindow), ["5h", "168h"])
        XCTAssertEqual(response.limits.map(\.currentValue), [10, 30])
    }

    func testConfigAPIKeySourceLabelDoesNotUseUnknownFallback() {
        XCTAssertEqual(
            provider.sourceSummary(["OpenCode Config (API Key)"], fallback: "Unknown"),
            "OpenCode Config (API Key)"
        )
    }
    
    func testCodexFixtureDecoding() throws {
        let fixture = try loadFixture(named: "codex_response")
        
        guard let dict = fixture as? [String: Any] else {
            XCTFail("Fixture should be a dictionary")
            return
        }
        
        XCTAssertNotNil(dict["plan_type"])
        XCTAssertNotNil(dict["rate_limit"])
        
        guard let rateLimit = dict["rate_limit"] as? [String: Any] else {
            XCTFail("rate_limit should be a dictionary")
            return
        }
        
        guard let primaryWindow = rateLimit["primary_window"] as? [String: Any] else {
            XCTFail("primary_window should be a dictionary")
            return
        }
        
        let usedPercent = primaryWindow["used_percent"] as? Double
        let resetAfterSeconds = primaryWindow["reset_after_seconds"] as? Int

        guard let additionalRateLimits = dict["additional_rate_limits"] as? [[String: Any]],
              let sparkLimit = additionalRateLimits.first,
              let sparkLimitName = sparkLimit["limit_name"] as? String,
              let sparkRateLimit = sparkLimit["rate_limit"] as? [String: Any],
              let sparkPrimary = sparkRateLimit["primary_window"] as? [String: Any],
              let sparkSecondary = sparkRateLimit["secondary_window"] as? [String: Any] else {
            XCTFail("additional_rate_limits[0].rate_limit.{primary_window,secondary_window} should exist")
            return
        }

        let sparkUsedPercent = sparkPrimary["used_percent"] as? Double ?? (sparkPrimary["used_percent"] as? Int).flatMap { Double($0) }
        let sparkResetAfterSeconds = sparkPrimary["reset_after_seconds"] as? Int
        let sparkSecondaryUsedPercent = sparkSecondary["used_percent"] as? Double ?? (sparkSecondary["used_percent"] as? Int).flatMap { Double($0) }
        let sparkSecondaryResetAfterSeconds = sparkSecondary["reset_after_seconds"] as? Int
        
        XCTAssertNotNil(usedPercent)
        XCTAssertNotNil(resetAfterSeconds)
        XCTAssertEqual(usedPercent, 9.0)
        XCTAssertEqual(resetAfterSeconds, 7252)
        XCTAssertEqual(sparkLimitName, "GPT-5.3-Codex-Spark")
        XCTAssertNotNil(sparkUsedPercent)
        XCTAssertNotNil(sparkResetAfterSeconds)
        XCTAssertEqual(sparkUsedPercent, 16.0)
        XCTAssertEqual(sparkResetAfterSeconds, 16711)
        XCTAssertNotNil(sparkSecondaryUsedPercent)
        XCTAssertNotNil(sparkSecondaryResetAfterSeconds)
        XCTAssertEqual(sparkSecondaryUsedPercent, 5.0)
        XCTAssertEqual(sparkSecondaryResetAfterSeconds, 603511)
    }
    
    func testProviderUsageQuotaBasedModel() {
        let usage = ProviderUsage.quotaBased(remaining: 91, entitlement: 100, overagePermitted: false)
        
        XCTAssertEqual(usage.usagePercentage, 9.0)
        XCTAssertTrue(usage.isWithinLimit)
        XCTAssertEqual(usage.remainingQuota, 91)
        XCTAssertEqual(usage.totalEntitlement, 100)
        XCTAssertNil(usage.resetTime)
    }
    
    func testProviderUsageStatusMessage() {
        let usage = ProviderUsage.quotaBased(remaining: 91, entitlement: 100, overagePermitted: false)
        
        let message = usage.statusMessage
        XCTAssertTrue(message.contains("91"))
        XCTAssertTrue(message.contains("remaining"))
    }
    
    // MARK: - CodexAuth Struct Decoding Tests

    /// Verify that ~/.codex/auth.json native format with tokens and null API key can be parsed
    func testCodexNativeAuthDecoding() throws {
        let json = """
        {
            "OPENAI_API_KEY": null,
            "tokens": {
                "access_token": "test-access-token",
                "account_id": "test-account-id",
                "id_token": "test-id-token",
                "refresh_token": "test-refresh-token"
            },
            "last_refresh": "2026-01-28T13:20:36.123Z"
        }
        """
        let data = json.data(using: .utf8)!
        let auth = try JSONDecoder().decode(CodexAuth.self, from: data)
        XCTAssertEqual(auth.tokens?.accessToken, "test-access-token")
        XCTAssertEqual(auth.tokens?.accountId, "test-account-id")
        XCTAssertEqual(auth.tokens?.idToken, "test-id-token")
        XCTAssertEqual(auth.tokens?.refreshToken, "test-refresh-token")
        XCTAssertEqual(auth.lastRefresh, "2026-01-28T13:20:36.123Z")
        XCTAssertNil(auth.openaiAPIKey)
    }

    /// Verify that CodexAuth correctly parses when OPENAI_API_KEY is set (non-null)
    func testCodexNativeAuthWithAPIKey() throws {
        let json = """
        {
            "OPENAI_API_KEY": "sk-test-key",
            "tokens": {
                "access_token": "test-access-token",
                "account_id": "test-account-id",
                "id_token": "test-id-token",
                "refresh_token": "test-refresh-token"
            },
            "last_refresh": "2026-01-28T13:20:36.123Z"
        }
        """
        let data = json.data(using: .utf8)!
        let auth = try JSONDecoder().decode(CodexAuth.self, from: data)
        XCTAssertEqual(auth.openaiAPIKey, "sk-test-key")
        XCTAssertEqual(auth.tokens?.accessToken, "test-access-token")
    }

    /// Verify that CodexAuth can parse with only the minimal required fields (tokens with access_token and account_id)
    func testCodexNativeAuthMinimalFields() throws {
        let json = """
        {
            "tokens": {
                "access_token": "test-token",
                "account_id": "test-id"
            }
        }
        """
        let data = json.data(using: .utf8)!
        let auth = try JSONDecoder().decode(CodexAuth.self, from: data)
        XCTAssertEqual(auth.tokens?.accessToken, "test-token")
        XCTAssertEqual(auth.tokens?.accountId, "test-id")
        XCTAssertNil(auth.tokens?.idToken)
        XCTAssertNil(auth.tokens?.refreshToken)
        XCTAssertNil(auth.openaiAPIKey)
        XCTAssertNil(auth.lastRefresh)
    }

    /// Verify that CodexAuth handles empty tokens object gracefully
    func testCodexNativeAuthEmptyTokens() throws {
        let json = """
        {
            "tokens": {}
        }
        """
        let data = json.data(using: .utf8)!
        let auth = try JSONDecoder().decode(CodexAuth.self, from: data)
        XCTAssertNil(auth.tokens?.accessToken)
        XCTAssertNil(auth.tokens?.accountId)
    }

    /// Verify that CodexAuth handles missing tokens key (no tokens at all)
    func testCodexNativeAuthNoTokens() throws {
        let json = """
        {
            "OPENAI_API_KEY": "sk-only-key"
        }
        """
        let data = json.data(using: .utf8)!
        let auth = try JSONDecoder().decode(CodexAuth.self, from: data)
        XCTAssertNil(auth.tokens)
        XCTAssertEqual(auth.openaiAPIKey, "sk-only-key")
    }

    func testCodexUsageURLUsesSelfServiceEndpointForExternalAPIKey() throws {
        let account = OpenAIAuthAccount(
            accessToken: "sk-clb-test",
            accountId: nil,
            externalUsageAccountId: nil,
            email: nil,
            authSource: "auth.json",
            sourceLabels: ["OpenCode (API Key)"],
            source: .opencodeAuth,
            credentialType: .apiKey
        )
        let configuration = CodexEndpointConfiguration(
            mode: .external(usageURL: URL(string: "https://codex.example.com/api/codex/usage")!),
            source: "test",
            usesOpenAIProviderBaseURL: true
        )

        let url = try provider.codexUsageURL(for: configuration, account: account)

        XCTAssertEqual(url.absoluteString, "https://codex.example.com/v1/usage")
    }

    func testCodexUsageURLPreservesURLPrefixForSelfServiceEndpoint() throws {
        let account = OpenAIAuthAccount(
            accessToken: "sk-clb-test",
            accountId: nil,
            externalUsageAccountId: nil,
            email: nil,
            authSource: "auth.json",
            sourceLabels: ["OpenCode (API Key)"],
            source: .opencodeAuth,
            credentialType: .apiKey
        )
        let configuration = CodexEndpointConfiguration(
            mode: .external(usageURL: URL(string: "https://codex.example.com/proxy/api/codex/usage")!),
            source: "test",
            usesOpenAIProviderBaseURL: false
        )

        let url = try provider.codexUsageURL(for: configuration, account: account)

        XCTAssertEqual(url.absoluteString, "https://codex.example.com/proxy/v1/usage")
    }

    func testCodexUsageURLDoesNotDoubleInjectV1ForAlreadyVersionedPath() throws {
        let account = OpenAIAuthAccount(
            accessToken: "sk-clb-test",
            accountId: nil,
            externalUsageAccountId: nil,
            email: nil,
            authSource: "auth.json",
            sourceLabels: ["OpenCode (API Key)"],
            source: .opencodeAuth,
            credentialType: .apiKey
        )
        // URL whose path ends in /v1/usage but has an extra prefix segment.
        // The old code would strip just "/usage" and append "/v1/usage", producing
        // the incorrect "/api/v1/v1/usage". The fix preserves the path as-is because
        // it already terminates with /v1/usage.
        let configuration = CodexEndpointConfiguration(
            mode: .external(usageURL: URL(string: "https://codex.example.com/api/v1/usage")!),
            source: "test",
            usesOpenAIProviderBaseURL: true
        )

        let url = try provider.codexUsageURL(for: configuration, account: account)

        XCTAssertEqual(url.absoluteString, "https://codex.example.com/api/v1/usage")
        XCTAssertFalse(url.path.contains("/v1/v1"), "Path must not contain a double /v1 injection")
    }

    func testCodexUsageURLPreservesAlreadySelfServiceEndpoint() throws {
        let account = OpenAIAuthAccount(
            accessToken: "sk-clb-test",
            accountId: nil,
            externalUsageAccountId: nil,
            email: nil,
            authSource: "auth.json",
            sourceLabels: ["OpenCode (API Key)"],
            source: .opencodeAuth,
            credentialType: .apiKey
        )
        let configuration = CodexEndpointConfiguration(
            mode: .external(usageURL: URL(string: "https://codex.example.com/v1/usage")!),
            source: "test",
            usesOpenAIProviderBaseURL: true
        )

        let url = try provider.codexUsageURL(for: configuration, account: account)

        XCTAssertEqual(url.absoluteString, "https://codex.example.com/v1/usage")
    }

    func testCodexUsageURLRejectsDirectChatGPTModeForAPIKey() {
        let account = OpenAIAuthAccount(
            accessToken: "sk-clb-test",
            accountId: nil,
            externalUsageAccountId: nil,
            email: nil,
            authSource: "auth.json",
            sourceLabels: ["OpenCode (API Key)"],
            source: .opencodeAuth,
            credentialType: .apiKey
        )
        let configuration = CodexEndpointConfiguration(
            mode: .directChatGPT,
            source: "test",
            usesOpenAIProviderBaseURL: false
        )

        XCTAssertThrowsError(try provider.codexUsageURL(for: configuration, account: account)) { error in
            guard case let ProviderError.authenticationFailed(message) = error else {
                return XCTFail("Expected authenticationFailed, got \(error)")
            }
            XCTAssertEqual(message, "Codex API key requires an external codex-lb endpoint")
        }
    }

    func testCodexRequestAccountIDOmittedForAPIKeySelfService() {
        let account = OpenAIAuthAccount(
            accessToken: "sk-clb-test",
            accountId: "should-not-be-used",
            externalUsageAccountId: "chatgpt-account-id",
            email: nil,
            authSource: "auth.json",
            sourceLabels: ["OpenCode (API Key)"],
            source: .opencodeAuth,
            credentialType: .apiKey
        )

        let accountID = provider.codexRequestAccountID(
            for: account,
            endpointMode: .external(usageURL: URL(string: "https://codex.example.com/api/codex/usage")!)
        )

        XCTAssertNil(accountID)
    }

    func testDecodeUsagePayloadMapsSelfServiceLimitsToCodexWindows() throws {
        let json = """
        {
          "request_count": 321,
          "total_tokens": 654321,
          "cached_input_tokens": 12345,
          "total_cost_usd": 11.75,
          "limits": [
            {
              "limit_type": "requests",
              "limit_window": "5h",
              "max_value": 200,
              "current_value": 50,
              "remaining_value": 150,
              "model_filter": null,
              "reset_at": "2026-04-02T12:00:00Z"
            },
            {
              "limit_type": "requests",
              "limit_window": "7d",
              "max_value": 1000,
              "current_value": 300,
              "remaining_value": 700,
              "model_filter": null,
              "reset_at": "2026-04-09T12:00:00Z"
            },
            {
              "limit_type": "requests",
              "limit_window": "5h",
              "max_value": 400,
              "current_value": 40,
              "remaining_value": 360,
              "model_filter": "gpt-5.3-codex-spark",
              "reset_at": "2026-04-02T13:00:00Z"
            },
            {
              "limit_type": "requests",
              "limit_window": "7d",
              "max_value": 1400,
              "current_value": 140,
              "remaining_value": 1260,
              "model_filter": "gpt-5.3-codex-spark",
              "reset_at": "2026-04-09T13:00:00Z"
            }
          ]
        }
        """
        let account = OpenAIAuthAccount(
            accessToken: "sk-clb-test",
            accountId: nil,
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: "auth.json",
            sourceLabels: ["OpenCode (API Key)"],
            source: .opencodeAuth,
            credentialType: .apiKey
        )
        let configuration = CodexEndpointConfiguration(
            mode: .external(usageURL: URL(string: "https://codex.example.com/api/codex/usage")!),
            source: "test",
            usesOpenAIProviderBaseURL: true
        )

        let payload = try provider.decodeUsagePayload(
            data: XCTUnwrap(json.data(using: .utf8)),
            account: account,
            endpointConfiguration: configuration
        )

        XCTAssertEqual(payload.usage.usagePercentage, 25.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(payload.details.dailyUsage), 25.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(payload.details.secondaryUsage), 30.0, accuracy: 0.001)
        XCTAssertEqual(payload.details.codexPrimaryWindowLabel, "5h")
        XCTAssertEqual(payload.details.codexSecondaryWindowLabel, "Weekly")
        XCTAssertEqual(payload.details.codexPrimaryWindowHours, 5)
        XCTAssertEqual(payload.details.codexSecondaryWindowHours, 168)
        XCTAssertEqual(try XCTUnwrap(payload.details.sparkUsage), 10.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(payload.details.sparkSecondaryUsage), 10.0, accuracy: 0.001)
        XCTAssertEqual(payload.details.sparkWindowLabel, "Gpt 5.3 Codex Spark")
        XCTAssertEqual(payload.details.sparkPrimaryWindowLabel, "5h")
        XCTAssertEqual(payload.details.sparkSecondaryWindowLabel, "Weekly")
        XCTAssertEqual(try XCTUnwrap(payload.details.monthlyCost), 11.75, accuracy: 0.001)
    }

    func testDecodeUsagePayloadDerivesStandardWindowLabelsFromLimitSeconds() throws {
        let json = """
        {
          "plan_type": "plus",
          "rate_limit": {
            "primary_window": {
              "used_percent": 20,
              "limit_window_seconds": 21600,
              "reset_after_seconds": 3600
            },
            "secondary_window": {
              "used_percent": 35,
              "limit_window_seconds": 1209600,
              "reset_after_seconds": 86400
            },
            "spark_primary_window": {
              "used_percent": 10,
              "limit_window_seconds": 43200,
              "reset_after_seconds": 1800
            },
            "spark_secondary_window": {
              "used_percent": 12,
              "limit_window_seconds": 2419200,
              "reset_after_seconds": 7200
            }
          }
        }
        """
        let account = OpenAIAuthAccount(
            accessToken: "oauth-token",
            accountId: "account-id",
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: "auth.json",
            sourceLabels: ["Codex Auth"],
            source: .codexAuth,
            credentialType: .oauthBearer
        )
        let configuration = CodexEndpointConfiguration(
            mode: .directChatGPT,
            source: "test",
            usesOpenAIProviderBaseURL: false
        )

        let payload = try provider.decodeUsagePayload(
            data: XCTUnwrap(json.data(using: .utf8)),
            account: account,
            endpointConfiguration: configuration
        )

        XCTAssertEqual(payload.details.codexPrimaryWindowLabel, "6h")
        XCTAssertEqual(payload.details.codexPrimaryWindowHours, 6)
        XCTAssertEqual(payload.details.codexSecondaryWindowLabel, "336h")
        XCTAssertEqual(payload.details.codexSecondaryWindowHours, 336)
        XCTAssertEqual(payload.details.sparkPrimaryWindowLabel, "12h")
        XCTAssertEqual(payload.details.sparkPrimaryWindowHours, 12)
        XCTAssertEqual(payload.details.sparkSecondaryWindowLabel, "672h")
        XCTAssertEqual(payload.details.sparkSecondaryWindowHours, 672)
    }

    func testDecodeUsagePayloadLabelsThirtyDayWindowAsMonthly() throws {
        let json = """
        {
          "plan_type": "plus",
          "rate_limit": {
            "primary_window": {
              "used_percent": 12,
              "limit_window_seconds": 18000,
              "reset_after_seconds": 3600
            },
            "secondary_window": {
              "used_percent": 35,
              "limit_window_seconds": 2592000,
              "reset_after_seconds": 86400
            }
          }
        }
        """
        let account = OpenAIAuthAccount(
            accessToken: "oauth-token",
            accountId: "account-id",
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: "auth.json",
            sourceLabels: ["Codex Auth"],
            source: .codexAuth,
            credentialType: .oauthBearer
        )
        let configuration = CodexEndpointConfiguration(
            mode: .directChatGPT,
            source: "test",
            usesOpenAIProviderBaseURL: false
        )

        let payload = try provider.decodeUsagePayload(
            data: XCTUnwrap(json.data(using: .utf8)),
            account: account,
            endpointConfiguration: configuration
        )

        XCTAssertEqual(payload.details.codexSecondaryWindowLabel, "Monthly")
        XCTAssertEqual(payload.details.codexSecondaryWindowHours, 720)
    }

    func testDecodeUsagePayloadLabelsTwentyNineDayWindowInHours() throws {
        let json = """
        {
          "plan_type": "plus",
          "rate_limit": {
            "primary_window": {
              "used_percent": 12,
              "limit_window_seconds": 18000,
              "reset_after_seconds": 3600
            },
            "secondary_window": {
              "used_percent": 35,
              "limit_window_seconds": 2505600,
              "reset_after_seconds": 86400
            }
          }
        }
        """
        let account = OpenAIAuthAccount(
            accessToken: "oauth-token",
            accountId: "account-id",
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: "auth.json",
            sourceLabels: ["Codex Auth"],
            source: .codexAuth,
            credentialType: .oauthBearer
        )
        let configuration = CodexEndpointConfiguration(
            mode: .directChatGPT,
            source: "test",
            usesOpenAIProviderBaseURL: false
        )

        let payload = try provider.decodeUsagePayload(
            data: XCTUnwrap(json.data(using: .utf8)),
            account: account,
            endpointConfiguration: configuration
        )

        XCTAssertEqual(payload.details.codexSecondaryWindowLabel, "696h")
        XCTAssertEqual(payload.details.codexSecondaryWindowHours, 696)
    }

    func testDecodeUsagePayloadThrowsWhenRateLimitHasNoBaseWindow() throws {
        let json = """
        {
          "plan_type": "plus",
          "rate_limit": {
            "primary_window_spark": {
              "used_percent": 5,
              "limit_window_seconds": 18000
            }
          }
        }
        """
        let account = OpenAIAuthAccount(
            accessToken: "oauth-token",
            accountId: "account-id",
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: "auth.json",
            sourceLabels: ["Codex Auth"],
            source: .codexAuth,
            credentialType: .oauthBearer
        )
        let configuration = CodexEndpointConfiguration(
            mode: .directChatGPT,
            source: "test",
            usesOpenAIProviderBaseURL: false
        )

        XCTAssertThrowsError(
            try provider.decodeUsagePayload(
                data: XCTUnwrap(json.data(using: .utf8)),
                account: account,
                endpointConfiguration: configuration
            )
        ) { error in
            guard case ProviderError.decodingError(let message) = error else {
                return XCTFail("Expected decodingError, got \(error)")
            }
            XCTAssertTrue(message.contains("Missing rate-limit window"))
            XCTAssertTrue(message.contains("user@example.com"))
            XCTAssertTrue(message.contains("auth.json"))
        }
    }

    func testDecodeUsagePayloadHandlesMissingLimitsKeyGracefully() throws {
        let json = """
        {
          "request_count": 100,
          "total_cost_usd": 5.0
        }
        """
        let account = OpenAIAuthAccount(
            accessToken: "sk-clb-test",
            accountId: nil,
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: "auth.json",
            sourceLabels: ["OpenCode (API Key)"],
            source: .opencodeAuth,
            credentialType: .apiKey
        )
        let configuration = CodexEndpointConfiguration(
            mode: .external(usageURL: URL(string: "https://codex.example.com/api/codex/usage")!),
            source: "test",
            usesOpenAIProviderBaseURL: true
        )

        let payload = try provider.decodeUsagePayload(
            data: XCTUnwrap(json.data(using: .utf8)),
            account: account,
            endpointConfiguration: configuration
        )

        // No limits → no used percentage; provider shows 0% used (100 remaining)
        XCTAssertEqual(payload.usage.remainingQuota, 100)
        XCTAssertEqual(try XCTUnwrap(payload.details.monthlyCost), 5.0, accuracy: 0.001)
    }

    // MARK: - Expired Credential Surfacing

    func testApiErrorReasonPrefersNestedErrorCode() {
        let json = """
        {"error":{"message":"Provided authentication token is expired. Please try signing in again.",\
        "type":"invalid_request_error","code":"token_expired"},"status":401}
        """

        XCTAssertEqual(CodexProvider.apiErrorReason(from: Data(json.utf8)), "token_expired")
    }

    func testApiErrorReasonReadsFlatErrorCode() {
        let json = """
        {"code":"token_expired","message":"Provided authentication token is expired."}
        """

        XCTAssertEqual(CodexProvider.apiErrorReason(from: Data(json.utf8)), "token_expired")
    }

    func testApiErrorReasonFallsBackToMessage() {
        let json = """
        {"error":{"message":"Usage endpoint is unavailable"}}
        """

        XCTAssertEqual(CodexProvider.apiErrorReason(from: Data(json.utf8)), "Usage endpoint is unavailable")
    }

    func testApiErrorReasonReturnsNilForUnusableBody() {
        XCTAssertNil(CodexProvider.apiErrorReason(from: Data("<html>gateway</html>".utf8)))
        XCTAssertNil(CodexProvider.apiErrorReason(from: Data()))
    }

    func testSurfacedErrorMarksExpiredTokenAsActionableAuthFailure() {
        let failures = [
            "/Users/test/.codex/auth.json: Network error: HTTP 401 token_expired"
        ]

        guard case .authenticationFailed(let message) = CodexProvider.surfacedError(forFailures: failures) else {
            return XCTFail("Expected authenticationFailed, got \(CodexProvider.surfacedError(forFailures: failures))")
        }

        XCTAssertTrue(message.lowercased().contains("token expired"))
        XCTAssertTrue(message.contains("codex login"))
        XCTAssertTrue(ProviderDisplayPolicy.isTokenExpiredError(message))
    }

    func testSurfacedErrorKeepsFailureCauseWhenNotAuthentication() {
        let failures = [
            "/Users/test/.codex/auth.json: Network error: HTTP 503 upstream_unavailable"
        ]

        guard case .providerError(let message) = CodexProvider.surfacedError(forFailures: failures) else {
            return XCTFail("Expected providerError, got \(CodexProvider.surfacedError(forFailures: failures))")
        }

        XCTAssertTrue(message.contains("HTTP 503"))
        XCTAssertFalse(ProviderDisplayPolicy.isTokenExpiredError(message))
    }

    func testSurfacedErrorWithoutFailuresStaysGeneric() {
        guard case .providerError(let message) = CodexProvider.surfacedError(forFailures: []) else {
            return XCTFail("Expected providerError for an empty failure list")
        }

        XCTAssertEqual(message, "All Codex account fetches failed")
    }

    func testSurfacedErrorTruncatesLongFailureDetail() {
        let failures = (1...5).map { index in
            "/Users/test/.codex/auth.json: Network error: HTTP 500 reason-\(index) \(String(repeating: "x", count: 120))"
        }

        guard case .providerError(let message) = CodexProvider.surfacedError(forFailures: failures) else {
            return XCTFail("Expected providerError")
        }

        XCTAssertTrue(message.hasSuffix("..."))
        XCTAssertLessThanOrEqual(message.count, 220)
    }

    // MARK: - Native Codex Refresh-and-Retry (source: .codexAuth, ~/.codex/auth.json)

    private func makeStubbedSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeTemporaryCodexAuthFile(contents: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-native-retry-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("auth.json", isDirectory: false)
        try contents.write(to: fileURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        return fileURL
    }

    private func removeTemporaryAuthDirectory(_ fileURL: URL) {
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
    }

    private static let nativeCodexAuthFixture = """
    {
      "OPENAI_API_KEY": null,
      "last_refresh": "2026-01-01T00:00:00.000000Z",
      "tokens": {
        "access_token": "old-access-token",
        "account_id": "acct_test",
        "id_token": "old-id-token",
        "refresh_token": "old-refresh-token"
      }
    }
    """

    private func makeNativeCodexAccount(expiresAt: Date?, authSource: String) -> OpenAIAuthAccount {
        OpenAIAuthAccount(
            accessToken: "old-access-token",
            accountId: "acct_test",
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: authSource,
            sourceLabels: ["Codex"],
            source: .codexAuth,
            credentialType: .oauthBearer,
            refreshToken: "old-refresh-token",
            expiresAt: expiresAt,
            idToken: "old-id-token"
        )
    }

    private func stubbedResponse(_ url: URL, statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
    }

    private func refreshResponseData() -> Data {
        Data("""
        {"access_token":"new-access-token","refresh_token":"new-refresh-token","id_token":"new-id-token","expires_in":3600}
        """.utf8)
    }

    private func codexUsageResponseData() -> Data {
        // Minimal standard (direct ChatGPT) usage response, same shape the
        // decodeUsagePayload unit tests use for oauthBearer accounts.
        Data("""
        {
          "plan_type": "pro",
          "rate_limit": {
            "primary_window": {"used_percent": 10, "reset_after_seconds": 3600},
            "secondary_window": {"used_percent": 5, "reset_after_seconds": 7200}
          }
        }
        """.utf8)
    }

    func testFetchUsageForAccountRetriesNativeCodexOnceAfter401Refresh() async throws {
        let fileURL = try makeTemporaryCodexAuthFile(contents: Self.nativeCodexAuthFixture)
        defer { removeTemporaryAuthDirectory(fileURL) }

        StubURLProtocol.requestHandler = { request in
            guard let url = request.url else {
                throw URLError(.badURL)
            }
            if url.host == "auth.openai.com" {
                StubURLProtocol.refreshRequests.append(request)
                return (self.stubbedResponse(url, statusCode: 200), self.refreshResponseData())
            }
            // Usage endpoint (direct ChatGPT host or external codex-lb host).
            StubURLProtocol.usageRequests.append(request)
            if StubURLProtocol.usageRequests.count == 1 {
                let body = "{\"error\":{\"message\":\"token_expired\"}}"
                return (self.stubbedResponse(url, statusCode: 401), Data(body.utf8))
            }
            return (self.stubbedResponse(url, statusCode: 200), self.codexUsageResponseData())
        }

        let stubbedProvider = CodexProvider(tokenManager: .shared, session: makeStubbedSession())
        // Token still valid: the proactive gate must NOT fire; only the 401 triggers refresh.
        let account = makeNativeCodexAccount(expiresAt: Date().addingTimeInterval(3600), authSource: fileURL.path)

        let candidate = try await stubbedProvider.fetchUsageForAccount(account)

        XCTAssertEqual(candidate.accountId, "acct_test")
        XCTAssertEqual(StubURLProtocol.refreshRequests.count, 1, "Exactly one refresh must happen (no loop)")
        XCTAssertEqual(StubURLProtocol.usageRequests.count, 2, "Initial request plus a single retry")
        XCTAssertEqual(
            StubURLProtocol.usageRequests.first?.value(forHTTPHeaderField: "Authorization"),
            "Bearer old-access-token",
            "First attempt must use the pre-refresh token"
        )
        XCTAssertEqual(
            StubURLProtocol.usageRequests.last?.value(forHTTPHeaderField: "Authorization"),
            "Bearer new-access-token",
            "Retry must use the rotated token"
        )

        // Rotated tokens must be written back to the native auth.json fixture.
        let data = try Data(contentsOf: fileURL)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tokens = try XCTUnwrap(root["tokens"] as? [String: Any])
        XCTAssertEqual(tokens["access_token"] as? String, "new-access-token")
        XCTAssertEqual(tokens["refresh_token"] as? String, "new-refresh-token")
    }

    func testFetchUsageForAccountRefreshesExpiredNativeCodexTokenProactively() async throws {
        let fileURL = try makeTemporaryCodexAuthFile(contents: Self.nativeCodexAuthFixture)
        defer { removeTemporaryAuthDirectory(fileURL) }

        StubURLProtocol.requestHandler = { request in
            guard let url = request.url else {
                throw URLError(.badURL)
            }
            if url.host == "auth.openai.com" {
                StubURLProtocol.refreshRequests.append(request)
                return (self.stubbedResponse(url, statusCode: 200), self.refreshResponseData())
            }
            StubURLProtocol.usageRequests.append(request)
            return (self.stubbedResponse(url, statusCode: 200), self.codexUsageResponseData())
        }

        let stubbedProvider = CodexProvider(tokenManager: .shared, session: makeStubbedSession())
        let account = makeNativeCodexAccount(expiresAt: Date().addingTimeInterval(-3600), authSource: fileURL.path)

        let candidate = try await stubbedProvider.fetchUsageForAccount(account)

        XCTAssertEqual(StubURLProtocol.refreshRequests.count, 1)
        XCTAssertEqual(StubURLProtocol.usageRequests.count, 1, "No 401 expected after proactive refresh")
        XCTAssertEqual(
            StubURLProtocol.usageRequests.first?.value(forHTTPHeaderField: "Authorization"),
            "Bearer new-access-token",
            "Usage request must already use the rotated token"
        )
        XCTAssertNotNil(candidate)

        let data = try Data(contentsOf: fileURL)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tokens = try XCTUnwrap(root["tokens"] as? [String: Any])
        XCTAssertEqual(tokens["access_token"] as? String, "new-access-token")
    }

    func testFetchUsageForAccountDoesNotRetryNativeAccountWithoutRefreshToken() async throws {
        let fileURL = try makeTemporaryCodexAuthFile(contents: Self.nativeCodexAuthFixture)
        defer { removeTemporaryAuthDirectory(fileURL) }

        StubURLProtocol.requestHandler = { request in
            guard let url = request.url else {
                throw URLError(.badURL)
            }
            if url.host == "auth.openai.com" {
                StubURLProtocol.refreshRequests.append(request)
                return (self.stubbedResponse(url, statusCode: 200), self.refreshResponseData())
            }
            StubURLProtocol.usageRequests.append(request)
            let body = "{\"error\":{\"message\":\"token_expired\"}}"
            return (self.stubbedResponse(url, statusCode: 401), Data(body.utf8))
        }

        let stubbedProvider = CodexProvider(tokenManager: .shared, session: makeStubbedSession())
        var account = makeNativeCodexAccount(expiresAt: Date().addingTimeInterval(3600), authSource: fileURL.path)
        account = OpenAIAuthAccount(
            accessToken: account.accessToken,
            accountId: account.accountId,
            externalUsageAccountId: account.externalUsageAccountId,
            email: account.email,
            authSource: account.authSource,
            sourceLabels: account.sourceLabels,
            source: account.source,
            credentialType: account.credentialType,
            refreshToken: nil,
            expiresAt: account.expiresAt,
            idToken: account.idToken
        )

        do {
            _ = try await stubbedProvider.fetchUsageForAccount(account)
            XCTFail("Expected the 401 to propagate for a non-refreshable account")
        } catch {
            guard case ProviderError.networkError(let message) = error,
                  message.contains("HTTP 401") else {
                XCTFail("Expected the original HTTP 401 error, got \(error)")
                return
            }
        }

        XCTAssertEqual(StubURLProtocol.refreshRequests.count, 0, "No refresh without a refresh token")
        XCTAssertEqual(StubURLProtocol.usageRequests.count, 1, "No retry without a refresh token")
    }

    private func loadFixture(named: String) throws -> Any {
        let testBundle = Bundle(for: type(of: self))
        
        guard let url = testBundle.url(forResource: named, withExtension: "json") else {
            throw NSError(domain: "FixtureError", code: 1, userInfo: [NSLocalizedDescriptionKey: "Fixture file not found: \(named)"])
        }
        
        let data = try Data(contentsOf: url)
        let json = try JSONSerialization.jsonObject(with: data, options: [])
        return json
    }
}
