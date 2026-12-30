import Foundation
import SwiftUI

// MARK: - Provider identity

enum ProviderKind: String, CaseIterable, Codable {
    case claude
    case chatgpt
    case opencodeGo

    var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .chatgpt: return "ChatGPT"
        case .opencodeGo: return "OpenCode Go"
        }
    }

    var monogram: String {
        switch self {
        case .claude: return "C"
        case .chatgpt: return "G"
        case .opencodeGo: return "O"
        }
    }

    var brandColor: Color {
        switch self {
        case .claude: return Color(red: 0.85, green: 0.47, blue: 0.34)      // Anthropic clay
        case .chatgpt: return Color(red: 0.06, green: 0.64, blue: 0.50)     // OpenAI teal
        case .opencodeGo: return Color(red: 0.55, green: 0.45, blue: 0.95)  // violet
        }
    }
}

// MARK: - Fetch state

enum FetchState: String, Codable {
    case live
    case stale          // showing last good values; a refresh failed
    case signedOut      // no credentials found
    case expired        // credentials present but token expired / rejected
    case apiKey         // Claude signed in with an API key (no plan limits)
    case noSubscription // OpenCode Go key without an active subscription
    case rateLimited    // provider asked us to back off (429)
    case unreachable    // network / other HTTP failure

    var remedy: String {
        switch self {
        case .live: return ""
        case .stale: return "Showing last known values"
        case .signedOut: return "Not signed in"
        case .expired: return "Sign-in expired — open the provider app once to refresh it"
        case .apiKey: return "API-key sign-in — no plan limits to show"
        case .noSubscription: return "No active OpenCode Go subscription for this key"
        case .rateLimited: return "Provider rate-limited us — backing off"
        case .unreachable: return "Couldn't reach the provider"
        }
    }
}

// MARK: - Usage model

struct UsageWindow: Codable, Identifiable, Equatable {
    var id: String { label }
    var label: String
    var usedPercent: Double          // 0...100, clamped
    var resetsAt: Date?

    var clampedPercent: Double { min(max(usedPercent, 0), 100) }

    init(label: String, usedPercent: Double, resetsAt: Date?) {
        self.label = label
        self.usedPercent = min(max(usedPercent, 0), 100)
        self.resetsAt = resetsAt
    }
}

struct ProviderSnapshot: Codable, Identifiable {
    var kind: ProviderKind
    var plan: String?
    var windows: [UsageWindow]
    var footnote: String?
    var state: FetchState
    var fetchedAt: Date
    var warnPercent: Double?       // provider-supplied thresholds, if any
    var criticalPercent: Double?
    var retryAfterSeconds: Int?
    /// When `state == .stale`, the underlying failure that caused it
    /// (e.g. .rateLimited, .expired) so the UI can say *why* it's stale.
    var failureState: FetchState? = nil

    var id: ProviderKind { kind }

    var worstPercent: Double {
        windows.map(\.clampedPercent).max() ?? 0
    }

    var hasWindows: Bool { !windows.isEmpty }

    func severityColor(for percent: Double) -> Color {
        let warn = warnPercent ?? 60
        let critical = criticalPercent ?? 85
        if percent >= 100 { return Color(red: 1.0, green: 0.27, blue: 0.23) }       // red — limit reached
        if percent >= critical { return Color(red: 1.0, green: 0.45, blue: 0.20) }  // orange
        if percent >= warn { return Color(red: 1.0, green: 0.62, blue: 0.20) }      // amber
        return Color(red: 0.30, green: 0.85, blue: 0.45)                            // green
    }

    var worstColor: Color { severityColor(for: worstPercent) }
}

// MARK: - Date helpers

enum DateParsing {
    private static let withFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parse(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return withFractional.date(from: raw) ?? plain.date(from: raw)
    }

    static func parseFlexible(_ raw: String?) -> Date? {
        if let d = parse(raw) { return d }
        if let raw, let secs = Double(raw) { return Date(timeIntervalSince1970: secs) }
        return nil
    }
}

/// "2h 13m left", "1d 4h left", "reset pending" — used next to reset bars.
func resetCountdown(_ date: Date?, now: Date = Date()) -> String {
    guard let date else { return "no reset scheduled" }
    let seconds = date.timeIntervalSince(now)
    if seconds <= 0 { return "reset pending" }
    let totalMinutes = Int(seconds / 60)
    if totalMinutes < 60 { return "\(max(totalMinutes, 1))m left" }
    let hours = totalMinutes / 60
    let minutes = totalMinutes % 60
    if hours < 48 { return minutes > 0 ? "\(hours)h \(minutes)m left" : "\(hours)h left" }
    return "\(hours / 24)d \(hours % 24)h left"
}

/// "Fri 23:00" style absolute reset label.
func resetAbsolute(_ date: Date?) -> String {
    guard let date else { return "" }
    let f = DateFormatter()
    f.dateFormat = "EEE HH:mm"
    return f.string(from: date)
}
