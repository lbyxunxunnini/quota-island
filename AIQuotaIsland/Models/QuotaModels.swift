import Foundation

enum ProviderID: String, CaseIterable, Codable, Sendable, Identifiable {
    case codex
    case opencodeGo
    case commandCode
    case deepSeek, kimi, glm, miniMax, openRouter, stepFun, custom

    var id: String { rawValue }

    var defaultName: String {
        switch self {
        case .codex: "ChatGPT"
        case .opencodeGo: "OpenCode Go"
        case .commandCode: "Command Code"
        case .deepSeek: "DeepSeek"
        case .kimi: "Kimi"
        case .glm: "智谱GLM"
        case .miniMax: "MiniMax"
        case .openRouter: "OpenRouter"
        case .stepFun: "阶跃星辰"
        case .custom: "自定义"
        }
    }

    var compactSymbol: String {
        switch self {
        case .codex: "G"
        case .opencodeGo: "O"
        case .commandCode: "C"
        case .deepSeek: "D"
        case .kimi: "K"
        case .glm: "智"
        case .miniMax: "M"
        case .openRouter: "O₂"
        case .stepFun: "阶"
        case .custom: "自"
        }
    }
}

struct QuotaWindow: Identifiable, Sendable {
    let id: String
    let title: String
    let durationSeconds: Int?
    let remainingFraction: Double
    let resetsAt: Date?
    var remainingAmount: Double? = nil
    var totalAmount: Double? = nil
    var unit: String? = nil

    var clampedFraction: Double { min(1, max(0, remainingFraction)) }
}

struct TotalQuota: Sendable {
    let remaining: Double
    let total: Double?
    let unit: String
    let expiresAt: Date?
    var resetsAt: Date? = nil

    var remainingFraction: Double? {
        guard let total, total.isFinite, total > 0 else { return nil }
        return min(1, max(0, remaining / total))
    }
}

struct BalanceQuota: Sendable {
    let remaining: Double
    let currency: String
}

struct ResetCredits: Sendable {
    let availableCount: Int
    let expiresAt: Date?
}

struct QuotaSnapshot: Sendable {
    let provider: ProviderID
    let windows: [QuotaWindow]
    let totalQuota: TotalQuota?
    let resetCredits: ResetCredits?
    let fetchedAt: Date
    var balance: BalanceQuota? = nil
    var planName: String? = nil
    var extra: String? = nil
    var monthlyResetAt: Date? = nil

    var shortestWindow: QuotaWindow? {
        QuotaWindowResolver.shortest(in: windows)
    }

    var ringWindow: QuotaWindow? {
        resolvedRingWindow(preferredDurationSeconds: nil)
    }

    func resolvedRingWindow(preferredDurationSeconds: Int?) -> QuotaWindow? {
        QuotaWindowResolver.ringWindow(in: windows, preferredDurationSeconds: preferredDurationSeconds)
    }

    func displayRingWindow(template: CardTemplate, preferredDurationSeconds: Int?) -> QuotaWindow? {
        template == .single ? shortestWindow : resolvedRingWindow(preferredDurationSeconds: preferredDurationSeconds)
    }

    var remainingFraction: Double? {
        ringFraction(preferredDurationSeconds: nil)
    }

    func ringFraction(preferredDurationSeconds: Int?) -> Double? {
        resolvedRingWindow(preferredDurationSeconds: preferredDurationSeconds)?.clampedFraction
            ?? totalQuota?.remainingFraction
    }

    func displayRingFraction(template: CardTemplate, preferredDurationSeconds: Int?) -> Double? {
        displayRingWindow(template: template, preferredDurationSeconds: preferredDurationSeconds)?.clampedFraction
            ?? totalQuota?.remainingFraction
    }

    var isLargeCard: Bool { windows.count > 1 || resetCredits != nil }

    var resetWindow: QuotaWindow? {
        if provider == .codex {
            return windows.first { $0.durationSeconds == 604_800 }
        }
        if provider == .commandCode {
            return windows.filter { $0.resetsAt != nil }
                .max { ($0.durationSeconds ?? 0) < ($1.durationSeconds ?? 0) }
        }
        return windows.max { ($0.durationSeconds ?? 0) < ($1.durationSeconds ?? 0) }
    }
}

enum QuotaWindowResolver {
    static let defaultRingDurationSeconds = 604_800

    static func shortest(in windows: [QuotaWindow]) -> QuotaWindow? {
        windows.min { ($0.durationSeconds ?? .max) < ($1.durationSeconds ?? .max) }
    }

    static func ordered(_ windows: [QuotaWindow]) -> [QuotaWindow] {
        windows.filter { $0.durationSeconds != nil }
            .sorted { ($0.durationSeconds ?? .max) < ($1.durationSeconds ?? .max) }
    }

    static func ringWindow(in windows: [QuotaWindow], preferredDurationSeconds: Int?) -> QuotaWindow? {
        guard !windows.isEmpty else { return nil }
        if let preferredDurationSeconds,
           let selected = windows.first(where: { $0.durationSeconds == preferredDurationSeconds }) {
            return selected
        }
        return windows.first { $0.durationSeconds == defaultRingDurationSeconds }
            ?? shortest(in: windows)
    }
}

enum QuotaPercentage {
    static func whole(_ fraction: Double) -> Int? {
        guard fraction.isFinite else { return nil }
        return Int((min(1, max(0, fraction)) * 100).rounded(.down))
    }

    static func text(_ fraction: Double) -> String {
        guard let value = whole(fraction) else { return "—" }
        return value == 100 ? "100" : "\(value)%"
    }
}

enum QuotaFailureKind: Sendable, Equatable {
    case authentication
    case expired
    case unavailable
    case temporary
}

struct QuotaFailure: Error, Sendable {
    let kind: QuotaFailureKind
    let message: String

    static func authentication(_ message: String) -> Self { .init(kind: .authentication, message: message) }
    static func expired(_ message: String) -> Self { .init(kind: .expired, message: message) }
    static func unavailable(_ message: String) -> Self { .init(kind: .unavailable, message: message) }
    static func temporary(_ message: String) -> Self { .init(kind: .temporary, message: message) }
}

protocol QuotaAdapter: Sendable {
    var provider: ProviderID { get }
    func fetch() async throws -> QuotaSnapshot
}

enum QuotaDateParser {
    static func parse(_ value: String?) -> Date? {
        guard let value else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: value) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: value) { return date }
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.timeZone = TimeZone(identifier: "Asia/Shanghai")
        local.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return local.date(from: value)
    }
}
