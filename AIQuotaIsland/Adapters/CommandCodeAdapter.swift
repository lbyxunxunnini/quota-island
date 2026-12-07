import Foundation

struct CommandCodeAdapter: QuotaAdapter {
    let provider = ProviderID.commandCode
    private let key: String
    private let request: @Sendable (String, String) async throws -> Data

    private static let creditsURL = "https://api.commandcode.ai/alpha/billing/credits"
    private static let subscriptionsURL = "https://api.commandcode.ai/alpha/billing/subscriptions"

    init(key: String, request: @escaping @Sendable (String, String) async throws -> Data = { url, key in
        try await QuotaHTTPClient.get(url, key: key, label: "Command Code")
    }) {
        self.key = key
        self.request = request
    }

    func fetch() async throws -> QuotaSnapshot {
        try QuotaHTTPClient.validateCredential(key, label: "Command Code")
        async let subscription = request(Self.subscriptionsURL, key)
        let credits = try await request(Self.creditsURL, key)
        var snapshot = try Self.parse(credits)
        // A missing subscription must not prevent the credits and rolling windows from updating.
        if let data = try? await subscription {
            snapshot.monthlyResetAt = Self.monthlyReset(from: data, after: snapshot.fetchedAt)
        }
        try Task.checkCancellation()
        return snapshot
    }

    private struct SubscriptionResponse: Decodable {
        struct Period: Decodable {
            let currentPeriodEnd: String?
        }

        let success: Bool
        let data: Period?
    }

    private static func monthlyReset(from data: Data, after now: Date) -> Date? {
        guard let response = try? JSONDecoder().decode(SubscriptionResponse.self, from: data),
              response.success,
              let end = QuotaJSON.date(response.data?.currentPeriodEnd),
              end > now, end <= .distantFuture else { return nil }
        return end
    }

    static func parse(_ data: Data, fetchedAt: Date = Date()) throws -> QuotaSnapshot {
        let root = try QuotaJSON.object(data)
        let payload = root["data"] as? [String: Any]
        if root["success"] as? Bool == false || payload?["success"] as? Bool == false {
            throw QuotaFailure.unavailable("Command Code 额度查询失败")
        }

        let dataCredits = payload?["credits"] as? [String: Any]
        let credits = root["credits"] as? [String: Any] ?? dataCredits
        let limitsValue = [root["windowLimits"], payload?["windowLimits"],
                           credits?["windowLimits"], dataCredits?["windowLimits"]]
            .compactMap { $0 }.first { !($0 is NSNull) }
        let limits = limitsValue as? [String: Any]
        if limitsValue != nil && limits == nil {
            throw QuotaFailure.unavailable("Command Code 周期额度格式无效")
        }

        let windows = try [
            window(id: "5h", title: "5 小时", duration: 18_000,
                   value: limits?["fiveHour"]),
            window(id: "weekly", title: "每周", duration: 604_800,
                   value: limits?["weekly"])
        ].compactMap { $0 }

        if !windows.isEmpty {
            return try QuotaJSON.snapshot(.commandCode, windows: windows, now: fetchedAt)
        }

        let balances = try ["monthlyCredits", "purchasedCredits", "freeCredits"].compactMap { field -> Double? in
            guard let value = credits?[field], !(value is NSNull) else { return nil }
            guard let amount = QuotaJSON.number(value), amount >= 0 else {
                throw QuotaFailure.unavailable("Command Code credits 数值无效")
            }
            return amount
        }
        let remaining = balances.reduce(0, +)
        guard !balances.isEmpty, remaining.isFinite else {
            throw QuotaFailure.unavailable("Command Code 未返回有效的 credits 余额")
        }
        let quota = TotalQuota(remaining: remaining, total: nil, unit: "credits", expiresAt: nil)
        return QuotaSnapshot(provider: .commandCode, windows: [], totalQuota: quota,
                             resetCredits: nil, fetchedAt: fetchedAt)
    }

    private static func window(id: String, title: String, duration: Int, value: Any?) throws -> QuotaWindow? {
        guard let value, !(value is NSNull) else { return nil }
        guard let fields = value as? [String: Any],
              let cap = QuotaJSON.number(fields["cap"]), cap >= 0 else {
            throw QuotaFailure.unavailable("Command Code 周期额度上限无效")
        }
        // Zero cap means there is no quota for this window.
        guard cap > 0 else { return nil }
        guard let used = QuotaJSON.number(fields["used"]), used >= 0 else {
            throw QuotaFailure.unavailable("Command Code 周期额度数值无效")
        }
        let remaining = max(0, cap - used)
        let resetsAt = QuotaJSON.date(fields["resetAt"]).flatMap { $0 <= .distantFuture ? $0 : nil }
        var window = QuotaWindow(
            id: id,
            title: title,
            durationSeconds: duration,
            remainingFraction: remaining / cap,
            resetsAt: resetsAt
        )
        window.remainingAmount = remaining
        window.totalAmount = cap
        window.unit = "credits"
        return window
    }
}
