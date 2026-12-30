import Foundation

// MARK: - HTTP plumbing

struct HTTPResult {
    var status: Int
    var data: Data
    var retryAfterSeconds: Int?
}

enum HTTPClient {
    static func get(_ urlString: String, headers: [(String, String)]) async -> HTTPResult? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            var retryAfter: Int?
            if let raw = http.value(forHTTPHeaderField: "Retry-After") {
                retryAfter = Int(raw)
            }
            return HTTPResult(status: http.statusCode, data: data, retryAfterSeconds: retryAfter)
        } catch {
            return nil
        }
    }

    /// Fallback transport used only when Anthropic's edge rejects URLSession's
    /// TLS fingerprint with a 403 (observed with some HTTP clients; the system
    /// curl binary is accepted).
    static func getViaCurl(_ urlString: String, headers: [(String, String)]) async -> HTTPResult? {
        await Task.detached {
            var args = ["-s", "-w", "\n__HTTP__:%{http_code}"]
            for (field, value) in headers {
                args += ["-H", "\(field): \(value)"]
            }
            args.append(urlString)
            guard let raw = Credentials.runProcess("/usr/bin/curl", args, timeout: 20),
                  let separator = raw.range(of: "\n__HTTP__:", options: .backwards)
            else { return nil }
            let body = String(raw[..<separator.lowerBound])
            let code = Int(raw[separator.upperBound...].trimmingCharacters(in: .whitespaces)) ?? 0
            return HTTPResult(status: code, data: Data(body.utf8), retryAfterSeconds: nil)
        }.value
    }
}

private func failureSnapshot(_ kind: ProviderKind, _ state: FetchState,
                             plan: String? = nil, retryAfter: Int? = nil) -> ProviderSnapshot {
    ProviderSnapshot(kind: kind, plan: plan, windows: [], footnote: nil,
                     state: state, fetchedAt: Date(),
                     warnPercent: nil, criticalPercent: nil, retryAfterSeconds: retryAfter)
}

private func state(forStatus status: Int, forbidden: FetchState = .unreachable) -> FetchState {
    switch status {
    case 401: return .expired
    case 403: return forbidden
    case 429: return .rateLimited
    default: return .unreachable
    }
}

// MARK: - Claude

enum ClaudeProvider {
    static let endpoint = "https://api.anthropic.com/api/oauth/usage"

    static func fetch() async -> ProviderSnapshot {
        if Credentials.claudeUsesAPIKey {
            return failureSnapshot(.claude, .apiKey)
        }
        let access = await Task.detached { Credentials.readClaude() }.value
        guard let access else {
            return failureSnapshot(.claude, Credentials.claudeUsesAPIKey ? .apiKey : .signedOut)
        }
        if let expires = access.expiresAt, expires < Date() {
            return failureSnapshot(.claude, .expired, plan: access.plan)
        }
        let headers = [
            ("Authorization", "Bearer \(access.token)"),
            ("anthropic-beta", "oauth-2025-04-20"),
            ("Content-Type", "application/json"),
        ]
        var result = await HTTPClient.get(endpoint, headers: headers)
        if result?.status == 403 {
            result = await HTTPClient.getViaCurl(endpoint, headers: headers)
        }
        guard let result else { return failureSnapshot(.claude, .unreachable, plan: access.plan) }
        guard result.status == 200 else {
            return failureSnapshot(.claude, state(forStatus: result.status),
                                   plan: access.plan, retryAfter: result.retryAfterSeconds)
        }
        do {
            return try parse(data: result.data, plan: access.plan)
        } catch {
            return failureSnapshot(.claude, .unreachable, plan: access.plan)
        }
    }

    // MARK: Parsing (pure, fixture-tested)

    struct WindowDTO: Decodable {
        var utilization: Double?
        var utilizationPrecise: Double?
        var resetsAtRaw: String?
        enum CodingKeys: String, CodingKey {
            case utilization
            case utilizationPrecise = "utilization_precise"
            case resetsAtRaw = "resets_at"
        }
        var percent: Double? { utilizationPrecise ?? utilization }   // 0...100 scale (spike-verified)
        var resetsAt: Date? { DateParsing.parse(resetsAtRaw) }
    }

    struct LimitDTO: Decodable {
        var kind: String?
        var percent: Double?
        var resetsAt: Date?
        var scopeModelName: String?
        enum CodingKeys: String, CodingKey {
            case kind, percent, scope
            case resetsAt = "resets_at"
        }
        struct ScopeDTO: Decodable {
            var model: ModelDTO?
            struct ModelDTO: Decodable {
                var displayName: String?
                enum CodingKeys: String, CodingKey { case displayName = "display_name" }
            }
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            kind = try c.decodeIfPresent(String.self, forKey: .kind)
            percent = try c.decodeIfPresent(Double.self, forKey: .percent)
            // resets_at may be an ISO-8601 string or an epoch number depending on era.
            if let s = try? c.decode(String.self, forKey: .resetsAt) {
                resetsAt = DateParsing.parse(s)
            } else if let n = try? c.decode(Double.self, forKey: .resetsAt) {
                resetsAt = Date(timeIntervalSince1970: n)
            } else {
                resetsAt = nil
            }
            if let scope = try? c.decodeIfPresent(ScopeDTO.self, forKey: .scope) {
                scopeModelName = scope.model?.displayName
            }
        }
    }

    struct MeterDTO: Decodable {
        var warning: Double?
        var critical: Double?
    }

    struct ExtraUsageDTO: Decodable {
        var isEnabled: Bool?
        enum CodingKeys: String, CodingKey { case isEnabled = "is_enabled" }
    }

    struct ResponseDTO: Decodable {
        var fiveHour: WindowDTO?
        var sevenDay: WindowDTO?
        var sevenDayOpus: WindowDTO?
        var sevenDaySonnet: WindowDTO?
        var sevenDayOauthApps: WindowDTO?
        var limits: [LimitDTO]?
        var meter: MeterDTO?
        var extraUsage: ExtraUsageDTO?
        enum CodingKeys: String, CodingKey {
            case fiveHour = "five_hour"
            case sevenDay = "seven_day"
            case sevenDayOpus = "seven_day_opus"
            case sevenDaySonnet = "seven_day_sonnet"
            case sevenDayOauthApps = "seven_day_oauth_apps"
            case limits, meter
            case extraUsage = "extra_usage"
        }
    }

    static func parse(data: Data, plan: String?, fetchedAt: Date = Date()) throws -> ProviderSnapshot {
        let dto = try JSONDecoder().decode(ResponseDTO.self, from: data)
        var windows: [UsageWindow] = []
        func add(_ label: String, _ w: WindowDTO?) {
            guard let w, let p = w.percent else { return }
            windows.append(UsageWindow(label: label, usedPercent: p, resetsAt: w.resetsAt))
        }
        add("Session · 5h", dto.fiveHour)
        add("Week · all models", dto.sevenDay)

        let scoped = (dto.limits ?? []).filter { ($0.kind ?? "").contains("scoped") && $0.percent != nil }
        if !scoped.isEmpty {
            for lim in scoped {
                let name = lim.scopeModelName.map { "Week · \($0)" } ?? "Week · scoped"
                windows.append(UsageWindow(label: name, usedPercent: lim.percent ?? 0, resetsAt: lim.resetsAt))
            }
        } else {
            add("Week · Opus", dto.sevenDayOpus)
            add("Week · Sonnet", dto.sevenDaySonnet)
        }
        add("Week · Claude Code only", dto.sevenDayOauthApps)

        let footnote = dto.extraUsage?.isEnabled == true
            ? "Extra usage on — overage is billed to credits"
            : nil

        return ProviderSnapshot(
            kind: .claude, plan: plan, windows: windows, footnote: footnote,
            state: .live, fetchedAt: fetchedAt,
            warnPercent: dto.meter?.warning, criticalPercent: dto.meter?.critical,
            retryAfterSeconds: nil
        )
    }
}

// MARK: - ChatGPT (Plus/Pro via Codex pool)

enum ChatGPTProvider {
    static let endpoint = "https://chatgpt.com/backend-api/wham/usage"

    static func fetch() async -> ProviderSnapshot {
        let access = await Task.detached { Credentials.readOpenAI() }.value
        guard let access else { return failureSnapshot(.chatgpt, .signedOut) }
        if let expires = access.expiresAt, expires < Date() {
            return failureSnapshot(.chatgpt, .expired)
        }
        var headers: [(String, String)] = [
            ("Authorization", "Bearer \(access.token)"),
            ("Accept", "application/json"),
        ]
        if let account = access.accountID {
            headers.append(("ChatGPT-Account-Id", account))
        }
        guard let result = await HTTPClient.get(endpoint, headers: headers) else {
            return failureSnapshot(.chatgpt, .unreachable)
        }
        guard result.status == 200 else {
            return failureSnapshot(.chatgpt, state(forStatus: result.status),
                                   retryAfter: result.retryAfterSeconds)
        }
        do {
            return try parse(data: result.data)
        } catch {
            return failureSnapshot(.chatgpt, .unreachable)
        }
    }

    struct WindowDTO: Decodable {
        var usedPercent: Double?
        var resetAt: Double?
        var limitWindowSeconds: Double?
        enum CodingKeys: String, CodingKey {
            case usedPercent = "used_percent"
            case resetAt = "reset_at"
            case limitWindowSeconds = "limit_window_seconds"
        }
        var resetsAt: Date? { resetAt.map { Date(timeIntervalSince1970: $0) } }
    }

    struct FlexibleValue: Decodable {
        var stringValue: String?
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let s = try? c.decode(String.self) { stringValue = s }
            else if let n = try? c.decode(Double.self) { stringValue = String(n) }
            else { stringValue = nil }
        }
    }

    struct ResponseDTO: Decodable {
        var planType: String?
        var rateLimit: RateLimitDTO?
        var codeReview: RateLimitDTO?
        var credits: CreditsDTO?
        var resetCredits: ResetCreditsDTO?
        enum CodingKeys: String, CodingKey {
            case planType = "plan_type"
            case rateLimit = "rate_limit"
            case codeReview = "code_review_rate_limit"
            case credits
            case resetCredits = "rate_limit_reset_credits"
        }
        struct RateLimitDTO: Decodable {
            var primary: WindowDTO?
            var secondary: WindowDTO?
            enum CodingKeys: String, CodingKey {
                case primary = "primary_window"
                case secondary = "secondary_window"
            }
        }
        struct CreditsDTO: Decodable {
            var hasCredits: Bool?
            var unlimited: Bool?
            var balance: FlexibleValue?
            enum CodingKeys: String, CodingKey {
                case hasCredits = "has_credits"
                case unlimited, balance
            }
        }
        struct ResetCreditsDTO: Decodable {
            var availableCount: Int?
            enum CodingKeys: String, CodingKey { case availableCount = "available_count" }
        }
    }

    static func windowLabel(seconds: Double?) -> String {
        guard let seconds else { return "Window" }
        switch seconds {
        case 18000: return "Session · 5h"
        case 604800: return "Week"
        default:
            if seconds < 3600 { return "\(Int(seconds / 60))m window" }
            if seconds < 86400 { return "\(Int(seconds / 3600))h window" }
            let days = seconds / 86400
            return days == floor(days) ? "\(Int(days))d window" : "\(Int(days))d window"
        }
    }

    static func parse(data: Data, fetchedAt: Date = Date()) throws -> ProviderSnapshot {
        let dto = try JSONDecoder().decode(ResponseDTO.self, from: data)
        var windows: [UsageWindow] = []
        // Order is not guaranteed; classify by window length.
        let main = [dto.rateLimit?.primary, dto.rateLimit?.secondary].compactMap { $0 }
        let sorted = main.sorted { ($0.limitWindowSeconds ?? .greatestFiniteMagnitude) < ($1.limitWindowSeconds ?? .greatestFiniteMagnitude) }
        for w in sorted {
            guard let p = w.usedPercent else { continue }
            windows.append(UsageWindow(label: windowLabel(seconds: w.limitWindowSeconds),
                                       usedPercent: p, resetsAt: w.resetsAt))
        }
        if let review = dto.codeReview?.primary, let p = review.usedPercent {
            windows.append(UsageWindow(label: "Code review · week", usedPercent: p, resetsAt: review.resetsAt))
        }
        var footnotes: [String] = []
        if let credits = dto.credits, credits.hasCredits == true {
            if credits.unlimited == true {
                footnotes.append("Credits: unlimited")
            } else if let balance = credits.balance?.stringValue {
                footnotes.append("Credits balance: \(balance)")
            }
        }
        if let count = dto.resetCredits?.availableCount, count > 0 {
            footnotes.append("\(count) rate-limit reset\(count == 1 ? "" : "s") available")
        }
        let plan = dto.planType.map(Credentials.capitalizedPlan)
        return ProviderSnapshot(
            kind: .chatgpt, plan: plan, windows: windows,
            footnote: footnotes.isEmpty ? nil : footnotes.joined(separator: " · "),
            state: .live, fetchedAt: fetchedAt,
            warnPercent: nil, criticalPercent: nil, retryAfterSeconds: nil
        )
    }
}

// MARK: - OpenCode Go

enum OpenCodeGoProvider {
    static let endpoint = "https://opencode.ai/inference/go/v1/usage"

    static func fetch() async -> ProviderSnapshot {
        let key = await Task.detached { Credentials.readOpenCodeGoKey() }.value
        guard let key else { return failureSnapshot(.opencodeGo, .signedOut) }
        let headers = [
            ("Authorization", "Bearer \(key)"),
            ("Accept", "application/json"),
        ]
        guard let result = await HTTPClient.get(endpoint, headers: headers) else {
            return failureSnapshot(.opencodeGo, .unreachable)
        }
        guard result.status == 200 else {
            return failureSnapshot(.opencodeGo,
                                   state(forStatus: result.status, forbidden: .noSubscription),
                                   retryAfter: result.retryAfterSeconds)
        }
        do {
            return try parse(data: result.data)
        } catch {
            return failureSnapshot(.opencodeGo, .unreachable)
        }
    }

    struct MeterDTO: Decodable {
        var status: String?
        var percent: Double?
        var resetsAt: String?
        enum CodingKeys: String, CodingKey {
            case status, percent
            case resetsAt = "resetsAt"
        }
    }

    struct ResponseDTO: Decodable {
        var usage: UsageDTO?
        struct UsageDTO: Decodable {
            var rolling: MeterDTO?
            var weekly: MeterDTO?
            var monthly: MeterDTO?
        }
    }

    static func parse(data: Data, fetchedAt: Date = Date()) throws -> ProviderSnapshot {
        let dto = try JSONDecoder().decode(ResponseDTO.self, from: data)
        guard let usage = dto.usage else {
            return failureSnapshot(.opencodeGo, .unreachable)
        }
        var windows: [UsageWindow] = []
        let meters: [(String, MeterDTO?)] = [
            ("Session · 5h", usage.rolling),
            ("Week", usage.weekly),
            ("Month", usage.monthly),
        ]
        for (label, meter) in meters {
            guard let meter else { continue }
            let used: Double
            if meter.status == "rate-limited" {
                used = max(meter.percent ?? 100, 100)
            } else if let p = meter.percent {
                used = p
            } else {
                continue
            }
            windows.append(UsageWindow(label: label, usedPercent: used,
                                       resetsAt: DateParsing.parse(meter.resetsAt)))
        }
        return ProviderSnapshot(
            kind: .opencodeGo, plan: nil, windows: windows, footnote: nil,
            state: .live, fetchedAt: fetchedAt,
            warnPercent: nil, criticalPercent: nil, retryAfterSeconds: nil
        )
    }
}
