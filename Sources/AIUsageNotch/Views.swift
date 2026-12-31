import SwiftUI

extension Notification.Name {
    static let openSettings = Notification.Name("AIUsageNotchOpenSettings")
    static let openOnboarding = Notification.Name("AIUsageNotchOpenOnboarding")
}

// MARK: - Root

struct RootView: View {
    @ObservedObject var controller: NotchController
    @ObservedObject var coordinator: RefreshCoordinator

    var body: some View {
        let _ = controller.geometryTick // re-read geometry on screen changes
        let geo = controller.geometry
        let expandedHeight = controller.expandedHeight
        let collapsedRect = geo.collapsedRect(wingWidth: controller.collapsedWingWidth)
        let targetWidth = controller.isExpanded ? NotchGeometry.expandedWidth : collapsedRect.width
        let targetHeight = controller.isExpanded ? expandedHeight : geo.notchRect.height
        // Collapsed: the left edge is a semicircle concentric with the
        // leftmost ring (see collapsedLeadingRadius); the right edge keeps
        // the notch-corner radii. Expanded keeps its own card radii.
        let collapsedLeading = geo.collapsedLeadingRadius(wingWidth: controller.collapsedWingWidth)
        let topLeadingRadius: CGFloat = controller.isExpanded ? 6 : collapsedLeading
        let bottomLeadingRadius: CGFloat = controller.isExpanded ? 20 : collapsedLeading
        let trailingTopRadius: CGFloat = controller.isExpanded ? 6 : 4
        let trailingBottomRadius: CGFloat = controller.isExpanded ? 20 : 10
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: topLeadingRadius, bottomLeadingRadius: bottomLeadingRadius,
            bottomTrailingRadius: trailingBottomRadius, topTrailingRadius: trailingTopRadius,
            style: .continuous
        )
        // The visible shape must sit exactly over its screen-space rect.
        // The panel is centred on the notch, so centre-aligning the shape
        // would shift the (asymmetric, left-winged) collapsed pill right —
        // pushing rings under the physical bezel where they're invisible.
        let panelMinX = geo.panelFrame().minX
        let targetRect = controller.isExpanded
            ? geo.expandedRect(height: expandedHeight)
            : collapsedRect
        let xOffset = targetRect.minX - panelMinX

        ZStack(alignment: .topLeading) {
            shape
                .fill(Color.black)
                .frame(width: targetWidth, height: targetHeight)
                .overlay(
                    shape.stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.18), Color.white.opacity(0.04)],
                            startPoint: .top, endPoint: .bottom
                        ), lineWidth: 1
                    )
                    .frame(width: targetWidth, height: targetHeight)
                )

            if controller.isExpanded {
                ExpandedView(controller: controller, coordinator: coordinator)
                    .frame(width: NotchGeometry.expandedWidth, height: expandedHeight, alignment: .topLeading)
                    .transition(.opacity)
            } else {
                CollapsedView(geometry: geo, wingWidth: controller.collapsedWingWidth, coordinator: coordinator)
                    .frame(width: collapsedRect.width, height: geo.notchRect.height)
                    .onTapGesture { controller.expand(pinned: true) }
                    .transition(.opacity)
            }
        }
        .padding(.leading, xOffset)
        .frame(width: NotchGeometry.panelWidth, height: NotchGeometry.panelHeight, alignment: .topLeading)
        // Note: no clipShape — the black shape itself defines the silhouette,
        // and all content is inset inside it (height estimate is generous).
        .animation(.spring(response: 0.35, dampingFraction: 0.78), value: controller.isExpanded)
        .animation(.spring(response: 0.35, dampingFraction: 0.78), value: expandedHeight)
        .animation(.spring(response: 0.35, dampingFraction: 0.78), value: geo.notchRect.width)
    }
}

// MARK: - Collapsed (notch-sized pill with wing rings)

struct CollapsedView: View {
    var geometry: NotchGeometry
    var wingWidth: CGFloat
    @ObservedObject var coordinator: RefreshCoordinator

    var body: some View {
        HStack(spacing: 0) {
            // Enabled rings sit in the left wing; the right side of the
            // panel ends flush at the notch edge. Wing width 0 (rings
            // hidden or every service off) renders the flush invisible pill.
            if wingWidth > 0 {
                HStack(spacing: NotchGeometry.ringGap) {
                    ForEach(coordinator.enabledKinds, id: \.self) { kind in
                        UsageRing(kind: kind, diameter: NotchGeometry.ringDiameter, coordinator: coordinator)
                    }
                }
                .frame(width: wingWidth, height: geometry.notchRect.height)
            }
            Color.clear.frame(width: geometry.notchRect.width)
        }
    }
}

struct UsageRing: View {
    var kind: ProviderKind
    var diameter: CGFloat
    @ObservedObject var coordinator: RefreshCoordinator

    var body: some View {
        let snap = coordinator.snapshots[kind]
        let pct = (snap?.worstPercent ?? 0) / 100
        let color = snap?.worstColor ?? Color.white.opacity(0.3)
        let stale = snap?.state == .stale
        ZStack {
            Circle().stroke(Color.white.opacity(0.14), lineWidth: 2.5)
            if let snap, snap.hasWindows {
                Circle()
                    .trim(from: 0, to: max(min(pct, 1), 0.001))
                    .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: stale ? [3, 3] : []))
                    .rotationEffect(.degrees(-90))
            }
            ProviderLogo.image(for: kind)
                .resizable()
                .scaledToFit()
                .frame(width: diameter * 0.55, height: diameter * 0.55)
                .foregroundStyle(Color.white.opacity(0.92))
        }
        .frame(width: diameter, height: diameter)
        .accessibilityLabel("\(kind.displayName): \(snap.map { "\($0.state == .live ? "" : $0.state.remedy + ", ")\(Int($0.worstPercent))% of the tightest limit used" } ?? "no data")")
    }
}

// MARK: - Expanded panel

struct ExpandedView: View {
    @ObservedObject var controller: NotchController
    @ObservedObject var coordinator: RefreshCoordinator

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 30)) { _ in
            VStack(alignment: .leading, spacing: 9) {
                header
                if coordinator.enabledKinds.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "power")
                            .foregroundStyle(Color.white.opacity(0.5))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("All services are off")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                            Text("Enable a service in Settings to see its usage here.")
                                .font(.system(size: 11))
                                .foregroundStyle(Color.white.opacity(0.55))
                        }
                    }
                    .padding(.vertical, 4)
                }
                ForEach(coordinator.enabledKinds, id: \.self) { kind in
                    if let snap = coordinator.snapshots[kind] {
                        ProviderCard(snapshot: snap)
                    } else {
                        ProviderCard(snapshot: ProviderSnapshot(
                            kind: kind, plan: nil, windows: [], footnote: nil,
                            state: .unreachable, fetchedAt: Date(),
                            warnPercent: nil, criticalPercent: nil, retryAfterSeconds: nil
                        ))
                    }
                    if kind != coordinator.enabledKinds.last {
                        Divider().overlay(Color.white.opacity(0.07))
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 10)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            // No "AI Usage" title: it pushed the "updated …" label right
            // into the physical notch, where the bezel cut it off. With the
            // title gone the timestamp sits at the panel's left edge, clear
            // of the notch.
            if let latest = coordinator.snapshots.values.map(\.fetchedAt).max() {
                Text("updated \(latest, style: .time)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Color.white.opacity(0.4))
            }
            Spacer()
            Button {
                Task { await coordinator.refreshAll(force: true) }
            } label: {
                if coordinator.isRefreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.white.opacity(0.75))
            .help("Refresh now")
            .disabled(coordinator.isRefreshing)

            Button { controller.togglePin() } label: {
                Image(systemName: controller.isPinned ? "pin.fill" : "pin")
            }
            .buttonStyle(.plain)
            .foregroundStyle(controller.isPinned ? Color.yellow : Color.white.opacity(0.75))
            .help(controller.isPinned ? "Unpin and close" : "Pin open")

            Button { NotificationCenter.default.post(name: .openSettings, object: nil) } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.white.opacity(0.75))
            .help("Settings")
        }
        .frame(height: 22)
    }
}

struct ProviderCard: View {
    var snapshot: ProviderSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                ZStack {
                    Circle().fill(snapshot.kind.brandColor)
                    ProviderLogo.image(for: snapshot.kind)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 13, height: 13)
                        .foregroundStyle(.white)
                }
                .frame(width: 22, height: 22)

                VStack(alignment: .leading, spacing: 0) {
                    Text(snapshot.kind.displayName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                    if let plan = snapshot.plan {
                        Text(plan)
                            .font(.system(size: 9.5))
                            .foregroundStyle(Color.white.opacity(0.45))
                    }
                }

                Spacer()

                if snapshot.hasWindows {
                    HStack(spacing: 4) {
                        Circle().fill(snapshot.worstColor).frame(width: 6, height: 6)
                        Text("\(Int(snapshot.worstPercent.rounded()))% used")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(snapshot.worstColor)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(snapshot.worstColor.opacity(0.15), in: Capsule())
                }
            }

            if snapshot.hasWindows {
                ForEach(snapshot.windows) { window in
                    UsageRow(window: window, color: snapshot.severityColor(for: window.clampedPercent))
                }
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.orange)
                    Text(snapshot.state.remedy)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.6))
                    if [.signedOut, .expired, .noSubscription].contains(snapshot.state) {
                        Button("Sign in…") {
                            NotificationCenter.default.post(name: .openSettings, object: nil)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold))
                        .underline()
                        .foregroundStyle(snapshot.kind.brandColor)
                    }
                }
            }

            if snapshot.state == .stale && snapshot.hasWindows {
                let reason = snapshot.failureState?.remedy ?? snapshot.state.remedy
                Text("Stale since \(snapshot.fetchedAt, style: .time) — \(reason)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Color.orange.opacity(0.9))
            } else if let footnote = snapshot.footnote {
                Text(footnote)
                    .font(.system(size: 9.5))
                    .foregroundStyle(Color.white.opacity(0.4))
            }
        }
        .accessibilityElement(children: .contain)
    }
}

struct UsageRow: View {
    var window: UsageWindow
    var color: Color

    var body: some View {
        HStack(spacing: 8) {
            Text(window.label)
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.65))
                .frame(width: 132, alignment: .leading)

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.09))
                    Capsule()
                        .fill(color)
                        .frame(width: max(proxy.size.width * window.clampedPercent / 100, window.clampedPercent > 0 ? 4 : 0))
                }
            }
            .frame(height: 6)

            Text("\(Int(window.clampedPercent.rounded()))%")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white)
                .frame(width: 34, alignment: .trailing)

            Text(resetCountdown(window.resetsAt))
                .font(.system(size: 10))
                .foregroundStyle(Color.white.opacity(0.45))
                .frame(width: 88, alignment: .trailing)
        }
        .frame(height: 18)
        .help(window.resetsAt.map { "Resets \(resetAbsolute($0))" } ?? "")
        .accessibilityLabel("\(window.label): \(Int(window.clampedPercent)) percent used, \(resetCountdown(window.resetsAt))")
    }
}
