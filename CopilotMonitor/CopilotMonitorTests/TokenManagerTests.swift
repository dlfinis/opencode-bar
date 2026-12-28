import XCTest
@testable import OpenCode_Bar

final class TokenManagerTests: XCTestCase {
    func testGeminiProjectPolicyPrefersConfiguredProject() {
        XCTAssertEqual(
            GeminiProjectPolicy.resolve(primary: "configured-project", fallback: "managed-project"),
            "configured-project"
        )
    }

    func testGeminiProjectPolicyUsesManagedProjectFallback() {
        XCTAssertEqual(
            GeminiProjectPolicy.resolve(primary: "", fallback: "managed-project"),
            "managed-project"
        )
    }

    func testGeminiProjectPolicyUsesDefaultWhenProjectIsMissing() {
        XCTAssertEqual(GeminiProjectPolicy.resolve(primary: nil), "default")
    }

    func testGeminiStandaloneProjectPolicyUsesDefaultWhenMetadataIsMissing() {
        XCTAssertEqual(
            GeminiProjectPolicy.resolveStandalone(
                projectId: nil,
                quotaProjectId: nil,
                environmentProjectId: nil
            ),
            "default"
        )
    }

    func testGeminiStandaloneProjectPolicyPrefersEnvironmentBeforeDefault() {
        XCTAssertEqual(
            GeminiProjectPolicy.resolveStandalone(
                projectId: nil,
                quotaProjectId: nil,
                environmentProjectId: "environment-project"
            ),
            "environment-project"
        )
    }

    private func makeTestJWT(payload: String) -> String {
        func encode(_ string: String) -> String {
            Data(string.utf8)
                .base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }

        let header = #"{"alg":"RS256","typ":"JWT"}"#
        return "\(encode(header)).\(encode(payload)).signature"
    }

    func testCodexEndpointConfigurationDefaultsToChatGPT() {
        let configuration = TokenManager.shared.codexEndpointConfiguration(from: nil)

        XCTAssertEqual(configuration, CodexEndpointConfiguration(
            mode: .directChatGPT,
            source: "Default ChatGPT usage endpoint",
            usesOpenAIProviderBaseURL: false
        ))
    }

    func testCodexEndpointConfigurationPrefersDirectChatGPTForOcChatGPTMultiAuthPlugin() {
        let configuration = TokenManager.shared.codexEndpointConfiguration(
            from: [
                "plugin": ["oc-chatgpt-multi-auth"],
                "provider": [
                    "openai": [
                        "options": [
                            "baseURL": "http://127.0.0.1:2455/v1"
                        ]
                    ]
                ]
            ],
            sourcePath: "/tmp/opencode.json"
        )

        XCTAssertEqual(configuration, CodexEndpointConfiguration(
            mode: .directChatGPT,
            source: "oc-chatgpt-multi-auth direct ChatGPT usage endpoint",
            usesOpenAIProviderBaseURL: false
        ))
    }

    func testCodexEndpointConfigurationDerivesExternalUsageURLFromBaseURL() {
        let configuration = TokenManager.shared.codexEndpointConfiguration(
            from: [
                "provider": [
                    "openai": [
                        "options": [
                            "baseURL": "https://codex.2631.eu/v1"
                        ]
                    ]
                ]
            ],
            sourcePath: "/tmp/opencode.json"
        )

        XCTAssertEqual(configuration, CodexEndpointConfiguration(
            mode: .external(usageURL: URL(string: "https://codex.2631.eu/api/codex/usage")!),
            source: "/tmp/opencode.json",
            usesOpenAIProviderBaseURL: true
        ))
        XCTAssertEqual(configuration.externalServiceDisplayName, "Codex.2631.eu")
    }

    func testCodexEndpointConfigurationPrefersExplicitUsageOverride() {
        let configuration = TokenManager.shared.codexEndpointConfiguration(
            from: [
                "provider": [
                    "openai": [
                        "options": [
                            "baseURL": "https://codex.2631.eu/v1"
                        ]
                    ]
                ],
                "opencode-bar": [
                    "codex": [
                        "usageURL": "https://custom.example.com/api/codex/usage"
                    ]
                ]
            ],
            sourcePath: "/tmp/opencode.json"
        )

        XCTAssertEqual(configuration, CodexEndpointConfiguration(
            mode: .external(usageURL: URL(string: "https://custom.example.com/api/codex/usage")!),
            source: "/tmp/opencode.json",
            usesOpenAIProviderBaseURL: false
        ))
        XCTAssertNil(configuration.externalServiceDisplayName)
    }

    func testCodexExternalDisplayNameFormatsOnlyCodexHosts() {
        XCTAssertEqual(
            CodexEndpointConfiguration.displayName(forExternalHost: "proxy.example.com"),
            "proxy.example.com"
        )
        XCTAssertEqual(
            CodexEndpointConfiguration.displayName(forExternalHost: "Codex.example.com"),
            "Codex.example.com"
        )
        XCTAssertEqual(
            CodexEndpointConfiguration.displayName(forExternalHost: "codex"),
            "codex"
        )
        XCTAssertEqual(
            CodexEndpointConfiguration.displayName(forExternalHost: "codex.2631.eu"),
            "Codex.2631.eu"
        )
    }

    func testCodexEndpointConfigurationIgnoresMalformedUsageOverrideAndFallsBackToBaseURL() {
        let configuration = TokenManager.shared.codexEndpointConfiguration(
            from: [
                "provider": [
                    "openai": [
                        "options": [
                            "baseURL": "https://codex.2631.eu/v1"
                        ]
                    ]
                ],
                "opencode-bar": [
                    "codex": [
                        "usageURL": "://bad-url"
                    ]
                ]
            ],
            sourcePath: "/tmp/opencode.json"
        )

        XCTAssertEqual(configuration, CodexEndpointConfiguration(
            mode: .external(usageURL: URL(string: "https://codex.2631.eu/api/codex/usage")!),
            source: "/tmp/opencode.json",
            usesOpenAIProviderBaseURL: true
        ))
    }

    func testCodexEndpointConfigurationFallsBackToDefaultWhenConfigIsMalformed() {
        let configuration = TokenManager.shared.codexEndpointConfiguration(
            from: [
                "provider": [
                    "openai": [
                        "options": [
                            "baseURL": "://bad-url"
                        ]
                    ]
                ]
            ],
            sourcePath: "/tmp/opencode.json"
        )

        XCTAssertEqual(configuration, CodexEndpointConfiguration(
            mode: .directChatGPT,
            source: "Default ChatGPT usage endpoint",
            usesOpenAIProviderBaseURL: false
        ))
    }

    func testGetOpenAIAccountsIncludesOpenCodeAPIKeyAccount() throws {
        let fileManager = FileManager.default
        let tempDirectory = fileManager.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let xdgDataHome = tempDirectory.path
        let authDirectory = tempDirectory
            .appendingPathComponent("opencode", isDirectory: true)
        let authPath = authDirectory.appendingPathComponent("auth.json")

        try fileManager.createDirectory(at: authDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempDirectory) }

        // This fixture exercises the legacy auth.json path only; the v2
        // credential store would otherwise override it with real credentials.
        TokenManager.shared.setOpenCodeCredentialStoreEnabledForTesting(false)
        defer { TokenManager.shared.setOpenCodeCredentialStoreEnabledForTesting(true) }

        let originalXDGDataHome = ProcessInfo.processInfo.environment["XDG_DATA_HOME"]
        if let originalXDGDataHome {
            setenv("XDG_DATA_HOME", originalXDGDataHome, 1)
        } else {
            unsetenv("XDG_DATA_HOME")
        }
        defer {
            if let originalXDGDataHome {
                setenv("XDG_DATA_HOME", originalXDGDataHome, 1)
            } else {
                unsetenv("XDG_DATA_HOME")
            }
            TokenManager.shared.clearOpenCodeAuthCacheForTesting()
        }

        let json = """
        {
          "openai": {
            "type": "apiKey",
            "key": "sk-openai-api-key"
          }
        }
        """
        try XCTUnwrap(json.data(using: .utf8)).write(to: authPath)

        setenv("XDG_DATA_HOME", xdgDataHome, 1)
        TokenManager.shared.clearOpenCodeAuthCacheForTesting()

        let accounts = TokenManager.shared.getOpenAIAccounts()
        let apiKeyAccount = try XCTUnwrap(
            accounts.first(where: {
                $0.accessToken == "sk-openai-api-key" &&
                    $0.authSource == authPath.path &&
                    $0.sourceLabels == ["OpenCode (API Key)"]
            })
        )

        XCTAssertNil(apiKeyAccount.accountId)
        XCTAssertNil(apiKeyAccount.externalUsageAccountId)
        XCTAssertNil(apiKeyAccount.email)
        XCTAssertEqual(apiKeyAccount.source, .opencodeAuth)
    }

    func testOpenCodeAuthDecodesOcChatGPTMultiAuthFields() throws {
        let json = """
        {
          "openai": {
            "type": "oauth",
            "refresh": "refresh-token",
            "access": "access-token",
            "expires": 1776088671146,
            "idToken": "id-token",
            "multiAccount": true,
            "accountIdOverride": "org-selected-account",
            "organizationIdOverride": "org-selected-account",
            "accountIdSource": "org",
            "accountLabel": "Personal [id:abc123]"
          }
        }
        """

        let auth = try JSONDecoder().decode(OpenCodeAuth.self, from: XCTUnwrap(json.data(using: .utf8)))

        XCTAssertEqual(auth.openai?.access, "access-token")
        XCTAssertEqual(auth.openai?.refresh, "refresh-token")
        XCTAssertEqual(auth.openai?.idToken, "id-token")
        XCTAssertEqual(auth.openai?.accountIdOverride, "org-selected-account")
        XCTAssertEqual(auth.openai?.organizationIdOverride, "org-selected-account")
        XCTAssertEqual(auth.openai?.accountIdSource, "org")
        XCTAssertEqual(auth.openai?.accountLabel, "Personal [id:abc123]")
        XCTAssertEqual(auth.openai?.multiAccount, true)
    }

    func testReadClaudeAnthropicAuthFilesIncludesDisabledAccounts() throws {
        let fileManager = FileManager.default
        let tempDirectory = fileManager.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let accountsPath = tempDirectory.appendingPathComponent("accounts.json")

        try fileManager.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempDirectory) }

        let json = """
        {
          "version": 1,
          "accounts": [
            {
              "id": "account-primary",
              "type": "oauth",
              "refresh": "refresh-1",
              "access": "access-1",
              "expires": 1770563557150,
              "label": "Primary",
              "enabled": true
            },
            {
              "id": "account-disabled",
              "type": "oauth",
              "refresh": "refresh-2",
              "access": "access-2",
              "expires": 1770563557150,
              "label": "Disabled",
              "enabled": false
            }
          ],
          "activeAccountID": "account-primary",
          "updatedAt": 1770563557150
        }
        """

        try XCTUnwrap(json.data(using: .utf8)).write(to: accountsPath)

        let accounts = TokenManager.shared.readClaudeAnthropicAuthFiles(at: [accountsPath])

        XCTAssertEqual(accounts.count, 2)

        let primaryAccount = try XCTUnwrap(accounts.first)
        XCTAssertEqual(primaryAccount.accessToken, "access-1")
        XCTAssertEqual(primaryAccount.accountId, "account-primary")
        XCTAssertEqual(primaryAccount.refreshToken, "refresh-1")
        XCTAssertEqual(primaryAccount.authSource, accountsPath.path)
        XCTAssertEqual(primaryAccount.source, .opencodeAuth)
        XCTAssertEqual(primaryAccount.sourceLabels, ["OpenCode"])

        let disabledAccount = try XCTUnwrap(accounts.last)
        XCTAssertEqual(disabledAccount.accessToken, "access-2")
        XCTAssertEqual(disabledAccount.accountId, "account-disabled")
        XCTAssertEqual(disabledAccount.refreshToken, "refresh-2")
        XCTAssertEqual(disabledAccount.authSource, accountsPath.path)
        XCTAssertEqual(disabledAccount.source, .opencodeAuth)
        XCTAssertEqual(disabledAccount.sourceLabels, ["OpenCode"])

        let expiresAt = try XCTUnwrap(primaryAccount.expiresAt)
        XCTAssertEqual(expiresAt.timeIntervalSince1970, 1_770_563_557.15, accuracy: 0.01)
    }

    func testReadOpenAIMultiAuthFilesCanonicalizesAccountIDFromAccessTokenClaims() throws {
        let fileManager = FileManager.default
        let tempDirectory = fileManager.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let accountsPath = tempDirectory.appendingPathComponent("openai-codex-accounts.json")

        try fileManager.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempDirectory) }

        let accessToken = makeTestJWT(
            payload: #"""
            {
              "https://api.openai.com/auth": {
                "chatgpt_account_id": "chatgpt-account-id"
              },
              "https://api.openai.com/profile": {
                "email": "user@example.com"
              }
            }
            """#
        )

        let json = """
        {
          "version": 3,
          "accounts": [
            {
              "accountId": "org-example-account",
              "organizationId": "org-example-account",
              "accountIdSource": "org",
              "accessToken": "\(accessToken)",
              "refreshToken": "refresh-1",
              "expiresAt": 1770563557150
            },
            {
              "accountId": "chatgpt-account-id",
              "accountIdSource": "token",
              "accessToken": "\(accessToken)",
              "refreshToken": "refresh-1",
              "expiresAt": 1770563557150
            }
          ],
          "activeIndex": 0
        }
        """

        try XCTUnwrap(json.data(using: .utf8)).write(to: accountsPath)

        let accounts = TokenManager.shared.readOpenAIMultiAuthFiles(at: [accountsPath])

        XCTAssertEqual(accounts.count, 2)
        XCTAssertEqual(accounts.map(\.accountId), ["chatgpt-account-id", "chatgpt-account-id"])
        XCTAssertEqual(accounts.map(\.email), ["user@example.com", "user@example.com"])
        XCTAssertEqual(accounts.map(\.source), [.openCodeMultiAuth, .openCodeMultiAuth])
        XCTAssertEqual(accounts.map(\.authSource), [accountsPath.path, accountsPath.path])
        XCTAssertEqual(accounts.map(\.sourceLabels), [["OpenCode Multi Auth"], ["OpenCode Multi Auth"]])
    }

    func testReadOpenAIMultiAuthFilesCapturesRefreshMetadata() throws {
        let fileManager = FileManager.default
        let tempDirectory = fileManager.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let accountsPath = tempDirectory.appendingPathComponent("openai-codex-accounts.json")

        try fileManager.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempDirectory) }

        let accessToken = makeTestJWT(
            payload: #"""
            {
              "https://api.openai.com/auth": {
                "chatgpt_account_id": "chatgpt-account-id"
              },
              "https://api.openai.com/profile": {
                "email": "user@example.com"
              }
            }
            """#
        )

        let json = """
        {
          "version": 3,
          "accounts": [
            {
              "accountId": "chatgpt-account-id",
              "accountIdSource": "token",
              "accessToken": "\(accessToken)",
              "refreshToken": "refresh-token",
              "expiresAt": 1770563557150
            }
          ],
          "activeIndex": 0
        }
        """

        try XCTUnwrap(json.data(using: .utf8)).write(to: accountsPath)

        let account = try XCTUnwrap(TokenManager.shared.readOpenAIMultiAuthFiles(at: [accountsPath]).first)

        XCTAssertEqual(account.refreshToken, "refresh-token")
        let expiresAt = try XCTUnwrap(account.expiresAt)
        XCTAssertEqual(expiresAt.timeIntervalSince1970, 1_770_563_557.15, accuracy: 0.01)
    }

    func testReadOpenCodeAnthropicCodexAccountFilesCapturesCachedUsage() throws {
        let fileManager = FileManager.default
        let tempDirectory = fileManager.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let accountsPath = tempDirectory.appendingPathComponent("codex-accounts.json")

        try fileManager.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempDirectory) }

        let json = """
        {
          "version": 1,
          "accounts": [
            {
              "id": "local-cache-id",
              "accountID": "chatgpt-account-id",
              "email": "user@example.com",
              "enabled": true,
              "usage": {
                "fetchedAt": 1778410367180,
                "planType": "pro",
                "primary": {
                  "utilization": 25,
                  "resetsAt": "2026-05-10T15:15:02.180Z",
                  "label": "5h",
                  "windowMs": 18000000
                },
                "secondary": {
                  "utilization": 75,
                  "resetsAt": "2026-05-15T19:42:30.180Z",
                  "label": "Weekly",
                  "windowMs": 604800000
                },
                "sparkPrimary": {
                  "utilization": 10,
                  "resetsAt": "2026-05-10T15:52:47.715Z",
                  "label": "Spark 5h",
                  "windowMs": 18000000
                },
                "creditsBalance": "0",
                "creditsUnlimited": false
              }
            },
            {
              "id": "disabled-cache-id",
              "email": "disabled@example.com",
              "enabled": false,
              "usage": {
                "primary": {
                  "utilization": 50
                }
              }
            }
          ]
        }
        """

        try XCTUnwrap(json.data(using: .utf8)).write(to: accountsPath)

        let accounts = TokenManager.shared.readOpenCodeAnthropicCodexAccountFiles(at: [accountsPath])

        XCTAssertEqual(accounts.count, 1)
        let account = try XCTUnwrap(accounts.first)
        XCTAssertEqual(account.accountId, "chatgpt-account-id")
        XCTAssertEqual(account.email, "user@example.com")
        XCTAssertEqual(account.authSource, accountsPath.path)
        XCTAssertEqual(account.source, .openCodeAnthropicAuthCodexCache)
        XCTAssertEqual(account.sourceLabels, ["OpenCode Anthropic Auth"])
        XCTAssertEqual(account.cachedCodexUsage?.planType, "pro")
        XCTAssertEqual(account.cachedCodexUsage?.primary?.utilization, 25)
        XCTAssertEqual(account.cachedCodexUsage?.primary?.label, "5h")
        XCTAssertEqual(account.cachedCodexUsage?.primary?.windowMs, 18_000_000)
        XCTAssertEqual(account.cachedCodexUsage?.secondary?.utilization, 75)
        XCTAssertEqual(account.cachedCodexUsage?.sparkPrimary?.utilization, 10)
        XCTAssertEqual(account.cachedCodexUsage?.creditsBalance, 0)
        XCTAssertEqual(account.cachedCodexUsage?.creditsUnlimited, false)
    }

    func testDedupeOpenAIAccountsPreservesOpenAIMultiAuthRefreshMetadata() throws {
        let expiresAt = Date(timeIntervalSince1970: 1_770_563_557.15)
        let firstAccount = OpenAIAuthAccount(
            accessToken: "first-token",
            accountId: "chatgpt-account-id",
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: "/tmp/project-a/openai-codex-accounts.json",
            sourceLabels: ["OpenCode Multi Auth"],
            source: .openCodeMultiAuth,
            credentialType: .oauthBearer,
            refreshToken: "refresh-token",
            expiresAt: expiresAt,
            idToken: "id-token"
        )
        let duplicateAccount = OpenAIAuthAccount(
            accessToken: "duplicate-token",
            accountId: "chatgpt-account-id",
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: "/tmp/project-b/openai-codex-accounts.json",
            sourceLabels: ["OpenCode Multi Auth"],
            source: .openCodeMultiAuth,
            credentialType: .oauthBearer,
            refreshToken: "duplicate-refresh-token",
            expiresAt: Date(timeIntervalSince1970: 1_770_563_600),
            idToken: "duplicate-id-token"
        )

        let account = try XCTUnwrap(TokenManager.shared.dedupeOpenAIAccounts([firstAccount, duplicateAccount]).first)

        XCTAssertEqual(account.refreshToken, "refresh-token")
        let mergedExpiresAt = try XCTUnwrap(account.expiresAt)
        XCTAssertEqual(mergedExpiresAt.timeIntervalSince1970, expiresAt.timeIntervalSince1970, accuracy: 0.01)
        XCTAssertEqual(account.idToken, "id-token")
    }

    func testDedupeOpenAIAccountsUsesFreshCodexAuthTokenWhenOpenCodeAuthIsExpired() throws {
        let expiredOpenCodeAccount = OpenAIAuthAccount(
            accessToken: "expired-opencode-token",
            accountId: "chatgpt-account-id",
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: "/Users/example/.local/share/opencode/auth.json",
            sourceLabels: ["OpenCode"],
            source: .opencodeAuth,
            credentialType: .oauthBearer,
            refreshToken: "consumed-refresh-token",
            expiresAt: Date(timeIntervalSince1970: 1_770_000_000),
            idToken: "expired-id-token"
        )
        let validCodexAccount = OpenAIAuthAccount(
            accessToken: "valid-codex-token",
            accountId: "chatgpt-account-id",
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: "/Users/example/.codex/auth.json",
            sourceLabels: ["Codex"],
            source: .codexAuth,
            credentialType: .oauthBearer,
            refreshToken: "valid-refresh-token",
            expiresAt: Date(timeIntervalSinceNow: 3_600),
            idToken: "valid-id-token"
        )

        let accounts = TokenManager.shared.dedupeOpenAIAccounts([expiredOpenCodeAccount, validCodexAccount])
        let account = try XCTUnwrap(accounts.first)

        XCTAssertEqual(accounts.count, 1)
        // Fresh token from lower-priority source wins over expired high-priority token.
        XCTAssertEqual(account.accessToken, "valid-codex-token")
        XCTAssertEqual(account.refreshToken, "valid-refresh-token")
        XCTAssertEqual(account.idToken, "valid-id-token")
        // Identity and label stay with the primary (OpenCode) source.
        XCTAssertEqual(account.accountId, "chatgpt-account-id")
        XCTAssertEqual(account.source, .opencodeAuth)
        XCTAssertEqual(account.authSource, "/Users/example/.local/share/opencode/auth.json")
    }

    func testCodexProviderUsesChatGPTAccountIDForCodexLBInExternalMode() {
        let provider = CodexProvider()
        let account = OpenAIAuthAccount(
            accessToken: "token",
            accountId: "codex-lb-internal-id",
            externalUsageAccountId: "chatgpt-account-id",
            email: "user@example.com",
            authSource: "codex-lb",
            sourceLabels: ["Codex LB"],
            source: .codexLB,
            credentialType: .oauthBearer
        )

        let accountID = provider.codexRequestAccountID(
            for: account,
            endpointMode: .external(usageURL: URL(string: "https://codex.example.com/api/codex/usage")!)
        )

        XCTAssertEqual(accountID, "chatgpt-account-id")
    }

    func testMakeCodexLBOpenAIAccountMapsChatGPTAccountIDToExternalUsageAccountID() {
        let encryptedAccount = CodexLBEncryptedAccount(
            accountId: "internal-id",
            chatGPTAccountId: "chatgpt-id",
            email: "user@example.com",
            planType: "plus",
            status: "active",
            accessTokenEncrypted: Data([0x01]),
            refreshTokenEncrypted: nil,
            idTokenEncrypted: nil,
            lastRefresh: "2026-03-22T10:00:00Z"
        )

        let account = TokenManager.shared.makeCodexLBOpenAIAccount(
            from: encryptedAccount,
            accessToken: "token",
            authSourcePath: "/tmp/store.db"
        )

        XCTAssertEqual(account.accountId, "internal-id")
        XCTAssertEqual(account.externalUsageAccountId, "chatgpt-id")
        XCTAssertEqual(account.email, "user@example.com")
        XCTAssertEqual(account.source, .codexLB)
        XCTAssertEqual(account.credentialType, .oauthBearer)
    }

    func testShouldIncludeCodexLBAccountSkipsInactiveStatus() {
        let activeAccount = CodexLBEncryptedAccount(
            accountId: "active-id",
            chatGPTAccountId: "active-chatgpt-id",
            email: "active@example.com",
            planType: "plus",
            status: "active",
            accessTokenEncrypted: Data([0x01]),
            refreshTokenEncrypted: nil,
            idTokenEncrypted: nil,
            lastRefresh: nil
        )
        let inactiveAccount = CodexLBEncryptedAccount(
            accountId: "inactive-id",
            chatGPTAccountId: "inactive-chatgpt-id",
            email: "inactive@example.com",
            planType: "plus",
            status: "deactivated",
            accessTokenEncrypted: Data([0x01]),
            refreshTokenEncrypted: nil,
            idTokenEncrypted: nil,
            lastRefresh: nil
        )
        let legacyAccount = CodexLBEncryptedAccount(
            accountId: "legacy-id",
            chatGPTAccountId: "legacy-chatgpt-id",
            email: "legacy@example.com",
            planType: nil,
            status: nil,
            accessTokenEncrypted: Data([0x01]),
            refreshTokenEncrypted: nil,
            idTokenEncrypted: nil,
            lastRefresh: nil
        )

        XCTAssertTrue(TokenManager.shared.shouldIncludeCodexLBAccount(activeAccount))
        XCTAssertFalse(TokenManager.shared.shouldIncludeCodexLBAccount(inactiveAccount))
        XCTAssertTrue(TokenManager.shared.shouldIncludeCodexLBAccount(legacyAccount))
    }

    func testCodexProviderKeepsDefaultAccountIDInDirectMode() {
        let provider = CodexProvider()
        let account = OpenAIAuthAccount(
            accessToken: "token",
            accountId: "direct-account-id",
            externalUsageAccountId: "chatgpt-account-id",
            email: "user@example.com",
            authSource: "codex-lb",
            sourceLabels: ["Codex LB"],
            source: .codexLB,
            credentialType: .oauthBearer
        )

        let accountID = provider.codexRequestAccountID(
            for: account,
            endpointMode: .directChatGPT
        )

        XCTAssertEqual(accountID, "direct-account-id")
    }

    func testCodexProviderKeepsRegularAccountIDForNonCodexLBExternalMode() {
        let provider = CodexProvider()
        let account = OpenAIAuthAccount(
            accessToken: "token",
            accountId: "openai-account-id",
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: "opencode-auth",
            sourceLabels: ["OpenCode"],
            source: .opencodeAuth,
            credentialType: .oauthBearer
        )

        let accountID = provider.codexRequestAccountID(
            for: account,
            endpointMode: .external(usageURL: URL(string: "https://codex.example.com/api/codex/usage")!)
        )

        XCTAssertEqual(accountID, "openai-account-id")
    }

    func testCodexProviderDoesNotInventExternalUsageIDForNonCodexSources() {
        let account = OpenAIAuthAccount(
            accessToken: "token",
            accountId: "openai-account-id",
            externalUsageAccountId: nil,
            email: nil,
            authSource: "opencode-auth",
            sourceLabels: ["OpenCode"],
            source: .opencodeAuth,
            credentialType: .oauthBearer
        )

        XCTAssertNil(account.externalUsageAccountId)
    }

    func testDedupeOpenAIAccountsPrefersCodexNativeAuthOverCodexLBForSameEmail() throws {
        let codexLBAccount = OpenAIAuthAccount(
            accessToken: "codex-lb-token",
            accountId: "chatgpt-account-id_codex-lb-row",
            externalUsageAccountId: "chatgpt-account-id",
            email: "user@example.com",
            authSource: "/tmp/.codex-lb/store.db",
            sourceLabels: ["Codex LB"],
            source: .codexLB,
            credentialType: .oauthBearer
        )
        let codexNativeAccount = OpenAIAuthAccount(
            accessToken: "codex-native-token",
            accountId: "chatgpt-account-id",
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: "/tmp/.codex/auth.json",
            sourceLabels: ["Codex"],
            source: .codexAuth,
            credentialType: .oauthBearer
        )

        let accounts = TokenManager.shared.dedupeOpenAIAccounts([codexLBAccount, codexNativeAccount])
        let account = try XCTUnwrap(accounts.first)

        XCTAssertEqual(accounts.count, 1)
        XCTAssertEqual(account.accessToken, "codex-native-token")
        XCTAssertEqual(account.accountId, "chatgpt-account-id")
        XCTAssertEqual(account.externalUsageAccountId, "chatgpt-account-id")
        XCTAssertEqual(account.email, "user@example.com")
        XCTAssertEqual(account.authSource, "/tmp/.codex/auth.json")
        XCTAssertEqual(account.sourceLabels, ["Codex", "Codex LB"])
        XCTAssertEqual(account.source, .codexAuth)
    }

    func testDedupeOpenAIAccountsPrefersCodexNativeAuthOverOpenCodeMultiAuthForSameEmail() throws {
        let multiAuthAccount = OpenAIAuthAccount(
            accessToken: "multi-auth-token",
            accountId: "chatgpt-account-id",
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: "/tmp/.opencode/projects/example/openai-codex-accounts.json",
            sourceLabels: ["OpenCode Multi Auth"],
            source: .openCodeMultiAuth,
            credentialType: .oauthBearer
        )
        let codexNativeAccount = OpenAIAuthAccount(
            accessToken: "codex-native-token",
            accountId: "chatgpt-account-id",
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: "/tmp/.codex/auth.json",
            sourceLabels: ["Codex"],
            source: .codexAuth,
            credentialType: .oauthBearer
        )

        let accounts = TokenManager.shared.dedupeOpenAIAccounts([multiAuthAccount, codexNativeAccount])
        let account = try XCTUnwrap(accounts.first)

        XCTAssertEqual(accounts.count, 1)
        XCTAssertEqual(account.accessToken, "codex-native-token")
        XCTAssertEqual(account.accountId, "chatgpt-account-id")
        XCTAssertEqual(account.email, "user@example.com")
        XCTAssertEqual(account.authSource, "/tmp/.codex/auth.json")
        XCTAssertEqual(account.sourceLabels, ["Codex", "OpenCode Multi Auth"])
        XCTAssertEqual(account.source, .codexAuth)
    }

    // MARK: - opencode.jsonc Precedence Tests

    func testOpenCodeConfigFilePathsReturnsJSONCBeforeJSONForEachLocation() {
        let paths = TokenManager.shared.getOpenCodeConfigFilePaths()
        let pathStrings = paths.map { $0.path }

        // Each .jsonc path must appear before its corresponding .json path
        // for the same directory. Verify by checking every .json path has a
        // .jsonc counterpart earlier in the array.
        for (index, path) in pathStrings.enumerated() where path.hasSuffix(".json") && !path.hasSuffix(".jsonc") {
            let jsoncVariant = path.replacingOccurrences(of: ".json", with: ".jsonc")
            if let jsoncIndex = pathStrings.firstIndex(of: jsoncVariant) {
                XCTAssertLessThan(
                    jsoncIndex,
                    index,
                    "opencode.jsonc (\(jsoncVariant)) should appear before opencode.json (\(path)) in search order"
                )
            }
        }
    }

    func testOpenCodeConfigFilePathsContainsBothExtensions() {
        let paths = TokenManager.shared.getOpenCodeConfigFilePaths()
        let pathStrings = paths.map { $0.path }

        let jsoncCount = pathStrings.filter { $0.hasSuffix(".jsonc") }.count
        let jsonCount = pathStrings.filter { $0.hasSuffix(".json") && !$0.hasSuffix(".jsonc") }.count

        XCTAssertGreaterThan(jsoncCount, 0, "Expected at least one .jsonc path")
        XCTAssertGreaterThan(jsonCount, 0, "Expected at least one .json path")
        XCTAssertEqual(jsoncCount, jsonCount, "Expected equal number of .jsonc and .json paths")
    }

    func testOpenCodeConfigFilePathsContainsExpectedDirectories() {
        let paths = TokenManager.shared.getOpenCodeConfigFilePaths()
        let pathStrings = paths.map { $0.path }

        // Verify the three expected config directories are covered for each extension.
        // Use hasSuffix instead of contains to avoid .json matching .jsonc paths.
        let expectedSuffixes = [
            "/.config/opencode/opencode.jsonc",
            "/.config/opencode/opencode.json",
            "/.local/share/opencode/opencode.jsonc",
            "/.local/share/opencode/opencode.json",
            "/Application Support/opencode/opencode.jsonc",
            "/Application Support/opencode/opencode.json"
        ]

        for suffix in expectedSuffixes {
            let matches = pathStrings.filter { $0.hasSuffix(suffix) }
            XCTAssertEqual(
                matches.count,
                1,
                "Expected exactly one path ending with '\(suffix)', found \(matches.count): \(matches)"
            )
        }
    }

    func testStripJSONCommentsProducesValidJSONFromJSONCInput() throws {
        let fileManager = FileManager.default
        let tempDirectory = fileManager.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempDirectory) }

        // Create .jsonc content that includes comments.
        let jsoncContent = """
        {
            // JSONC-specific comment
            "provider": {
                "openai": {
                    "options": {
                        "baseURL": "https://from-jsonc.example.com/v1"
                    }
                }
            }
        }
        """

        let jsoncPath = tempDirectory.appendingPathComponent("opencode.jsonc")
        try Data(jsoncContent.utf8).write(to: jsoncPath)

        let jsoncData = try Data(contentsOf: jsoncPath)
        let normalizedData = TokenManager.shared.stripJSONComments(from: jsoncData)
        let jsonObject = try JSONSerialization.jsonObject(with: normalizedData)
        let dict = try XCTUnwrap(jsonObject as? [String: Any])

        let configuration = TokenManager.shared.codexEndpointConfiguration(
            from: dict,
            sourcePath: jsoncPath.path
        )

        XCTAssertEqual(
            configuration,
            CodexEndpointConfiguration(
                mode: .external(usageURL: URL(string: "https://from-jsonc.example.com/api/codex/usage")!),
                source: jsoncPath.path,
                usesOpenAIProviderBaseURL: true
            ),
            "Expected JSONC input to remain valid after stripping comments"
        )
    }

    // MARK: - Mistral credential priority chain

    private func mistralCandidate(_ key: String, _ source: String) -> (key: String, source: String)? {
        (key, source)
    }

    func testMistralChainPrefersKeychainOverConfigAndEnvironment() {
        let result = TokenManager.shared.resolveMistralAPIKey(
            authStore: { nil },
            keychain: { self.mistralCandidate("keychain-key", "macOS Keychain (ai.mistral.vibe)") },
            config: { self.mistralCandidate("config-key", "/tmp/opencode.json") },
            environment: { self.mistralCandidate("env-key", "MISTRAL_API_KEY") }
        )

        XCTAssertEqual(result?.key, "keychain-key")
        XCTAssertEqual(result?.source, "macOS Keychain (ai.mistral.vibe)")
    }

    func testMistralChainKeepsOpenCodeCredentialStoreAboveKeychain() {
        var keychainWasQueried = false

        let result = TokenManager.shared.resolveMistralAPIKey(
            authStore: { self.mistralCandidate("auth-store-key", "/tmp/auth.json") },
            keychain: {
                keychainWasQueried = true
                return self.mistralCandidate("keychain-key", "macOS Keychain (ai.mistral.vibe)")
            },
            config: { self.mistralCandidate("config-key", "/tmp/opencode.json") },
            environment: { self.mistralCandidate("env-key", "MISTRAL_API_KEY") }
        )

        XCTAssertEqual(result?.key, "auth-store-key")
        XCTAssertEqual(result?.source, "/tmp/auth.json")
        // The chain short-circuits, so the Keychain process is never spawned.
        XCTAssertFalse(keychainWasQueried)
    }

    func testMistralChainFallsThroughBlankHigherPriorityCandidates() {
        let result = TokenManager.shared.resolveMistralAPIKey(
            authStore: { self.mistralCandidate("   ", "/tmp/auth.json") },
            keychain: { nil },
            config: { self.mistralCandidate("\tconfig-key\n", "/tmp/opencode.json") },
            environment: { self.mistralCandidate("env-key", "MISTRAL_API_KEY") }
        )

        // A whitespace-only credential must not shadow lower sources, and the
        // returned key is trimmed.
        XCTAssertEqual(result?.key, "config-key")
        XCTAssertEqual(result?.source, "/tmp/opencode.json")
    }

    func testMistralChainFallsBackToEnvironmentLast() {
        let result = TokenManager.shared.resolveMistralAPIKey(
            authStore: { nil },
            keychain: { nil },
            config: { nil },
            environment: { self.mistralCandidate("env-key", "MISTRAL_API_KEY") }
        )

        XCTAssertEqual(result?.key, "env-key")
        XCTAssertEqual(result?.source, "MISTRAL_API_KEY")
    }

    func testMistralChainReturnsNilWhenNoSourceIsUsable() {
        let result = TokenManager.shared.resolveMistralAPIKey(
            authStore: { nil },
            keychain: { self.mistralCandidate("", "macOS Keychain (ai.mistral.vibe)") },
            config: { nil },
            environment: { nil }
        )

        XCTAssertNil(result)
    }

    // MARK: - OpenAI Token Refresh Gates (native Codex + multi-auth)

    private func makeOpenAIAuthAccount(
        source: OpenAIAuthSource,
        authSource: String = "/tmp/auth.json",
        accessToken: String = "old-access-token",
        refreshToken: String? = "old-refresh-token",
        expiresAt: Date? = nil,
        credentialType: OpenAICredentialType = .oauthBearer,
        idToken: String? = "old-id-token"
    ) -> OpenAIAuthAccount {
        OpenAIAuthAccount(
            accessToken: accessToken,
            accountId: "acct_test",
            externalUsageAccountId: nil,
            email: "user@example.com",
            authSource: authSource,
            sourceLabels: ["Test"],
            source: source,
            credentialType: credentialType,
            refreshToken: refreshToken,
            expiresAt: expiresAt,
            idToken: idToken
        )
    }

    func testCanRefreshNativeCodexOAuthAccountWithRefreshToken() {
        let account = makeOpenAIAuthAccount(source: .codexAuth)

        XCTAssertTrue(TokenManager.shared.canRefreshOpenAIMultiAuthAccount(account))
    }

    func testCannotRefreshNativeCodexAccountWithoutRefreshToken() {
        let account = makeOpenAIAuthAccount(source: .codexAuth, refreshToken: nil)

        XCTAssertFalse(TokenManager.shared.canRefreshOpenAIMultiAuthAccount(account))
    }

    func testCannotRefreshNativeCodexAPIKeyAccount() {
        // Non-empty refresh token on purpose: this test must isolate the
        // credential-type gate, not the missing-refresh-token gate.
        let account = makeOpenAIAuthAccount(
            source: .codexAuth,
            accessToken: "sk-test-fake",
            refreshToken: "old-refresh-token",
            credentialType: .apiKey,
            idToken: nil
        )

        XCTAssertFalse(TokenManager.shared.canRefreshOpenAIMultiAuthAccount(account))
    }

    func testCanStillRefreshOpenCodeMultiAuthAccount() {
        let account = makeOpenAIAuthAccount(source: .openCodeMultiAuth)

        XCTAssertTrue(TokenManager.shared.canRefreshOpenAIMultiAuthAccount(account))
    }

    func testNativeCodexAccountNeedsRefreshWhenTokenExpired() {
        let expired = makeOpenAIAuthAccount(
            source: .codexAuth,
            expiresAt: Date().addingTimeInterval(-60)
        )
        let valid = makeOpenAIAuthAccount(
            source: .codexAuth,
            expiresAt: Date().addingTimeInterval(3600)
        )
        let unknown = makeOpenAIAuthAccount(source: .codexAuth, expiresAt: nil)

        XCTAssertTrue(TokenManager.shared.openAIMultiAuthAccountNeedsRefresh(expired))
        XCTAssertFalse(TokenManager.shared.openAIMultiAuthAccountNeedsRefresh(valid))
        XCTAssertFalse(TokenManager.shared.openAIMultiAuthAccountNeedsRefresh(unknown))
    }

    // MARK: - Native Codex auth.json Refresh Write-Back

    private final class RefreshMockURLProtocol: URLProtocol {
        static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

        override static func canInit(with request: URLRequest) -> Bool {
            true
        }

        override static func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let handler = RefreshMockURLProtocol.requestHandler else {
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

    private func makeTemporaryCodexAuthFile(contents: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-native-refresh-tests", isDirectory: true)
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
      "auth_mode": "chatgpt",
      "last_refresh": "2026-01-01T00:00:00.000000Z",
      "tokens": {
        "access_token": "old-access-token",
        "account_id": "acct_test",
        "id_token": "old-id-token",
        "refresh_token": "old-refresh-token",
        "login_owner_id": "owner-123",
        "oauth_provenance": {"source": "codex-cli"}
      },
      "unknown_future_key": {"keep": true}
    }
    """

    private func readNativeAuthTokens(from fileURL: URL) throws -> (root: [String: Any], tokens: [String: Any]) {
        let data = try Data(contentsOf: fileURL)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tokens = try XCTUnwrap(root["tokens"] as? [String: Any])
        return (root, tokens)
    }

    func testPersistRefreshUpdatesNativeCodexAuthJSONAndPreservesOtherKeys() throws {
        let fileURL = try makeTemporaryCodexAuthFile(contents: Self.nativeCodexAuthFixture)
        defer { removeTemporaryAuthDirectory(fileURL) }

        // Snapshot the unknown-key content BEFORE the write-back so preservation
        // can be asserted as exact content equality, not just presence.
        let beforeData = try Data(contentsOf: fileURL)
        let beforeRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: beforeData) as? [String: Any])
        let beforeTokens = try XCTUnwrap(beforeRoot["tokens"] as? [String: Any])
        let beforeUnknownTopLevel = try XCTUnwrap(beforeRoot["unknown_future_key"] as? [String: Any])
        let beforeProvenance = try XCTUnwrap(beforeTokens["oauth_provenance"] as? [String: Any])

        let original = makeOpenAIAuthAccount(source: .codexAuth, authSource: fileURL.path)
        let refreshed = makeOpenAIAuthAccount(
            source: .codexAuth,
            authSource: fileURL.path,
            accessToken: "new-access-token",
            refreshToken: "new-refresh-token",
            idToken: "new-id-token"
        )

        try TokenManager.shared.persistOpenAIMultiAuthRefresh(original: original, refreshed: refreshed)

        let (root, tokens) = try readNativeAuthTokens(from: fileURL)
        XCTAssertEqual(tokens["access_token"] as? String, "new-access-token")
        XCTAssertEqual(tokens["refresh_token"] as? String, "new-refresh-token")
        XCTAssertEqual(tokens["id_token"] as? String, "new-id-token")

        // Whole-content preservation: build the expected dictionary as the before
        // snapshot with ONLY the legitimate write-back mutations applied
        // (tokens.access_token/refresh_token/id_token + top-level last_refresh),
        // then require exact deep equality. This catches unknown-key loss AND
        // unexpected sibling mutations anywhere in the file.
        var expected = try XCTUnwrap(
            JSONSerialization.jsonObject(with: beforeData, options: [.mutableContainers]) as? [String: Any]
        )
        var expectedTokens = try XCTUnwrap(expected["tokens"] as? [String: Any])
        expectedTokens["access_token"] = "new-access-token"
        expectedTokens["refresh_token"] = "new-refresh-token"
        expectedTokens["id_token"] = "new-id-token"
        expected["tokens"] = expectedTokens
        // last_refresh is time-dependent; pin it to the actual value here and
        // verify its exact format separately below.
        expected["last_refresh"] = root["last_refresh"]
        XCTAssertEqual(
            root as NSDictionary,
            expected as NSDictionary,
            "Write-back must change only tokens.access_token/refresh_token/id_token and last_refresh; every other key must be preserved exactly"
        )

        // Keys untouched by the refresh must be preserved verbatim.
        XCTAssertEqual(tokens["account_id"] as? String, "acct_test")
        XCTAssertEqual(tokens["login_owner_id"] as? String, "owner-123")

        // Unknown keys must keep their exact content, before vs after.
        let afterProvenance = try XCTUnwrap(tokens["oauth_provenance"] as? [String: Any])
        XCTAssertEqual(afterProvenance["source"] as? String, beforeProvenance["source"] as? String)
        XCTAssertTrue(root["OPENAI_API_KEY"] is NSNull, "OPENAI_API_KEY must be preserved even when null")
        XCTAssertEqual(root["auth_mode"] as? String, "chatgpt")
        let afterUnknownTopLevel = try XCTUnwrap(root["unknown_future_key"] as? [String: Any])
        XCTAssertEqual(
            afterUnknownTopLevel["keep"] as? Bool,
            beforeUnknownTopLevel["keep"] as? Bool,
            "Unknown top-level key content must be preserved exactly"
        )

        // last_refresh must match the Codex CLI format (UTC, 6-digit fractional seconds).
        let lastRefresh = try XCTUnwrap(root["last_refresh"] as? String)
        XCTAssertNotNil(
            lastRefresh.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z$"#, options: .regularExpression),
            "last_refresh should match the Codex CLI format, got: \(lastRefresh)"
        )

        // Original 0600 permissions must survive the atomic write.
        let permissions = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: fileURL.path)[.posixPermissions] as? NSNumber
        )
        XCTAssertEqual(permissions.uint16Value, 0o600)
    }

    func testRefreshKeepsNativeTokensWhenOAuthResponseOmitsNewOnes() async throws {
        let fileURL = try makeTemporaryCodexAuthFile(contents: Self.nativeCodexAuthFixture)
        defer { removeTemporaryAuthDirectory(fileURL) }

        // Drive the full refresh core with an OAuth response that carries neither
        // refresh_token nor id_token: it must fall back to the original values and
        // the persisted file must keep them.
        RefreshMockURLProtocol.requestHandler = { request in
            let body = "{\"access_token\":\"fallback-new-access\",\"expires_in\":3600}"
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://auth.openai.com/oauth/token")!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data(body.utf8))
        }
        defer { RefreshMockURLProtocol.requestHandler = nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RefreshMockURLProtocol.self]
        let session = URLSession(configuration: configuration)

        let account = makeOpenAIAuthAccount(source: .codexAuth, authSource: fileURL.path)
        let refreshed = try await TokenManager.shared.refreshOpenAIMultiAuthAccount(account, session: session)

        XCTAssertEqual(refreshed.accessToken, "fallback-new-access")
        XCTAssertEqual(refreshed.refreshToken, "old-refresh-token", "Refresh token must fall back to the original")
        XCTAssertEqual(refreshed.idToken, "old-id-token", "ID token must fall back to the original")

        let (_, tokens) = try readNativeAuthTokens(from: fileURL)
        XCTAssertEqual(tokens["access_token"] as? String, "fallback-new-access")
        XCTAssertEqual(tokens["refresh_token"] as? String, "old-refresh-token")
        XCTAssertEqual(tokens["id_token"] as? String, "old-id-token")
    }

    func testPersistRefreshStillUpdatesMultiAuthStorageAccounts() throws {
        let contents = """
        {
          "accounts": [
            {
              "accessToken": "old-access-token",
              "refreshToken": "old-refresh-token",
              "idToken": "old-id-token"
            }
          ]
        }
        """
        let fileURL = try makeTemporaryCodexAuthFile(contents: contents)
        defer { removeTemporaryAuthDirectory(fileURL) }

        let original = makeOpenAIAuthAccount(source: .openCodeMultiAuth, authSource: fileURL.path)
        let refreshed = makeOpenAIAuthAccount(
            source: .openCodeMultiAuth,
            authSource: fileURL.path,
            accessToken: "new-access-token",
            refreshToken: "new-refresh-token",
            idToken: "new-id-token"
        )

        try TokenManager.shared.persistOpenAIMultiAuthRefresh(original: original, refreshed: refreshed)

        let data = try Data(contentsOf: fileURL)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let accounts = try XCTUnwrap(root["accounts"] as? [[String: Any]])
        let stored = try XCTUnwrap(accounts.first)

        XCTAssertEqual(stored["accessToken"] as? String, "new-access-token")
        XCTAssertEqual(stored["refreshToken"] as? String, "new-refresh-token")
        XCTAssertEqual(stored["idToken"] as? String, "new-id-token")
    }

    func testNativeCodexRefreshReturnsRefreshedAccountWhenPersistFails() async throws {
        RefreshMockURLProtocol.requestHandler = { request in
            let body = """
            {"access_token":"persist-failure-new-access","refresh_token":"persist-failure-new-refresh","expires_in":3600}
            """
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://auth.openai.com/oauth/token")!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data(body.utf8))
        }
        defer { RefreshMockURLProtocol.requestHandler = nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RefreshMockURLProtocol.self]
        let session = URLSession(configuration: configuration)

        // Persist target does not exist, so the write-back fails after a successful
        // OAuth rotation. The rotated tokens must still be returned for in-memory use.
        let account = makeOpenAIAuthAccount(
            source: .codexAuth,
            authSource: "/nonexistent/codex-native-refresh/auth.json"
        )

        let refreshed = try await TokenManager.shared.refreshOpenAIMultiAuthAccount(account, session: session)

        XCTAssertEqual(refreshed.accessToken, "persist-failure-new-access")
        XCTAssertEqual(refreshed.refreshToken, "persist-failure-new-refresh")
        XCTAssertEqual(refreshed.source, .codexAuth)
    }

    func testMultiAuthRefreshReturnsRefreshedAccountWhenPersistFails() async throws {
        RefreshMockURLProtocol.requestHandler = { request in
            let body = """
            {"access_token":"multi-auth-persist-failure-access","refresh_token":"multi-auth-persist-failure-refresh","expires_in":3600}
            """
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://auth.openai.com/oauth/token")!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data(body.utf8))
        }
        defer { RefreshMockURLProtocol.requestHandler = nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RefreshMockURLProtocol.self]
        let session = URLSession(configuration: configuration)

        // Persist target does not exist, so the multi-auth write-back fails after a
        // successful OAuth rotation; the rotated tokens must still be returned for
        // in-memory use (same accepted persist-failure path as the native source).
        let account = makeOpenAIAuthAccount(
            source: .openCodeMultiAuth,
            authSource: "/nonexistent/codex-multi-auth-refresh/accounts.json"
        )

        let refreshed = try await TokenManager.shared.refreshOpenAIMultiAuthAccount(account, session: session)

        XCTAssertEqual(refreshed.accessToken, "multi-auth-persist-failure-access")
        XCTAssertEqual(refreshed.refreshToken, "multi-auth-persist-failure-refresh")
        XCTAssertEqual(refreshed.source, .openCodeMultiAuth)
    }
}
