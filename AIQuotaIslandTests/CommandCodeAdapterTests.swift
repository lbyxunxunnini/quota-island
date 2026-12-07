import XCTest
@testable import AIQuotaIsland

final class CommandCodeAdapterTests: XCTestCase {
    func testFetchUsesSubscriptionEndWithZeroRollingResetTimes() async throws {
        let credits = Data("""
            {"windowLimits":{
                "fiveHour":{"cap":14,"used":0,"resetAt":0},
                "weekly":{"cap":35,"used":0,"resetAt":0}
            }}
            """.utf8)
        let subscription = Data("""
            {"success":true,"data":{
                "currentPeriodStart":"2039-09-12T03:20:00+08:00",
                "currentPeriodEnd":"2039-10-12T03:20:00+08:00"
            }}
            """.utf8)
        let adapter = CommandCodeAdapter(key: "fixture") { url, _ in
            switch url {
            case "https://api.commandcode.ai/alpha/billing/credits": return credits
            case "https://api.commandcode.ai/alpha/billing/subscriptions": return subscription
            default:
                XCTFail("Unexpected Command Code endpoint")
                throw QuotaFailure.unavailable("Invalid test endpoint")
            }
        }

        let snapshot = try await adapter.fetch()
        let end = try XCTUnwrap(ISO8601DateFormatter().date(from: "2039-10-11T19:20:00Z"))
        XCTAssertEqual(snapshot.monthlyResetAt, end)
        XCTAssertEqual(snapshot.windows.map(\.id), ["5h", "weekly"])
        XCTAssertTrue(snapshot.windows.allSatisfy { $0.resetsAt == nil })
        XCTAssertEqual(snapshot.windows.map { QuotaPercentage.text($0.clampedFraction) }, ["100", "100"])
        XCTAssertNil(snapshot.resetWindow)
    }

    func testFetchPreservesRollingQuotaWhenSubscriptionRequestFails() async throws {
        let adapter = CommandCodeAdapter(key: "fixture") { url, _ in
            if url.hasSuffix("/subscriptions") {
                throw QuotaFailure.temporary("Test subscription unavailable")
            }
            return Data(#"{"windowLimits":{"weekly":{"cap":35,"used":7,"resetAt":2200000123000}}}"#.utf8)
        }
        let snapshot = try await adapter.fetch()
        XCTAssertNil(snapshot.monthlyResetAt)
        XCTAssertEqual(snapshot.resetWindow?.resetsAt, Date(timeIntervalSince1970: 2_200_000_123))
        XCTAssertEqual(snapshot.remainingFraction, 0.8)
    }

    func testFetchOmitsUnusableSubscriptionEndAndKeepsCredits() async throws {
        let cases = [
            #"{"success":true,"data":null}"#,
            #"{"success":true,"data":{"currentPeriodEnd":"invalid"}}"#,
            #"{"success":true,"data":{"currentPeriodEnd":"2000-01-01T00:00:00Z"}}"#,
            #"{"success":false,"data":{"currentPeriodEnd":"2039-10-12T03:20:00+08:00"}}"#
        ]
        for body in cases {
            let adapter = CommandCodeAdapter(key: "fixture") { url, _ in
                if url.hasSuffix("/subscriptions") { return Data(body.utf8) }
                return Data(#"{"credits":{"purchasedCredits":4.5}}"#.utf8)
            }
            let snapshot = try await adapter.fetch()
            XCTAssertNil(snapshot.monthlyResetAt)
            XCTAssertEqual(snapshot.totalQuota?.remaining, 4.5)
        }
    }

    func testFetchDoesNotMaskCreditsFailureWithSubscriptionSuccess() async {
        let adapter = CommandCodeAdapter(key: "fixture") { url, _ in
            if url.hasSuffix("/credits") { throw QuotaFailure.authentication("Test credits rejected") }
            return Data(#"{"success":true,"data":{"currentPeriodEnd":"2039-10-12T03:20:00+08:00"}}"#.utf8)
        }

        do {
            _ = try await adapter.fetch()
            XCTFail("A subscription date alone is not a quota")
        } catch {
            XCTAssertEqual((error as? QuotaFailure)?.kind, .authentication)
        }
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
        XCTAssertEqual(snapshot.ringWindow?.resetsAt, Date(timeIntervalSince1970: 1_800_000_123))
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
