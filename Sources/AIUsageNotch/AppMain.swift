import AppKit
import Combine
import ServiceManagement
import SwiftUI

@main
struct AIUsageNotchMain {
    @MainActor
    static func main() {
        // Single-instance guard: a second launch (e.g. from login item plus a
        // manual open) must not stack two panels in the notch.
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if !others.isEmpty { exit(0) }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory) // LSUIElement agent: no Dock icon
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var coordinator: RefreshCoordinator!
    private var controller: NotchController!
    private var panel: NSPanel!
    private var statusItem: NSStatusItem!
    private var windows: [String: NSWindow] = [:]
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        coordinator = RefreshCoordinator()
        controller = NotchController(coordinator: coordinator)

        // Screenshot mode for README captures (scripts/screenshot.sh):
        // AIUSAGE_NOTCH_SCREENSHOT=expanded|collapsed shows demo data and
        // makes the panel capturable (normally hidden from screen capture).
        let shotEnv = ProcessInfo.processInfo.environment["AIUSAGE_NOTCH_SCREENSHOT"]
        let screenshotMode = shotEnv != nil
        if screenshotMode {
            coordinator.seedSnapshotsForScreenshot()
            controller.isScreenshotMode = true
        }

        // Panel
        let geometry = controller.geometry
        let root = RootView(controller: controller, coordinator: coordinator)
        let hosting = PassthroughHostingView(rootView: root)
        hosting.autoresizingMask = [.width, .height]
        panel = NSPanel(
            contentRect: geometry.panelFrame(),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.sharingType = screenshotMode ? .readOnly : .none // hidden from screenshots/screen sharing unless capturing
        panel.isReleasedWhenClosed = false
        panel.contentView = hosting
        controller.install(panel: panel, hostingView: hosting)

        // Refresh loop + status item
        if !screenshotMode { coordinator.start() }
        installStatusItem()
        coordinator.$snapshots
            .sink { [weak self] snapshots in
                let worst = snapshots.values.filter { $0.state == .live }.map(\.worstPercent).max()
                self?.statusItem?.button?.title = worst.map { "\(Int($0.rounded()))%" } ?? ""
            }
            .store(in: &cancellables)

        // Screen changes (resolution / display attach) re-derive notch geometry.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.controller.reconfigureForScreenChange() }
        }
        // Refresh on wake (timers may have been throttled by App Nap / Low Power).
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                Task { await self?.coordinator.refreshAll(force: false) }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                Task { await self?.coordinator.refreshAll(force: false) }
            }
        }

        NotificationCenter.default.addObserver(
            forName: .openSettings, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.showSettings() }
        }
        NotificationCenter.default.addObserver(
            forName: .openOnboarding, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.showOnboarding() }
        }

        if !screenshotMode, !UserDefaults.standard.bool(forKey: AppSettings.onboardedKey) {
            showOnboarding()
        }

        if let shotEnv, shotEnv.lowercased().contains("expand") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                MainActor.assumeIsolated { self?.controller.expand(pinned: true) }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.stop()
        controller.stop()
    }

    // MARK: - Status item / menu

    private func installStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let button = statusItem.button
        button?.image = NSImage(systemSymbolName: "gauge.with.dots.needle.50percent", accessibilityDescription: "AI Usage Notch")
        button?.font = .systemFont(ofSize: 11, weight: .medium)
        button?.toolTip = "AI Usage Notch — hover or click the notch"

        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(NSMenuItem(title: "Refresh Now", action: #selector(refreshNow), keyEquivalent: "r"))
        menu.addItem(.separator())

        // Services submenu: per-service on/off, rings visibility, sign-ins.
        let servicesMenu = NSMenu(title: "Services")
        for (index, kind) in ProviderKind.allCases.enumerated() {
            let item = NSMenuItem(title: kind.displayName, action: #selector(toggleService(_:)), keyEquivalent: "")
            item.tag = 100 + index
            servicesMenu.addItem(item)
        }
        servicesMenu.addItem(.separator())
        let ringsItem = NSMenuItem(title: "Show Rings Beside Notch", action: #selector(toggleShowRings), keyEquivalent: "")
        ringsItem.tag = 200
        servicesMenu.addItem(ringsItem)
        servicesMenu.addItem(NSMenuItem(title: "Manage Sign-ins…", action: #selector(openSettings), keyEquivalent: ""))
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = servicesMenu
        menu.addItem(servicesItem)
        menu.addItem(NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Hover to Expand", action: #selector(toggleHover), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Limit Notifications", action: #selector(toggleAlerts), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "Quit AI Usage Notch", action: #selector(quit), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        for item in menu.items {
            switch item.title {
            case "Launch at Login":
                item.state = SMAppService.mainApp.status == .enabled ? .on : .off
            case "Hover to Expand":
                item.state = AppSettings.hoverEnabled() ? .on : .off
            case "Limit Notifications":
                item.state = AppSettings.alertsEnabled() ? .on : .off
            default: break
            }
            if let submenu = item.submenu {
                for sub in submenu.items {
                    if (100..<100 + ProviderKind.allCases.count).contains(sub.tag) {
                        let kind = ProviderKind.allCases[sub.tag - 100]
                        sub.state = coordinator.enabledKinds.contains(kind) ? .on : .off
                    } else if sub.tag == 200 {
                        sub.state = coordinator.showRings ? .on : .off
                    }
                }
            }
        }
    }

    @objc private func toggleService(_ sender: NSMenuItem) {
        let index = sender.tag - 100
        guard ProviderKind.allCases.indices.contains(index) else { return }
        let kind = ProviderKind.allCases[index]
        coordinator.setServiceEnabled(kind, !coordinator.enabledKinds.contains(kind))
    }

    @objc private func toggleShowRings() {
        coordinator.setShowRings(!coordinator.showRings)
    }

    @objc private func refreshNow() {
        Task { await coordinator.refreshAll(force: true) }
    }

    @objc private func toggleLaunchAtLogin() {
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
        } else {
            try? SMAppService.mainApp.register()
        }
    }

    @objc private func toggleHover() {
        let key = AppSettings.hoverEnabledKey
        UserDefaults.standard.set(!AppSettings.hoverEnabled(), forKey: key)
    }

    @objc private func toggleAlerts() {
        let newValue = !AppSettings.alertsEnabled()
        UserDefaults.standard.set(newValue, forKey: AppSettings.alertsEnabledKey)
        if newValue { Task { await coordinator.requestNotificationAuthorization() } }
    }

    @objc private func openSettings() { showSettings() }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - Windows

    private func showSettings() {
        if windows["settings"] == nil {
            let view = SettingsView(coordinator: coordinator)
            windows["settings"] = makeWindow(title: "AI Usage Notch Settings", view: view)
        }
        present(windows["settings"]!)
    }

    private func showOnboarding() {
        if windows["onboarding"] == nil {
            let view = OnboardingView(coordinator: coordinator)
            windows["onboarding"] = makeWindow(title: "Welcome to AI Usage Notch", view: view)
        }
        present(windows["onboarding"]!)
    }

    private func present(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow<V: View>(title: String, view: V) -> NSWindow {
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: hosting.fittingSize.width, height: hosting.fittingSize.height),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.title = title
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }
}
