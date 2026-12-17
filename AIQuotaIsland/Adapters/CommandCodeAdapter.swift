import Foundation

struct CommandCodeAdapter: QuotaAdapter {
    let provider = ProviderID.commandCode
    private let key: String
    private let request: @Sendable (String, String) async throws -> Data

    private static let baseURL = "https://api.commandcode.ai"

    init(key: String, request: @escaping @Sendable (String, String) async throws -> Data = { url, key in
        try await QuotaHTTPClient.get(url, key: key, label: "Command Code")
    }) {
        self.key = key
        self.request = request
    }

    func fetch() async throws -> QuotaSnapshot {
        try QuotaHTTPClient.validateCredential(key, label: "Command Code")
        let whoami = try await request(Self.endpoint("/alpha/whoami", query: [("limits", "1")]), key)
        let orgID = Self.orgID(from: whoami)
        let orgQuery = orgID.map { [("orgId", $0)] } ?? []

        async let creditsTask = request(Self.endpoint("/alpha/billing/credits", query: orgQuery), key)
        async let subscriptionTask = request(Self.endpoint("/alpha/billing/subscriptions", query: orgQuery), key)
        let credits = try await creditsTask
        let subscription: Data?
        do {
            subscription = try await subscriptionTask
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            subscription = nil
        }

        let fetchedAt = Date()
        let period = subscription.flatMap { Self.subscriptionPeriod($0, now: fetchedAt) }
        var summary: Data?
        if let period {
            var query: [(String, String)] = [("since", period.start)]
            if let orgID { query.append(("orgId", orgID)) }
            do {
                summary = try await request(Self.endpoint("/alpha/usage/summary", query: query), key)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                summary = nil
            }
        }

        let snapshot = try Self.parse(credits, subscription: subscription, summary: summary, fetchedAt: fetchedAt)
        try Task.checkCancellation()
        return snapshot
    }

    private struct SubscriptionPeriod {
        let start: String
        let end: Date
    }

    private struct SubscriptionResponse: Decodable {
        struct Period: Decodable {
            let currentPeriodStart: String?
            let currentPeriodEnd: String?
        }

        let success: Bool?
        let data: Period?
    }

    private static func subscriptionPeriod(_ data: Data, now: Date) -> SubscriptionPeriod? {
        guard let response = try? JSONDecoder().decode(SubscriptionResponse.self, from: data),
              response.success != false,
              let period = response.data,
              let start = period.currentPeriodStart,
              let startDate = QuotaJSON.date(start),
              let end = QuotaJSON.date(period.currentPeriodEnd),
              startDate < end,
              startDate <= now,
              end > now,
              end <= .distantFuture else { return nil }
        return SubscriptionPeriod(start: start, end: end)
    }

    private static func endpoint(_ path: String, query: [(String, String)]) -> String {
        var components = URLComponents(string: baseURL + path)!
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        }
        return components.string!
    }

    private static func orgID(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let org = root["org"] as? [String: Any],
              let id = org["id"] as? String else { return nil }
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func parse(_ data: Data, subscription: Data? = nil, summary: Data? = nil,
                      fetchedAt: Date = Date()) throws -> QuotaSnapshot {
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

        var windows = try [
            window(id: "5h", title: "5 小时", duration: 18_000,
                   value: limits?["fiveHour"]),
            window(id: "weekly", title: "每周", duration: 604_800,
                   value: limits?["weekly"])
        ].compactMap { $0 }

        let period = subscription.flatMap { subscriptionPeriod($0, now: fetchedAt) }
        if let monthly = monthlyWindow(credits: credits, period: period, summary: summary) {
            windows.append(monthly)
        }
        if !windows.isEmpty {
            var snapshot = try QuotaJSON.snapshot(.commandCode, windows: windows, now: fetchedAt)
            snapshot.monthlyResetAt = period?.end
            return snapshot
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
        var snapshot = QuotaSnapshot(provider: .commandCode, windows: [], totalQuota: quota,
                                     resetCredits: nil, fetchedAt: fetchedAt)
        snapshot.monthlyResetAt = period?.end
        return snapshot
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

    private static func monthlyWindow(credits: [String: Any]?, period: SubscriptionPeriod?,
                                      summary: Data?) -> QuotaWindow? {
        guard let credits,
              let period,
              let totalCost = summary.flatMap(summaryTotalCost),
              totalCost >= 0 else { return nil }
        var values: [Double] = []
        for field in ["monthlyCredits", "purchasedCredits", "freeCredits"] {
            guard let raw = credits[field], !(raw is NSNull) else { continue }
            guard let amount = QuotaJSON.number(raw), amount >= 0 else { return nil }
            values.append(amount)
        }
        guard !values.isEmpty else { return nil }
        let remaining = values.reduce(0, +)
        let pool = totalCost + remaining
        guard pool.isFinite, pool > 0 else { return nil }
        return QuotaWindow(
            id: "monthly",
            title: "本月",
            durationSeconds: 2_592_000,
            remainingFraction: remaining / pool,
            resetsAt: period.end
        )
    }

    private static func summaryTotalCost(_ data: Data) -> Double? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return QuotaJSON.number(root["totalCost"])
    }
}
