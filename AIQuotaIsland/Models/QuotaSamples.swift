import Foundation

enum QuotaSamples {
    static func snapshot(for config: ProviderConfig, now: Date = Date()) -> QuotaSnapshot {
        if config.provider.isBalance {
            var result = QuotaSnapshot(provider: config.provider, windows: [], totalQuota: nil,
                                       resetCredits: nil, fetchedAt: now)
            result.balance = BalanceQuota(remaining: 50, currency: config.provider == .openRouter ? "USD" : "CNY")
            return result
        }
        if config.template == .single {
            if config.provider != .custom {
                return QuotaSnapshot(provider: config.provider,
                                     windows: [QuotaWindow(id: "5h", title: "5 小时", durationSeconds: 18_000,
                                                           remainingFraction: 0.8, resetsAt: now.addingTimeInterval(7200))],
                                     totalQuota: nil, resetCredits: nil, fetchedAt: now)
            }
            return QuotaSnapshot(provider: config.provider, windows: [],
                                 totalQuota: TotalQuota(remaining: 996_000_000, total: 1_000_000_000,
                                                       unit: "tokens", expiresAt: now.addingTimeInterval(2_592_000)),
                                 resetCredits: nil, fetchedAt: now)
        }
        if config.provider == .opencodeGo {
            let windows = [
                QuotaWindow(id: "rolling", title: "5 小时", durationSeconds: 18_000,
                            remainingFraction: 0.72, resetsAt: now.addingTimeInterval(7_200)),
                QuotaWindow(id: "weekly", title: "本周", durationSeconds: 604_800,
                            remainingFraction: 0.43, resetsAt: now.addingTimeInterval(345_600)),
                QuotaWindow(id: "monthly", title: "本月", durationSeconds: 2_592_000,
                            remainingFraction: 0.8, resetsAt: now.addingTimeInterval(1_728_000))
            ]
            return QuotaSnapshot(provider: .opencodeGo, windows: windows, totalQuota: nil,
                                 resetCredits: nil, fetchedAt: now)
        }
        if config.provider == .commandCode {
            var fiveHour = QuotaWindow(id: "5h", title: "5 小时", durationSeconds: 18_000,
                                       remainingFraction: 0.75, resetsAt: nil)
            fiveHour.remainingAmount = 10.5
            fiveHour.totalAmount = 14
            fiveHour.unit = "credits"
            var weekly = QuotaWindow(id: "weekly", title: "每周", durationSeconds: 604_800,
                                     remainingFraction: 1, resetsAt: nil)
            weekly.remainingAmount = 35
            weekly.totalAmount = 35
            weekly.unit = "credits"
            let monthlyReset = now.addingTimeInterval(1_728_000)
            let monthly = QuotaWindow(id: "monthly", title: "本月", durationSeconds: 2_592_000,
                                      remainingFraction: 0.9, resetsAt: monthlyReset)
            var snapshot = QuotaSnapshot(provider: .commandCode, windows: [fiveHour, weekly, monthly],
                                         totalQuota: nil, resetCredits: nil, fetchedAt: now)
            snapshot.monthlyResetAt = monthlyReset
            return snapshot
        }
        let windows = [
            QuotaWindow(id: "5h", title: "5 小时", durationSeconds: 18_000, remainingFraction: 0.8,
                        resetsAt: now.addingTimeInterval(7_200)),
            QuotaWindow(id: "week", title: "本周", durationSeconds: 604_800, remainingFraction: 0.6,
                        resetsAt: now.addingTimeInterval(345_600))
        ]
        return QuotaSnapshot(provider: config.provider, windows: windows, totalQuota: nil,
                             resetCredits: config.provider == .codex ? ResetCredits(availableCount: 2, expiresAt: nil) : nil,
                             fetchedAt: now)
    }
}
