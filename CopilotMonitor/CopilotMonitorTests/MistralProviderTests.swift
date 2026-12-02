import Foundation
import XCTest
@testable import OpenCode_Bar

final class MistralProviderTests: XCTestCase {
    private final class MockURLProtocol: URLProtocol {
        static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

        /// Endpoint paths seen by the protocol. The concurrent fetch fans out to
        /// child tasks, so access is serialized with a lock.
        private static let recordedLock = NSLock()
        private static var recordedPaths: [String] = []

        static func record(path: String) {
            recordedLock.lock()
            recordedPaths.append(path)
            recordedLock.unlock()
        }

        static func snapshotRecordedPaths() -> [String] {
            recordedLock.lock()
            defer { recordedLock.unlock() }
            return recordedPaths
        }

        static func reset() {
            recordedLock.lock()
            recordedPaths = []
            recordedLock.unlock()
        }

        override static func canInit(with request: URLRequest) -> Bool {
            true
        }

        override static func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            if let url = request.url {
                MockURLProtocol.record(path: url.path)
            }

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

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override func tearDown() {
        MockURLProtocol.requestHandler = nil
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeProvider(
        budgetStatusCode: Int = 200,
        budgetBody: String,
        subscriptionStatusCode: Int = 200,
        subscriptionBody: String = #"{"plan_name":"Pro"}"#,
        userInfoStatusCode: Int = 200,
        userInfoBody: String = #"{"id":"user-1","email":"dev@example.com"}"#
    ) -> MistralProvider {
        let provider = MistralProvider(
            tokenManager: .shared,
            session: makeSession(),
            apiKey: "sk-test-mistral"
        )

        MockURLProtocol.requestHandler = { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "sk-test-mistral")

            let statusCode: Int
            let body: String
            switch url.absoluteString {
            case "https://api.mistral.ai/v1/billing/budget":
                statusCode = budgetStatusCode
                body = budgetBody
            case "https://api.mistral.ai/v1/billing/subscription":
                statusCode = subscriptionStatusCode
                body = subscriptionBody
            case "https://api.mistral.ai/v1/users/me":
                statusCode = userInfoStatusCode
                body = userInfoBody
            default:
                XCTFail("Unexpected Mistral endpoint: \(url.absoluteString)")
                statusCode = 500
                body = ""
            }

            let response = try XCTUnwrap(HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: nil
            ))
            return (response, Data(body.utf8))
        }

        return provider
    }

    private let budgetJSON = #"""
    {
      "api_budget": {
        "usage_percentage": 42.5,
        "initial_budget": 300,
        "currency": "EUR",
        "reset_at": "2026-08-01T00:00:00Z"
      },
      "vibe_budget": {
        "usage_percentage": 10,
        "initial_budget": 100,
        "currency": "EUR",
        "reset_at": "2026-09-01T00:00:00Z"
      }
    }
    """#

    func testProviderIdentifierIsMistral() {
        XCTAssertEqual(MistralProvider().identifier, .mistral)
    }

    func testProviderTypeIsQuotaBased() {
        XCTAssertEqual(MistralProvider().type, .quotaBased)
    }

    func testFetchReturnsQuotaAndBudgetDetails() async throws {
        let result = try await makeProvider(budgetBody: budgetJSON).fetch()

        guard case .quotaBased(let remaining, let entitlement, _) = result.usage else {
            return XCTFail("Expected quota-based usage")
        }
        // The Vibe budget is the primary quota, so the reported remaining
        // percentage comes from it (10% used -> 90% remaining).
        XCTAssertEqual(remaining, 90)
        XCTAssertEqual(entitlement, 100)

        let details = try XCTUnwrap(result.details)
        XCTAssertEqual(details.mistralPrimaryBudgetLabel, "Vibe Budget")
        XCTAssertEqual(details.monthlyUsage, 10)
        XCTAssertEqual(details.limit, 100)
        XCTAssertEqual(details.limitRemaining, 90)
        XCTAssertEqual(details.balanceCurrency, "EUR")
        XCTAssertEqual(details.secondaryUsage, 42.5)
        XCTAssertEqual(details.mistralAPIBudgetLimit, 300)
        XCTAssertNotNil(details.primaryReset)
        XCTAssertNotNil(details.secondaryReset)
    }

    func testFetchAcceptsNumericStrings() async throws {
        let stringAmountsJSON = #"""
        {
          "api_budget": {
            "usage_percentage": "42.5",
            "initial_budget": "300",
            "currency": "EUR"
          }
        }
        """#

        let result = try await makeProvider(budgetBody: stringAmountsJSON).fetch()
        let details = try XCTUnwrap(result.details)

        XCTAssertEqual(details.monthlyUsage, 127.5)
        XCTAssertEqual(details.limit, 300)
        XCTAssertEqual(details.mistralPrimaryBudgetLabel, "API Budget")
        XCTAssertNil(details.secondaryUsage)
    }

    func testFetchFallsBackToAPIBudgetWhenVibeBudgetIsMissing() async throws {
        let response = #"{"api_budget":{"usage_percentage":25,"initial_budget":40,"currency":"USD"}}"#
        let result = try await makeProvider(budgetBody: response).fetch()

        guard case .quotaBased(let remaining, _, _) = result.usage else {
            return XCTFail("Expected quota-based usage")
        }
        XCTAssertEqual(remaining, 75)

        let details = try XCTUnwrap(result.details)
        XCTAssertEqual(details.mistralPrimaryBudgetLabel, "API Budget")
        XCTAssertEqual(details.limit, 40)
        XCTAssertNil(details.secondaryUsage)
    }

    func testFetchMapsHTTP401ToAuthenticationFailure() async throws {
        try await assertAuthenticationFailure(statusCode: 401)
    }

    func testFetchMapsHTTP403ToAuthenticationFailure() async throws {
        try await assertAuthenticationFailure(statusCode: 403)
    }

    func testFetchRejectsBudgetResponseWithoutAnyBudget() async throws {
        let response = #"{"usage_percentage":10,"initial_budget":100}"#
        let provider = makeProvider(budgetBody: response)

        do {
            _ = try await provider.fetch()
            XCTFail("Expected decodingError when both budgets are missing")
        } catch let error as ProviderError {
            guard case .decodingError = error else {
                return XCTFail("Expected decodingError, got \(error)")
            }
        }
    }

    func testSubscriptionFailureDoesNotDiscardBudgetResult() async throws {
        let result = try await makeProvider(
            budgetBody: budgetJSON,
            subscriptionStatusCode: 500,
            subscriptionBody: ""
        ).fetch()

        XCTAssertNotNil(result.details)
        XCTAssertNil(result.details?.planType)
    }

    func testFetchPopulatesAccountEmail() async throws {
        let result = try await makeProvider(budgetBody: budgetJSON).fetch()

        XCTAssertEqual(result.details?.email, "dev@example.com")
    }

    func testUserInfoFailureDoesNotDiscardBudgetResult() async throws {
        let result = try await makeProvider(
            budgetBody: budgetJSON,
            userInfoStatusCode: 500,
            userInfoBody: ""
        ).fetch()

        XCTAssertNotNil(result.details)
        XCTAssertNil(result.details?.email)
        XCTAssertEqual(result.details?.limit, 100)
    }

    /// Mirrors the live `GET /v1/billing/budget` payload: the Vibe fields are
    /// also duplicated as legacy top-level keys. Those must not disturb decoding
    /// nor the primary/secondary window selection.
    private let liveBudgetJSON = #"""
    {
      "vibe_budget": {
        "usage_percentage": 1.0148,
        "initial_budget": 150.0,
        "currency": "USD",
        "reset_at": "2027-01-01T00:00:00Z",
        "payg_enabled": false
      },
      "api_budget": {
        "usage_percentage": 90.04,
        "initial_budget": 15.0,
        "currency": "USD",
        "reset_at": "2026-12-06T00:00:00Z",
        "payg_enabled": false
      },
      "usage_percentage": 1.0148,
      "initial_budget": 150.0,
      "currency": "USD",
      "reset_at": "2027-01-01T00:00:00Z",
      "payg_enabled": false
    }
    """#

    func testFetchDecodesLiveBudgetPayloadWithLegacyTopLevelFields() async throws {
        let provider = makeProvider(
            budgetBody: liveBudgetJSON,
            subscriptionBody: #"{"plan_name":"EDU","payg_enabled":false,"vibe_payg_enabled":false,"enterprise":false}"#,
            userInfoBody: #"{"id":"user-9","email":"dev@edu.example","organization":{"id":"org-1","name":"Edu"}}"#
        )
        let result = try await provider.fetch()

        guard case .quotaBased(let remaining, let entitlement, let overagePermitted) = result.usage else {
            return XCTFail("Expected quota-based usage")
        }
        // 1.0148% of the Vibe budget is used, so 99% remains.
        XCTAssertEqual(remaining, 99)
        XCTAssertEqual(entitlement, 100)
        XCTAssertFalse(overagePermitted)

        let details = try XCTUnwrap(result.details)
        XCTAssertEqual(details.mistralPrimaryBudgetLabel, "Vibe Budget")
        XCTAssertEqual(details.planType, "EDU")
        XCTAssertEqual(details.balanceCurrency, "USD")
        XCTAssertEqual(details.mistralAPIBudgetLimit, 15)
        XCTAssertEqual(try XCTUnwrap(details.limit), 150)
        XCTAssertEqual(try XCTUnwrap(details.monthlyUsage), 1.5222, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(details.limitRemaining), 148.4778, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(details.secondaryUsage), 90.04, accuracy: 0.0001)
        XCTAssertEqual(details.email, "dev@edu.example")
        XCTAssertNotNil(details.primaryReset)
        XCTAssertNotNil(details.secondaryReset)
        XCTAssertEqual(details.authUsageSummary, "Plan: EDU · Included budget only")
    }

    func testConcurrentFetchStillPrefersVibeAsPrimaryAndAPIToSecondary() async throws {
        let result = try await makeProvider(budgetBody: budgetJSON).fetch()

        guard case .quotaBased(let remaining, _, _) = result.usage else {
            return XCTFail("Expected quota-based usage")
        }
        let details = try XCTUnwrap(result.details)

        // Primary window is Vibe (10% used -> 90% remaining), secondary is API.
        XCTAssertEqual(remaining, 90)
        XCTAssertEqual(details.mistralPrimaryBudgetLabel, "Vibe Budget")
        XCTAssertEqual(details.limit, 100)
        XCTAssertEqual(details.secondaryUsage, 42.5)
        XCTAssertEqual(details.mistralAPIBudgetLimit, 300)
    }

    func testConcurrentFetchIssuesAllThreeEndpointsInOnePass() async throws {
        _ = try await makeProvider(budgetBody: budgetJSON).fetch()

        // Each endpoint is requested exactly once; the budget call is not
        // serialized behind the two best-effort calls anymore.
        XCTAssertEqual(
            Set(MockURLProtocol.snapshotRecordedPaths()),
            ["/v1/billing/budget", "/v1/billing/subscription", "/v1/users/me"]
        )
        XCTAssertEqual(MockURLProtocol.snapshotRecordedPaths().count, 3)
    }

    func testSubscriptionDecodeFailureDoesNotDiscardBudgetResult() async throws {
        let result = try await makeProvider(
            budgetBody: budgetJSON,
            subscriptionBody: "<html>gateway error</html>"
        ).fetch()

        let details = try XCTUnwrap(result.details)
        XCTAssertNil(details.planType)
        XCTAssertEqual(details.mistralPrimaryBudgetLabel, "Vibe Budget")
        XCTAssertEqual(details.limit, 100)
        XCTAssertEqual(details.secondaryUsage, 42.5)
    }

    func testUserInfoDecodeFailureDoesNotDiscardBudgetResult() async throws {
        let result = try await makeProvider(
            budgetBody: budgetJSON,
            userInfoBody: "not-json"
        ).fetch()

        let details = try XCTUnwrap(result.details)
        XCTAssertNil(details.email)
        XCTAssertEqual(details.mistralPrimaryBudgetLabel, "Vibe Budget")
        XCTAssertEqual(details.limit, 100)
    }

    func testBudgetFailureStillThrowsWhileOtherEndpointsWereStarted() async throws {
        do {
            _ = try await makeProvider(
                budgetStatusCode: 500,
                budgetBody: #"{"message":"upstream failure"}"#
            ).fetch()
            XCTFail("Expected networkError when the budget request fails")
        } catch let error as ProviderError {
            guard case .networkError = error else {
                return XCTFail("Expected networkError, got \(error)")
            }
        }
    }

    func testCacheThrottlingValues() {
        let provider = MistralProvider()

        // Repeated refresh cycles inside the window reuse the cached result.
        XCTAssertEqual(provider.minimumFetchInterval, 60)
        // A transient failure keeps the last good numbers visible.
        XCTAssertTrue(provider.allowsCachedResultOnFetchFailure)
    }

    private func assertAuthenticationFailure(statusCode: Int) async throws {
        do {
            _ = try await makeProvider(budgetStatusCode: statusCode, budgetBody: budgetJSON).fetch()
            XCTFail("Expected authenticationFailed for HTTP \(statusCode)")
        } catch let error as ProviderError {
            guard case .authenticationFailed = error else {
                return XCTFail("Expected authenticationFailed, got \(error)")
            }
        }
    }
}
