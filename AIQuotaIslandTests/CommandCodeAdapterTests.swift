import XCTest
@testable import AIQuotaIsland

private func commandCodePath(_ url: String) -> String {
    URLComponents(string: url)?.path ?? ""
}

private func commandCodeQuery(_ url: String, name: String) -> String? {
    URLComponents(string: url)?.queryItems?.first { $0.name == name }?.value
}

final class CommandCodeAdapterTests: XCTestCase {
    func testFetchUsesSubscriptionEndWithZeroRollingResetTimes() async throws {
        let formatter = ISO8601DateFormatter()
        let startText = formatter.string(from: Date().addingTimeInterval(-3 * 86_400))
        let endText = formatter.string(from: Date().addingTimeInterval(20 * 86_400))
        let credits = Data("""
            {
                "credits":{"monthlyCredits":70,"purchasedCredits":0,"freeCredits":0},
                "windowLimits":{
                    "limited":true,
                    "fiveHour":{"cap":14,"used":0,"resetAt":0},
                    "weekly":{"cap":35,"used":0,"resetAt":0}
                }
            }
            """.utf8)
        let subscription = Data("""
            {"success":true,"data":{
                "currentPeriodStart":"\(startText)",
                "currentPeriodEnd":"\(endText)"
            }}
            """.utf8)
        let adapter = CommandCodeAdapter(key: "fixture") { url, _ in
            switch commandCodePath(url) {
            case "/alpha/whoami":
                XCTAssertEqual(commandCodeQuery(url, name: "limits"), "1")
                return Data(#"{"success":true,"org":{"id":"org-1"}}"#.utf8)
            case "/alpha/billing/credits":
                XCTAssertEqual(commandCodeQuery(url, name: "orgId"), "org-1")
                return credits
            case "/alpha/billing/subscriptions":
                XCTAssertEqual(commandCodeQuery(url, name: "orgId"), "org-1")
                return subscription
            case "/alpha/usage/summary":
                XCTAssertEqual(commandCodeQuery(url, name: "since"), startText)
                XCTAssertEqual(commandCodeQuery(url, name: "orgId"), "org-1")
                return Data(#"{"totalCost":0,"periodBasis":"billing-period"}"#.utf8)
            default:
                XCTFail("Unexpected Command Code endpoint")
                throw QuotaFailure.unavailable("Invalid test endpoint")
            }
        }

        let snapshot = try await adapter.fetch()
        let end = try XCTUnwrap(QuotaJSON.date(endText))
        XCTAssertEqual(snapshot.monthlyResetAt, end)
        XCTAssertEqual(snapshot.windows.map(\.id), ["5h", "weekly", "monthly"])
        XCTAssertEqual(snapshot.windows.map(\.durationSeconds), [18_000, 604_800, 2_592_000])
        XCTAssertNil(snapshot.windows[0].resetsAt)
        XCTAssertNil(snapshot.windows[1].resetsAt)
        XCTAssertEqual(snapshot.windows[2].resetsAt, end)
        XCTAssertEqual(snapshot.windows.map { QuotaPercentage.text($0.clampedFraction) }, ["100", "100", "100"])
        XCTAssertEqual(snapshot.resetWindow?.id, "monthly")
    }

    func testFetchPreservesRollingQuotaWhenSubscriptionRequestFails() async throws {
        let adapter = CommandCodeAdapter(key: "fixture") { url, _ in
            switch commandCodePath(url) {
            case "/alpha/whoami":
                return Data(#"{"success":true,"org":{"id":"org-1"}}"#.utf8)
            case "/alpha/billing/subscriptions":
                throw QuotaFailure.temporary("Test subscription unavailable")
            case "/alpha/billing/credits":
                return Data(#"{"credits":{"monthlyCredits":70},"windowLimits":{"weekly":{"cap":35,"used":7,"resetAt":2200000123000}}}"#.utf8)
            case "/alpha/usage/summary":
                XCTFail("Summary must not be requested without subscription period")
                throw QuotaFailure.unavailable("Unexpected summary request")
            default:
                XCTFail("Unexpected Command Code endpoint")
                throw QuotaFailure.unavailable("Invalid test endpoint")
            }
        }
        let snapshot = try await adapter.fetch()
        XCTAssertNil(snapshot.monthlyResetAt)
        XCTAssertEqual(snapshot.windows.map(\.id), ["weekly"])
        XCTAssertEqual(snapshot.resetWindow?.resetsAt, Date(timeIntervalSince1970: 2_200_000_123))
        XCTAssertEqual(snapshot.remainingFraction, 0.8)
    }

    func testFetchPreservesRollingWindowsAndResetWhenSummaryFails() async throws {
        let formatter = ISO8601DateFormatter()
        let startText = formatter.string(from: Date().addingTimeInterval(-3 * 86_400))
        let endText = formatter.string(from: Date().addingTimeInterval(20 * 86_400))
        let credits = Data("""
            {
                "credits":{"monthlyCredits":70},
                "windowLimits":{
                    "fiveHour":{"cap":14,"used":2},
                    "weekly":{"cap":35,"used":7}
                }
            }
            """.utf8)
        let adapter = CommandCodeAdapter(key: "fixture") { url, _ in
            switch commandCodePath(url) {
            case "/alpha/whoami": return Data(#"{"success":true,"org":{"id":"org-1"}}"#.utf8)
            case "/alpha/billing/credits": return credits
            case "/alpha/billing/subscriptions":
                return Data("""
                    {"success":true,"data":{
                        "currentPeriodStart":"\(startText)",
                        "currentPeriodEnd":"\(endText)"
                    }}
                    """.utf8)
            case "/alpha/usage/summary":
                throw QuotaFailure.temporary("Test summary unavailable")
            default:
                XCTFail("Unexpected Command Code endpoint")
                throw QuotaFailure.unavailable("Invalid test endpoint")
            }
        }

        let snapshot = try await adapter.fetch()
        XCTAssertEqual(snapshot.windows.map(\.id), ["5h", "weekly"])
        XCTAssertEqual(snapshot.monthlyResetAt, QuotaJSON.date(endText))
        XCTAssertNil(snapshot.totalQuota)
    }

    func testWhoamiFailureStopsWithoutQueryingCredits() async {
        let adapter = CommandCodeAdapter(key: "fixture") { url, _ in
            if commandCodePath(url) == "/alpha/whoami" {
                throw QuotaFailure.authentication("Test identity rejected")
            }
            XCTFail("Credits must not be queried without whoami")
            throw QuotaFailure.unavailable("Unexpected Command Code endpoint")
        }

        do {
            _ = try await adapter.fetch()
            XCTFail("whoami failure must not look valid")
        } catch {
            XCTAssertEqual((error as? QuotaFailure)?.kind, .authentication)
        }
    }

    func testFetchOmitsUnusableSubscriptionEndAndKeepsCredits() async throws {
        let formatter = ISO8601DateFormatter()
        let pastStart = formatter.string(from: Date().addingTimeInterval(-10 * 86_400))
        let futureEnd = formatter.string(from: Date().addingTimeInterval(20 * 86_400))
        let futureStart = formatter.string(from: Date().addingTimeInterval(5 * 86_400))
        let expiredEnd = formatter.string(from: Date().addingTimeInterval(-2 * 86_400))
        let cases = [
            #"{"success":true,"data":null}"#,
            "{\"success\":true,\"data\":{\"currentPeriodEnd\":\"\(futureEnd)\"}}",
            "{\"success\":true,\"data\":{\"currentPeriodStart\":\"invalid\",\"currentPeriodEnd\":\"\(futureEnd)\"}}",
            "{\"success\":true,\"data\":{\"currentPeriodStart\":\"\(pastStart)\",\"currentPeriodEnd\":\"invalid\"}}",
            "{\"success\":true,\"data\":{\"currentPeriodStart\":\"\(futureStart)\",\"currentPeriodEnd\":\"\(futureEnd)\"}}",
            "{\"success\":true,\"data\":{\"currentPeriodStart\":\"\(pastStart)\",\"currentPeriodEnd\":\"\(expiredEnd)\"}}",
            "{\"success\":false,\"data\":{\"currentPeriodStart\":\"\(pastStart)\",\"currentPeriodEnd\":\"\(futureEnd)\"}}"
        ]
        for body in cases {
            let adapter = CommandCodeAdapter(key: "fixture") { url, _ in
                switch commandCodePath(url) {
                case "/alpha/whoami": return Data(#"{"success":true,"org":{"id":"org-1"}}"#.utf8)
                case "/alpha/billing/subscriptions": return Data(body.utf8)
                case "/alpha/usage/summary": return Data(#"{"totalCost":0}"#.utf8)
                default: return Data(#"{"credits":{"purchasedCredits":4.5}}"#.utf8)
                }
            }
            let snapshot = try await adapter.fetch()
            XCTAssertNil(snapshot.monthlyResetAt)
            XCTAssertEqual(snapshot.totalQuota?.remaining, 4.5)
        }
    }

    func testFetchDoesNotMaskCreditsFailureWithSubscriptionSuccess() async {
        let adapter = CommandCodeAdapter(key: "fixture") { url, _ in
            if commandCodePath(url) == "/alpha/whoami" {
                return Data(#"{"success":true,"org":{"id":"org-1"}}"#.utf8)
            }
            if commandCodePath(url) == "/alpha/billing/credits" {
                throw QuotaFailure.authentication("Test credits rejected")
            }
            return Data(#"{"success":true,"data":{"currentPeriodEnd":"2039-10-12T03:20:00+08:00"}}"#.utf8)
        }

        do {
            _ = try await adapter.fetch()
            XCTFail("A subscription date alone is not a quota")
        } catch {
            XCTAssertEqual((error as? QuotaFailure)?.kind, .authentication)
        }
    }

    func testMonthlyWindowUsesCreditsPlusPeriodUsage() throws {
        let fetchedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-15T00:00:00Z"))
        let snapshot = try CommandCodeAdapter.parse(
            Data("""
                {
                    "credits":{"monthlyCredits":12.5,"purchasedCredits":3,"freeCredits":0.5},
                    "windowLimits":{
                        "fiveHour":{"cap":14,"used":4,"resetAt":"2026-09-15T05:00:00Z"},
                        "weekly":{"cap":40,"used":12,"resetAt":"2026-09-19T00:00:00Z"}
                    }
                }
                """.utf8),
            subscription: Data("""
                {"success":true,"data":{
                    "status":"active",
                    "currentPeriodStart":"2026-09-01T00:00:00Z",
                    "currentPeriodEnd":"2026-10-01T00:00:00Z",
                    "planId":"fixture-plan"
                }}
                """.utf8),
            summary: Data(#"{"totalCost":7,"periodBasis":"billing-period"}"#.utf8),
            fetchedAt: fetchedAt
        )

        XCTAssertEqual(snapshot.windows.map(\.id), ["5h", "weekly", "monthly"])
        let monthly = try XCTUnwrap(snapshot.windows.last)
        XCTAssertEqual(monthly.title, "本月")
        XCTAssertEqual(monthly.durationSeconds, 2_592_000)
        XCTAssertEqual(monthly.clampedFraction, 16.0 / 23.0, accuracy: 0.0001)
        XCTAssertEqual(monthly.resetsAt, ISO8601DateFormatter().date(from: "2026-10-01T00:00:00Z"))
        XCTAssertNil(monthly.remainingAmount)
        XCTAssertNil(monthly.totalAmount)
        XCTAssertEqual(snapshot.resolvedRingWindow(preferredDurationSeconds: 2_592_000)?.id, "monthly")
        XCTAssertEqual(snapshot.monthlyResetAt, ISO8601DateFormatter().date(from: "2026-10-01T00:00:00Z"))
    }

    func testMonthlyWindowIsNotInventedWithoutUsageCostOrPositivePool() throws {
        let fetchedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-15T00:00:00Z"))
        let credits = Data("""
            {
                "credits":{"monthlyCredits":0,"purchasedCredits":0,"freeCredits":0},
                "windowLimits":{"fiveHour":{"cap":14,"used":0},"weekly":{"cap":35,"used":0}}
            }
            """.utf8)
        let subscription = Data("""
            {"success":true,"data":{
                "currentPeriodStart":"2026-09-01T00:00:00Z",
                "currentPeriodEnd":"2026-10-01T00:00:00Z"
            }}
            """.utf8)
        let noCost = try CommandCodeAdapter.parse(credits, subscription: subscription,
                                                   summary: Data("{}".utf8), fetchedAt: fetchedAt)
        XCTAssertEqual(noCost.windows.map(\.id), ["5h", "weekly"])

        let zeroPool = try CommandCodeAdapter.parse(credits, subscription: subscription,
                                                     summary: Data(#"{"totalCost":0}"#.utf8),
                                                     fetchedAt: fetchedAt)
        XCTAssertEqual(zeroPool.windows.map(\.id), ["5h", "weekly"])

        let invalidCredits = try CommandCodeAdapter.parse(
            Data("""
                {
                    "credits":{"monthlyCredits":"invalid","purchasedCredits":4},
                    "windowLimits":{"fiveHour":{"cap":14,"used":0},"weekly":{"cap":35,"used":0}}
                }
                """.utf8),
            subscription: subscription,
            summary: Data(#"{"totalCost":1}"#.utf8),
            fetchedAt: fetchedAt
        )
        XCTAssertEqual(invalidCredits.windows.map(\.id), ["5h", "weekly"])
    }

    func testExpiredOrIncompleteSubscriptionDoesNotCreateMonthlyWindow() throws {
        let fetchedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-15T00:00:00Z"))
        let credits = Data("""
            {
                "credits":{"monthlyCredits":70,"purchasedCredits":0,"freeCredits":0},
                "windowLimits":{"fiveHour":{"cap":14,"used":0},"weekly":{"cap":35,"used":0}}
            }
            """.utf8)
        let summary = Data(#"{"totalCost":0}"#.utf8)
        let subscriptions = [
            #"{"success":true,"data":{"currentPeriodStart":"2026-07-01T00:00:00Z","currentPeriodEnd":"2026-08-01T00:00:00Z"}}"#,
            #"{"success":true,"data":{"currentPeriodEnd":"2026-10-01T00:00:00Z"}}"#,
            #"{"success":true,"data":{"currentPeriodStart":"2026-09-20T00:00:00Z","currentPeriodEnd":"2026-10-01T00:00:00Z"}}"#
        ]

        for body in subscriptions {
            let snapshot = try CommandCodeAdapter.parse(
                credits,
                subscription: Data(body.utf8),
                summary: summary,
                fetchedAt: fetchedAt
            )
            XCTAssertEqual(snapshot.windows.map(\.id), ["5h", "weekly"])
            XCTAssertNil(snapshot.monthlyResetAt)
        }
    }

    func testActiveSubscriptionWithoutRollingWindowsStillShowsMonthlyTier() throws {
        let fetchedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-15T00:00:00Z"))
        let snapshot = try CommandCodeAdapter.parse(
            Data(#"{"credits":{"monthlyCredits":70,"purchasedCredits":0,"freeCredits":0}}"#.utf8),
            subscription: Data("""
                {"success":true,"data":{
                    "currentPeriodStart":"2026-09-01T00:00:00Z",
                    "currentPeriodEnd":"2026-10-01T00:00:00Z"
                }}
                """.utf8),
            summary: Data(#"{"totalCost":0}"#.utf8),
            fetchedAt: fetchedAt
        )

        XCTAssertEqual(snapshot.windows.map(\.id), ["monthly"])
        XCTAssertEqual(snapshot.windows[0].clampedFraction, 1)
        XCTAssertEqual(snapshot.monthlyResetAt, ISO8601DateFormatter().date(from: "2026-10-01T00:00:00Z"))
        XCTAssertNil(snapshot.totalQuota)
    }

    func testWindowsUseActualCapsAndResetTimes() throws {
        let fetchedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = try CommandCodeAdapter.parse(Data("""
            {
                "credits": {"monthlyCredits": 60},
                "windowLimits": {
                    "fiveHour": {"cap": 14, "used": 3.5, "resetAt": 1800000123000},
                    "weekly": {"cap": 35, "used": 0, "resetAt": "2027-02-01T12:00:00+08:00"}
                }
            }
            """.utf8), fetchedAt: fetchedAt)

        XCTAssertEqual(snapshot.provider, .commandCode)
        XCTAssertEqual(snapshot.fetchedAt, fetchedAt)
        XCTAssertEqual(snapshot.windows.map(\.id), ["5h", "weekly"])
        XCTAssertEqual(snapshot.windows.map(\.durationSeconds), [18_000, 604_800])
        XCTAssertEqual(snapshot.windows.map(\.remainingAmount), [10.5, 35])
        XCTAssertEqual(snapshot.windows.map(\.totalAmount), [14, 35])
        XCTAssertEqual(snapshot.windows.map(\.unit), ["credits", "credits"])
        XCTAssertEqual(snapshot.windows.map { QuotaPercentage.text($0.clampedFraction) }, ["75%", "100"])
        XCTAssertEqual(snapshot.ringWindow?.id, "weekly")
        XCTAssertEqual(snapshot.ringWindow?.resetsAt, ISO8601DateFormatter().date(from: "2027-02-01T04:00:00Z"))
        XCTAssertEqual(snapshot.resolvedRingWindow(preferredDurationSeconds: 18_000)?.resetsAt,
                       Date(timeIntervalSince1970: 1_800_000_123))
        XCTAssertEqual(snapshot.resetWindow?.resetsAt, ISO8601DateFormatter().date(from: "2027-02-01T04:00:00Z"))
        XCTAssertNil(snapshot.totalQuota)
        XCTAssertNil(snapshot.resetCredits)
    }

    func testOneWindowCanBeReturnedWithoutBalanceOrReset() throws {
        let snapshot = try CommandCodeAdapter.parse(Data("""
            {"data":{"windowLimits":{"fiveHour":null,"weekly":{"cap":"35","used":36,"resetAt":"invalid"}}}}
            """.utf8))
        XCTAssertEqual(snapshot.windows.map(\.id), ["weekly"])
        XCTAssertEqual(snapshot.remainingFraction, 0)
        XCTAssertEqual(snapshot.ringWindow?.remainingAmount, 0)
        XCTAssertNil(snapshot.ringWindow?.resetsAt)
    }

    func testReturnsCreditBalanceWithoutInventingTotalOrReset() throws {
        let snapshot = try CommandCodeAdapter.parse(Data("""
            {"data":{"credits":{"monthlyCredits":12,"purchasedCredits":"3.5","freeCredits":1,
            "monthlyResetAt":1800000123000,"windowLimits":null}}}
            """.utf8))
        XCTAssertTrue(snapshot.windows.isEmpty)
        let quota = try XCTUnwrap(snapshot.totalQuota)
        XCTAssertEqual(quota.remaining, 16.5)
        XCTAssertEqual(quota.unit, "credits")
        XCTAssertNil(quota.total)
        XCTAssertNil(quota.resetsAt)
    }

    func testZeroCreditBalanceIsValid() throws {
        let snapshot = try CommandCodeAdapter.parse(Data(#"{"credits":{"monthlyCredits":0}}"#.utf8))
        XCTAssertEqual(snapshot.totalQuota?.remaining, 0)
    }

    func testZeroCapWindowsDoNotHideAvailableQuota() throws {
        let oneWindow = try CommandCodeAdapter.parse(Data("""
            {"windowLimits":{"fiveHour":{"cap":0},"weekly":{"cap":35,"used":7}}}
            """.utf8))
        XCTAssertEqual(oneWindow.windows.map(\.id), ["weekly"])
        XCTAssertEqual(oneWindow.remainingFraction, 0.8)

        let creditsOnly = try CommandCodeAdapter.parse(Data("""
            {"credits":{"purchasedCredits":4.5},"windowLimits":{"fiveHour":{"cap":0,"used":0}}}
            """.utf8))
        XCTAssertTrue(creditsOnly.windows.isEmpty)
        XCTAssertEqual(creditsOnly.totalQuota?.remaining, 4.5)
    }

    func testResetSummaryUsesLongestWindowWithAnActualReset() throws {
        let snapshot = try CommandCodeAdapter.parse(Data("""
            {"windowLimits":{
                "fiveHour":{"cap":14,"used":0,"resetAt":1800000123000},
                "weekly":{"cap":35,"used":7}
            }}
            """.utf8))
        XCTAssertEqual(snapshot.resetWindow?.id, "5h")
        XCTAssertEqual(snapshot.resetWindow?.resetsAt, Date(timeIntervalSince1970: 1_800_000_123))
    }

    func testRejectedOrInvalidDataDoesNotLookLikeAValidQuota() {
        let bodies = [
            #"{"success":false,"credits":{"monthlyCredits":1}}"#,
            #"{"credits":{}}"#,
            #"{"credits":{"monthlyCredits":1,"purchasedCredits":"Infinity"}}"#,
            #"{"credits":{"monthlyCredits":1,"purchasedCredits":-1}}"#,
            #"{"credits":{"monthlyCredits":true}}"#,
            #"{"credits":{"monthlyCredits":1},"windowLimits":"unknown"}"#,
            #"{"credits":{"monthlyCredits":1},"windowLimits":{"fiveHour":{"cap":14}}}"#,
            #"{"windowLimits":{"fiveHour":{"cap":14,"used":0},"weekly":{"cap":-1,"used":0}}}"#
        ]
        for body in bodies {
            XCTAssertThrowsError(try CommandCodeAdapter.parse(Data(body.utf8))) { error in
                XCTAssertEqual((error as? QuotaFailure)?.kind, .unavailable)
            }
        }
    }
}
