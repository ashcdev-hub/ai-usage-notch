import AppKit
import SwiftUI

// MARK: - Geometry (derived from NSScreen at runtime, never hardcoded)

struct NotchGeometry {
    var screen: NSScreen
    var hasNotch: Bool
    /// The physical cutout rect (or fallback pill rect) in screen coordinates.
    var notchRect: NSRect

    /// Collapsed ring metrics, shared by the wing-width math and the view.
    static let ringDiameter: CGFloat = 24
    static let ringGap: CGFloat = 6

    /// Padding between a ring and the wing on every side. It matches the
    /// vertical centering ((notchHeight − ringDiameter) / 2) so the gap
    /// around each ring is uniform — previously it was a fixed 2pt
    /// horizontally against ~7pt vertically, crowding the left curve.
    static func ringPadding(notchHeight: CGFloat) -> CGFloat {
        max(4, (notchHeight - ringDiameter) / 2)
    }

    /// Collapsed wing width for a given number of enabled rings: rings +
    /// gaps + uniform padding on both ends. At a 38pt notch: 0 → 0,
    /// 1 → 38, 2 → 68, 3+ → 98.
    static func wingWidth(forEnabledCount count: Int, notchHeight: CGFloat) -> CGFloat {
        guard count > 0 else { return 0 }
        let rings = CGFloat(count) * ringDiameter
        let gaps = CGFloat(count - 1) * ringGap
        return rings + gaps + 2 * ringPadding(notchHeight: notchHeight)
    }

    static let expandedWidth: CGFloat = 480
    static let panelHeight: CGFloat = 560    // transparent host window; shape animates inside
    static let panelWidth: CGFloat = max(expandedWidth, 340 + wingWidth(forEnabledCount: 3, notchHeight: 38) + 120)

    static func resolve() -> NotchGeometry {
        // Pin to the built-in notched display when present; NSScreen.main
        // changes with keyboard focus once external displays are attached.
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens[0]
        let frame = screen.frame
        if screen.safeAreaInsets.top > 0,
           let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea {
            let width = frame.width - left.width - right.width
            let rect = NSRect(x: frame.minX + left.width,
                              y: frame.maxY - screen.safeAreaInsets.top,
                              width: width, height: screen.safeAreaInsets.top)
            return NotchGeometry(screen: screen, hasNotch: true, notchRect: rect)
        }
        // Fallback pill just below the menu bar on non-notch displays.
        let visible = screen.visibleFrame
        let rect = NSRect(x: visible.midX - 170, y: visible.maxY - 40,
                          width: 340, height: 36)
        return NotchGeometry(screen: screen, hasNotch: false, notchRect: rect)
    }

    /// Corner radius of the collapsed pill's left (leading) edge. With
    /// rings showing, the left edge is a semicircle of radius notchHeight/2
    /// centred on the leftmost ring — ring centre sits ringPadding+12pt
    /// from the left edge and notchHeight/2 from the top at mid-height —
    /// so the curve is exactly concentric with that ring, with the same
    /// uniform padding between ring and edge all the way round. Flush
    /// (wing 0) keeps the small radius that matches the notch's own corners.
    func collapsedLeadingRadius(wingWidth: CGFloat) -> CGFloat {
        wingWidth > 0 ? notchRect.height / 2 : 4
    }

    /// Visible shape while collapsed: notch plus a left wing holding the
    /// rings (wing width 0 when rings are hidden or no service is enabled,
    /// making the collapsed panel flush and invisible against the bezel).
    func collapsedRect(wingWidth: CGFloat) -> NSRect {
        NSRect(x: notchRect.minX - wingWidth, y: notchRect.minY,
               width: notchRect.width + wingWidth, height: notchRect.height)
    }

    func expandedRect(height: CGFloat) -> NSRect {
        NSRect(x: notchRect.midX - Self.expandedWidth / 2, y: notchRect.maxY - height,
               width: Self.expandedWidth, height: height)
    }

    /// Host panel frame: fixed generous size anchored at the notch top-centre;
    /// the SwiftUI shape animates inside it.
    func panelFrame() -> NSRect {
        NSRect(x: notchRect.midX - Self.panelWidth / 2,
               y: notchRect.maxY - Self.panelHeight,
               width: Self.panelWidth, height: Self.panelHeight)
    }
}

extension NSRect {
    func inflated(by amount: CGFloat) -> NSRect {
        insetBy(dx: -amount, dy: -amount)
    }
}

// MARK: - Hosting view with per-shape hit-testing + notch-strip click

/// The panel is a large transparent window. Only clicks that land inside the
/// currently visible shape (collapsed pill or expanded card) are delivered;
/// every other pixel falls through to the menu bar / app underneath.
final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    var visibleRectScreen: (() -> NSRect)?
    var notchStripScreen: (() -> NSRect)?
    var onNotchStripClick: (() -> Void)?

    private func screenPoint(fromWindowPoint point: NSPoint) -> NSPoint {
        guard let window else { return point }
        return NSPoint(x: window.frame.origin.x + point.x,
                       y: window.frame.origin.y + point.y)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let provider = visibleRectScreen else { return super.hitTest(point) }
        let rect = provider()
        // `point` is in superview (content view) coordinates == window coords.
        let screenPoint = screenPoint(fromWindowPoint: point)
        guard rect.contains(screenPoint) else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let screenPoint = screenPoint(fromWindowPoint: event.locationInWindow)
        if let provider = notchStripScreen, provider().contains(screenPoint) {
            onNotchStripClick?()
            return
        }
        super.mouseDown(with: event)
    }
}

// MARK: - Controller (hover / click / pin state machine)

@MainActor
final class NotchController: ObservableObject {
    @Published var isExpanded = false
    @Published var isPinned = false
    @Published private(set) var geometryTick = 0

    private(set) var geometry = NotchGeometry.resolve()
    weak var coordinator: RefreshCoordinator?

    /// Set in screenshot mode so the cursor position can't expand/collapse
    /// the panel mid-capture.
    var isScreenshotMode = false

    private weak var panel: NSPanel?
    private var pollTimer: Timer?
    private var leavingTicks = 0
    private var wasMousePressed = false
    private var globalMonitor: Any?

    init(coordinator: RefreshCoordinator) {
        self.coordinator = coordinator
    }

    /// Current collapsed wing width, from coordinator settings: hidden rings
    /// or zero enabled services collapse the wing to nothing.
    var collapsedWingWidth: CGFloat {
        guard let coordinator, coordinator.showRings else { return 0 }
        return NotchGeometry.wingWidth(forEnabledCount: coordinator.enabledKinds.count,
                                       notchHeight: geometry.notchRect.height)
    }

    var expandedHeight: CGFloat {
        var height: CGFloat = 44 // header + top padding
        let kinds = coordinator?.enabledKinds ?? ProviderKind.allCases
        if kinds.isEmpty { height += 54 } // "all services off" placeholder
        for kind in kinds {
            guard let snap = coordinator?.snapshots[kind] else { continue }
            height += 25 // provider title row
            if snap.hasWindows {
                height += CGFloat(snap.windows.count) * 24
            } else {
                height += 20 // remedy line
            }
            if snap.footnote != nil || snap.state == .stale { height += 15 }
            height += 13 // card spacing/divider
        }
        height += 18 // bottom padding (+ slack); the old footer hint text is gone
        return min(max(height, 300), 520)
    }

    var visibleRectScreen: NSRect {
        isExpanded
            ? geometry.expandedRect(height: expandedHeight)
            : geometry.collapsedRect(wingWidth: collapsedWingWidth)
    }

    func install(panel: NSPanel, hostingView: PassthroughHostingView<RootView>) {
        self.panel = panel
        hostingView.visibleRectScreen = { [weak self] in
            MainActor.assumeIsolated { self?.visibleRectScreen ?? .zero }
        }
        hostingView.notchStripScreen = { [weak self] in
            MainActor.assumeIsolated { self?.geometry.notchRect ?? .zero }
        }
        hostingView.onNotchStripClick = { [weak self] in
            MainActor.assumeIsolated { self?.handleNotchStripClick() }
        }
        panel.setFrame(geometry.panelFrame(), display: true)
        panel.orderFrontRegardless()
        startPolling()
        installGlobalClickMonitor()
    }

    func reconfigureForScreenChange() {
        geometry = NotchGeometry.resolve()
        geometryTick += 1
        panel?.setFrame(geometry.panelFrame(), display: true)
        panel?.orderFrontRegardless()
    }

    // MARK: State transitions

    func expand(pinned: Bool) {
        guard !isExpanded || (pinned && !isPinned) else { return }
        isExpanded = true
        isPinned = pinned
        leavingTicks = 0
        Task { await coordinator?.refreshAll(force: false) }
    }

    func collapse() {
        guard isExpanded || isPinned else { return }
        isExpanded = false
        isPinned = false
    }

    func togglePin() {
        if isExpanded && isPinned {
            collapse()
        } else {
            expand(pinned: true)
        }
    }

    private func handleNotchStripClick() {
        // Clicking the physical notch strip: collapsed -> expand pinned;
        // expanded -> toggle pin. (Wing clicks when collapsed reach the
        // SwiftUI tap gesture on the pill instead.)
        if isExpanded {
            togglePin()
        } else {
            expand(pinned: true)
        }
    }

    // MARK: Mouse polling (no Accessibility permission needed)

    private func startPolling() {
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollMouse() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func pollMouse() {
        if isScreenshotMode { return }
        let mouse = NSEvent.mouseLocation
        let pressed = NSEvent.pressedMouseButtons != 0

        if !isExpanded {
            if AppSettings.hoverEnabled(),
               geometry.collapsedRect(wingWidth: collapsedWingWidth).inflated(by: 4).contains(mouse) {
                expand(pinned: false)
            }
        } else if !isPinned {
            if geometry.expandedRect(height: expandedHeight).inflated(by: 14).contains(mouse) {
                leavingTicks = 0
            } else {
                leavingTicks += 1
                if leavingTicks >= 3 { collapse() }
            }
        }

        // Click-outside-to-close for the pinned state, detected via button
        // edge transitions so it works without any TCC permission.
        if pressed && !wasMousePressed && isExpanded && isPinned {
            if !visibleRectScreen.inflated(by: 2).contains(mouse) {
                collapse()
            }
        }
        wasMousePressed = pressed
    }

    private func installGlobalClickMonitor() {
        if let old = globalMonitor { NSEvent.removeMonitor(old) }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isExpanded, self.isPinned else { return }
                let mouse = NSEvent.mouseLocation
                if !self.visibleRectScreen.inflated(by: 2).contains(mouse) {
                    self.collapse()
                }
            }
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
    }
}
