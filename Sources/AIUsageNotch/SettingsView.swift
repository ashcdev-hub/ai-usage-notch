import SwiftUI
import AppKit
import ServiceManagement

struct SettingsView: View {
    @ObservedObject var coordinator: RefreshCoordinator
    @AppStorage(AppSettings.refreshIntervalKey) private var refreshInterval: Double = 120
    @AppStorage(AppSettings.alertsEnabledKey) private var alertsEnabled = true
    @AppStorage(AppSettings.hoverEnabledKey) private var hoverEnabled = true
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var presence: [ProviderKind: CredentialActions.Presence] = [:]
    @State private var goKey = ""
    @State private var busyKind: ProviderKind?

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("AI Usage Notch Settings").font(.headline)
            Divider()
            servicesSection
            Divider()
            Toggle("Launch at login", isOn: $launchAtLogin)
                .onChange(of: launchAtLogin) { _, newValue in
                    if newValue { try? SMAppService.mainApp.register() }
                    else { try? SMAppService.mainApp.unregister() }
                }
            Toggle("Hover the notch to expand", isOn: $hoverEnabled)
            Toggle("Show rings beside the notch", isOn: Binding(
                get: { coordinator.showRings },
                set: { coordinator.setShowRings($0) }
            ))
            Text("When hidden, the collapsed notch stays flush and invisible — hovering or clicking still opens the panel.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Notify at 80% and 100% of a limit", isOn: $alertsEnabled)
                .onChange(of: alertsEnabled) { _, newValue in
                    if newValue { Task { await coordinator.requestNotificationAuthorization() } }
                }
            HStack {
                Text("Background refresh")
                Spacer()
                Picker("", selection: $refreshInterval) {
                    Text("Every 2 minutes").tag(120.0)
                    Text("Every 5 minutes").tag(300.0)
                    Text("Every 10 minutes").tag(600.0)
                }
                .labelsHidden()
                .frame(width: 190)
            }
            Text("Claude's usage endpoint is checked no more often than every 2 minutes, and all providers back off after rate-limit responses.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Refresh now") {
                    Task {
                        await reloadPresence()
                        await coordinator.refreshAll(force: true)
                    }
                }
                Spacer()
                Button("Quit AI Usage Notch") { NSApp.terminate(nil) }
            }
            Divider()
            Text("Reads your existing Claude Code, ChatGPT (via OpenCode) and OpenCode Go sign-ins. Tokens never leave this machine except to those providers' own servers.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 460)
        .task { await reloadPresence() }
    }

    // MARK: - Services

    private var servicesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Services").font(.subheadline.weight(.semibold))
            ForEach(ProviderKind.allCases, id: \.self) { kind in
                serviceRow(kind)
            }
            Text("Turn a service off to stop fetching and showing it — handy if you don't subscribe to all three. Sign-out removes credentials for that service from this app's access only.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func serviceRow(_ kind: ProviderKind) -> some View {
        let enabled = coordinator.enabledKinds.contains(kind)
        let currentPresence = presence[kind]
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProviderLogo.image(for: kind)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 18, height: 18)
                    .foregroundStyle(enabled ? Color.primary : Color.secondary)
                Text(kind.displayName).fontWeight(.medium)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { coordinator.enabledKinds.contains(kind) },
                    set: { coordinator.setServiceEnabled(kind, $0) }
                ))
                .labelsHidden()
            }
            HStack(spacing: 8) {
                Text(statusLine(kind, enabled: enabled, presence: currentPresence))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if busyKind == kind {
                    ProgressView().controlSize(.small)
                } else if let currentPresence, currentPresence.hasCredentials {
                    // An expired browser sign-in can be renewed directly —
                    // don't force a sign-out/sign-in round trip.
                    if currentPresence == .expired, kind != .opencodeGo {
                        Button("Sign In…") { signIn(kind) }
                            .controlSize(.small)
                    }
                    Button("Sign Out", role: .destructive) { signOut(kind) }
                        .controlSize(.small)
                } else if currentPresence == .signedOut {
                    if kind == .opencodeGo {
                        // Preferred: OpenCode's own browser sign-in, which
                        // stores the workspace key itself. The pasted key is
                        // only a fallback — and the Paste button makes sure
                        // it can actually be pasted even when the secure
                        // field doesn't take Cmd+V.
                        Button("Sign In…") { signIn(kind) }
                            .controlSize(.small)
                        SecureField("OpenCode Go API key", text: $goKey)
                            .frame(width: 140)
                            .textFieldStyle(.roundedBorder)
                        Button("Paste") { pasteGoKey() }
                            .controlSize(.small)
                        Button("Connect") { connectGo() }
                            .controlSize(.small)
                            .disabled(goKey.trimmingCharacters(in: .whitespaces).isEmpty)
                    } else {
                        Button("Sign In…") { signIn(kind) }
                            .controlSize(.small)
                    }
                }
            }
        }
    }

    private func statusLine(_ kind: ProviderKind,
                            enabled: Bool,
                            presence: CredentialActions.Presence?) -> String {
        guard enabled else { return "Off" }
        if let snap = coordinator.snapshots[kind] {
            switch snap.state {
            case .live: return snap.plan.map { "Signed in — \($0)" } ?? "Signed in"
            case .stale:
                if let reason = snap.failureState?.remedy {
                    return "Signed in — stale: \(reason)"
                }
                return "Signed in (stale)"
            default: return snap.state.remedy
            }
        }
        return presence?.statusText ?? "Checking…"
    }

    private func reloadPresence() async {
        for kind in ProviderKind.allCases {
            let result = await Task.detached { CredentialActions.presence(of: kind) }.value
            presence[kind] = result
        }
    }

    private func signOut(_ kind: ProviderKind) {
        busyKind = kind
        Task {
            switch kind {
            case .claude: _ = await CredentialActions.signOutClaude()
            case .chatgpt: _ = CredentialActions.signOutChatGPT()
            case .opencodeGo: _ = CredentialActions.signOutOpenCodeGo()
            }
            await reloadPresence()
            await coordinator.refreshAll(force: true)
            busyKind = nil
        }
    }

    private func signIn(_ kind: ProviderKind) {
        busyKind = kind
        Task {
            switch kind {
            case .claude: _ = await CredentialActions.signInClaude()
            case .chatgpt: _ = await CredentialActions.signInChatGPT()
            case .opencodeGo: _ = await CredentialActions.signInOpenCodeGo()
            }
            await reloadPresence()
            busyKind = nil
        }
    }

    /// Fills the Go key field from the clipboard. (Cmd+V into the
    /// SecureField proved unreliable in this window; a button always works.)
    private func pasteGoKey() {
        if let pasted = NSPasteboard.general.string(forType: .string) {
            goKey = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func connectGo() {
        busyKind = .opencodeGo
        let key = goKey
        Task {
            if CredentialActions.connectOpenCodeGo(key: key) {
                goKey = ""
                await reloadPresence()
                await coordinator.refreshAll(force: true)
            }
            busyKind = nil
        }
    }
}

struct OnboardingView: View {
    @ObservedObject var coordinator: RefreshCoordinator
    @State private var launchAtLogin = true
    @State private var alerts = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("AI Usage, in your notch").font(.title2.weight(.bold))
            Text("Hover or click the camera notch to see how much of your Claude Code, ChatGPT and OpenCode Go limits you've used — and when each resets. Only use the services you subscribe to — toggle the others off.")
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            ForEach(ProviderKind.allCases, id: \.self) { kind in
                HStack(spacing: 8) {
                    Image(systemName: statusIcon(kind))
                        .foregroundStyle(statusColor(kind))
                    Text(kind.displayName)
                    Spacer()
                    Text(statusText(kind)).foregroundStyle(.secondary)
                    Toggle("", isOn: Binding(
                        get: { coordinator.enabledKinds.contains(kind) },
                        set: { coordinator.setServiceEnabled(kind, $0) }
                    ))
                    .labelsHidden()
                    .controlSize(.small)
                }
            }
            Divider()
            Toggle("Open automatically at login", isOn: $launchAtLogin)
            Toggle("Notify near limits (80% / 100%)", isOn: $alerts)
            HStack {
                Spacer()
                Button("Get started") { finish() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 460)
        .task { await coordinator.refreshAll(force: true) }
    }

    private func finish() {
        UserDefaults.standard.set(true, forKey: AppSettings.alertsEnabledKey)
        UserDefaults.standard.set(true, forKey: AppSettings.onboardedKey)
        if launchAtLogin { try? SMAppService.mainApp.register() }
        if alerts { Task { await coordinator.requestNotificationAuthorization() } }
        if let window = NSApp.keyWindow { window.close() }
    }

    private func statusIcon(_ kind: ProviderKind) -> String {
        guard coordinator.enabledKinds.contains(kind) else { return "power" }
        switch coordinator.snapshots[kind]?.state {
        case .live: return "checkmark.circle.fill"
        case .stale: return "clock.fill"
        case nil: return "hourglass"
        default: return "exclamationmark.triangle.fill"
        }
    }

    private func statusColor(_ kind: ProviderKind) -> Color {
        guard coordinator.enabledKinds.contains(kind) else { return .secondary }
        switch coordinator.snapshots[kind]?.state {
        case .live: return .green
        case .stale: return .orange
        case nil: return .secondary
        default: return .orange
        }
    }

    private func statusText(_ kind: ProviderKind) -> String {
        guard coordinator.enabledKinds.contains(kind) else { return "Off" }
        guard let snap = coordinator.snapshots[kind] else { return "Checking…" }
        switch snap.state {
        case .live: return "Signed in"
        case .stale: return "Signed in (stale)"
        default: return snap.state.remedy
        }
    }
}
