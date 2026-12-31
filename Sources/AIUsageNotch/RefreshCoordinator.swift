import Foundation
import UserNotifications

struct AppSettings {
    static let refreshIntervalKey = "refreshIntervalSeconds"
    static let alertsEnabledKey = "alertsEnabled"
    static let hoverEnabledKey = "hoverToExpandEnabled"
    static let onboardedKey = "onboardingCompleted"
    static let showRingsKey = "showCollapsedRings"

    static func serviceEnabledKey(_ kind: ProviderKind) -> String { "serviceEnabled.\(kind.rawValue)" }

    static func isServiceEnabled(_ kind: ProviderKind) -> Bool {
        UserDefaults.standard.object(forKey: serviceEnabledKey(kind)) as? Bool ?? true
    }

    static func enabledKinds() -> [ProviderKind] {
        ProviderKind.allCases.filter(isServiceEnabled)
    }

    static func setServiceEnabled(_ kind: ProviderKind, _ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: serviceEnabledKey(kind))
    }

    static func showRings() -> Bool {
        UserDefaults.standard.object(forKey: showRingsKey) as? Bool ?? true
    }

    static func refreshInterval() -> TimeInterval {
        let raw = UserDefaults.standard.double(forKey: refreshIntervalKey)
        // Default 120s; Claude's endpoint tolerates no more often than ~2 min.
        return max(raw, 60)
    }
    static func alertsEnabled() -> Bool {
        UserDefaults.standard.object(forKey: alertsEnabledKey) as? Bool ?? true
    }
    static func hoverEnabled() -> Bool {
        UserDefaults.standard.object(forKey: hoverEnabledKey) as? Bool ?? true
    }
}

/// Owns provider snapshots, the background refresh schedule (per-provider
/// backoff), the on-disk cache of last-good values, and limit notifications.
@MainActor
final class RefreshCoordinator: ObservableObject {
    @Published private(set) var snapshots: [ProviderKind: ProviderSnapshot] = [:]
    @Published private(set) var isRefreshing = false
    /// Enabled services, in display order. Disabled services are neither
    /// fetched nor shown (panel cards, collapsed rings, menu-bar worst %).
    @Published private(set) var enabledKinds: [ProviderKind] = AppSettings.enabledKinds()
    /// Whether the collapsed-state rings beside the notch are shown at all.
    @Published private(set) var showRings: Bool = AppSettings.showRings()

    private var nextAllowedFetch: [ProviderKind: Date] = [:]
    /// Hard cooldown after a 429. Manual refresh does NOT bypass this, and
    /// it is persisted across launches so a relaunch during the window
    /// doesn't re-hit the endpoint and extend the punishment.
    private var rateLimitedUntil: [ProviderKind: Date] = [:]
    private var timerTask: Task<Void, Never>?
    private let notifiedKeyPrefix = "notifiedThresholds"

    private func rateLimitKey(_ kind: ProviderKind) -> String { "rateLimitedUntil.\(kind.rawValue)" }

    private func loadRateLimitCooldowns() {
        for kind in ProviderKind.allCases {
            let expiry = UserDefaults.standard.double(forKey: rateLimitKey(kind))
            if expiry > 0 {
                let date = Date(timeIntervalSince1970: expiry)
                if date > Date() { rateLimitedUntil[kind] = date }
            }
        }
    }

    private func persistRateLimitCooldown(_ kind: ProviderKind, until: Date?) {
        if let until {
            rateLimitedUntil[kind] = until
            UserDefaults.standard.set(until.timeIntervalSince1970, forKey: rateLimitKey(kind))
        } else {
            rateLimitedUntil[kind] = nil
            UserDefaults.standard.removeObject(forKey: rateLimitKey(kind))
        }
    }

    func setServiceEnabled(_ kind: ProviderKind, _ enabled: Bool) {
        AppSettings.setServiceEnabled(kind, enabled)
        enabledKinds = AppSettings.enabledKinds()
        if enabled {
            nextAllowedFetch[kind] = nil
            Task { await refresh(kinds: [kind], force: false) }
        } else {
            snapshots[kind] = nil
            nextAllowedFetch[kind] = nil
            saveCache()
        }
    }

    func setShowRings(_ show: Bool) {
        UserDefaults.standard.set(show, forKey: AppSettings.showRingsKey)
        showRings = show
    }

    private var cacheURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("AIUsageNotch", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("snapshots.json")
    }

    init() {
        loadRateLimitCooldowns()
        loadCache()
    }

    /// Screenshot mode only (AIUSAGE_NOTCH_SCREENSHOT env): replaces live
    /// data with fixed demo values and suppresses all network fetches, so
    /// README screenshots never contain real account numbers.
    var suppressFetches = false

    func seedSnapshotsForScreenshot() {
        suppressFetches = true
        // Show every service and the rings regardless of the user's
        // Settings — screenshots document the full panel, and the user's
        // own on/off prefs must not leak into them (in-memory only).
        enabledKinds = ProviderKind.allCases
        showRings = true
        let now = Date()
        func window(_ label: String, _ pct: Double, _ hours: Double) -> UsageWindow {
            UsageWindow(label: label, usedPercent: pct,
                        resetsAt: now.addingTimeInterval(hours * 3600))
        }
        snapshots = [
            .claude: ProviderSnapshot(
                kind: .claude, plan: "Pro",
                windows: [window("Session · 5h", 38, 2.7), window("Week · all models", 81, 30)],
                footnote: nil, state: .live, fetchedAt: now,
                warnPercent: 75, criticalPercent: 90, retryAfterSeconds: nil),
            .chatgpt: ProviderSnapshot(
                kind: .chatgpt, plan: "Plus",
                windows: [window("Session · 5h", 12, 4.1), window("Week", 34, 96)],
                footnote: nil, state: .live, fetchedAt: now,
                warnPercent: nil, criticalPercent: nil, retryAfterSeconds: nil),
            .opencodeGo: ProviderSnapshot(
                kind: .opencodeGo, plan: nil,
                windows: [window("Session · 5h", 8, 3.4), window("Week", 22, 70), window("Month", 47, 400)],
                footnote: nil, state: .live, fetchedAt: now,
                warnPercent: nil, criticalPercent: nil, retryAfterSeconds: nil),
        ]
    }

    func start() {
        stop()
        timerTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshAll(force: false)
            while !Task.isCancelled {
                let interval = AppSettings.refreshInterval()
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { break }
                await self.refreshAll(force: false)
            }
        }
    }

    func stop() {
        timerTask?.cancel()
        timerTask = nil
    }

    /// Refreshes every enabled provider whose backoff allows it (or all, if forced).
    /// Expand-triggered refreshes are throttled by the same per-provider
    /// minimum interval, so clicking in and out can't hammer the endpoints.
    func refreshAll(force: Bool) async {
        await refresh(kinds: enabledKinds, force: force)
    }

    func refresh(kinds: [ProviderKind], force: Bool) async {
        if suppressFetches { return }
        let now = Date()
        let interval = AppSettings.refreshInterval()
        // A 429 cooldown is a hard block even for forced/manual refreshes:
        // re-hitting the endpoint inside the window only extends it.
        let due = kinds.filter { kind in
            enabledKinds.contains(kind)
                && now >= (rateLimitedUntil[kind] ?? .distantPast)
                && (force || (nextAllowedFetch[kind] ?? .distantPast) <= now)
        }
        guard !due.isEmpty else { return }

        isRefreshing = true
        defer { isRefreshing = false }

        await withTaskGroup(of: ProviderSnapshot.self) { group in
            for kind in due {
                group.addTask { await Self.fetch(kind) }
            }
            for await snapshot in group {
                let kind = snapshot.kind
                if snapshot.state == .live {
                    snapshots[kind] = snapshot
                    persistRateLimitCooldown(kind, until: nil)
                    let floor: TimeInterval = kind == .claude ? max(interval, 120) : interval
                    nextAllowedFetch[kind] = Date().addingTimeInterval(floor)
                    checkAlerts(for: snapshot)
                } else if snapshot.state == .rateLimited {
                    let backoff = max(TimeInterval(snapshot.retryAfterSeconds ?? 300), 300)
                    nextAllowedFetch[kind] = Date().addingTimeInterval(backoff)
                    persistRateLimitCooldown(kind, until: Date().addingTimeInterval(backoff))
                    mergeFailure(snapshot)
                } else {
                    // Transient failures retry on the normal cadence; show
                    // last-good values (if any) marked stale.
                    nextAllowedFetch[kind] = Date().addingTimeInterval(interval)
                    mergeFailure(snapshot)
                }
            }
        }
        saveCache()
    }

    private func mergeFailure(_ failure: ProviderSnapshot) {
        if var existing = snapshots[failure.kind], existing.hasWindows {
            existing.state = .stale
            existing.failureState = failure.state
            existing.retryAfterSeconds = failure.retryAfterSeconds
            snapshots[failure.kind] = existing
        } else {
            snapshots[failure.kind] = failure
        }
    }

    private nonisolated static func fetch(_ kind: ProviderKind) async -> ProviderSnapshot {
        switch kind {
        case .claude: return await ClaudeProvider.fetch()
        case .chatgpt: return await ChatGPTProvider.fetch()
        case .opencodeGo: return await OpenCodeGoProvider.fetch()
        }
    }

    // MARK: Cache (snapshots only — never credentials)

    private func loadCache() {
        guard let data = try? Data(contentsOf: cacheURL),
              let decoded = try? JSONDecoder().decode([ProviderSnapshot].self, from: data)
        else { return }
        for var snap in decoded where enabledKinds.contains(snap.kind) {
            snap.state = .stale
            snapshots[snap.kind] = snap
        }
    }

    private func saveCache() {
        let values = snapshots.values.filter { $0.hasWindows }
        guard let data = try? JSONEncoder().encode(Array(values)) else { return }
        try? data.write(to: cacheURL, options: .atomic)
    }

    // MARK: Notifications (80% / 100% crossings, once per window-reset)

    func requestNotificationAuthorization() async {
        _ = try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound])
    }

    private func checkAlerts(for snapshot: ProviderSnapshot) {
        guard AppSettings.alertsEnabled() else { return }
        let warn = snapshot.warnPercent ?? 80
        let notified = UserDefaults.standard.stringArray(forKey: notifiedKeyPrefix) ?? []
        var updated = notified
        for window in snapshot.windows {
            guard let reset = window.resetsAt, reset > Date() else { continue }
            let pct = window.clampedPercent
            let thresholds: [Double] = pct >= 100 ? [warn, 100] : (pct >= warn ? [warn] : [])
            for threshold in thresholds {
                let key = "\(snapshot.kind.rawValue).\(window.label).\(reset.timeIntervalSince1970).\(Int(threshold))"
                guard !updated.contains(key) else { continue }
                updated.append(key)
                let isFull = threshold >= 100
                postNotification(
                    title: isFull
                        ? "\(snapshot.kind.displayName) limit reached"
                        : "\(snapshot.kind.displayName) at \(Int(pct))% used",
                    body: "\(window.label) — resets \(resetAbsolute(reset)) (\(resetCountdown(reset)))"
                )
            }
        }
        UserDefaults.standard.set(updated, forKey: notifiedKeyPrefix)
    }

    private func postNotification(title: String, body: String) {
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            var settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined {
                await self.requestNotificationAuthorization()
                settings = await center.notificationSettings()
            }
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = nil
            let request = UNNotificationRequest(
                identifier: UUID().uuidString, content: content, trigger: nil)
            try? await center.add(request)
        }
    }
}
