import RelativityCore
import SwiftUI

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

extension HostAccentColor {
    var swiftUIColor: Color {
        switch self {
        case .blue: return .blue
        case .indigo: return .indigo
        case .teal: return .teal
        case .green: return .green
        case .orange: return .orange
        case .pink: return .pink
        case .purple: return .purple
        }
    }
}

extension HostConnectionState {
    var statusColor: Color {
        switch self {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .unauthorized, .error: return .red
        case .disconnected: return .gray
        }
    }

    var shortLabel: String {
        switch self {
        case .connected: return "Online"
        case .connecting: return "Connecting"
        case .reconnecting(let attempt): return "Reconnecting (\(attempt))"
        case .unauthorized: return "Unauthorized"
        case .error(let msg): return "Error: \(msg)"
        case .disconnected: return "Offline"
        }
    }
}

extension SessionRunState {
    var badgeColor: Color {
        switch self {
        case .idle: return .secondary
        case .running: return .blue
        case .waitingApproval: return .orange
        case .crashed: return .red
        }
    }

    var badgeLabel: String {
        switch self {
        case .idle: return "Idle"
        case .running: return "Running"
        case .waitingApproval: return "Approval Needed"
        case .crashed: return "Crashed"
        }
    }
}

enum RelativityLayout {
    static let sidebarMinWidth: CGFloat = 240
    static let sidebarIdealWidth: CGFloat = 280
    static let sidebarMaxWidth: CGFloat = 360
    static let transcriptMaxWidth: CGFloat = 760
    static let userBubbleCornerRadius: CGFloat = 14

    static var transcriptHorizontalPadding: CGFloat {
        #if os(macOS)
        return 24
        #else
        return 16
        #endif
    }

    static var floatingComposerBottomPadding: CGFloat {
        #if os(macOS)
        return 14
        #else
        return 10
        #endif
    }

    static var maxUserBubbleWidth: CGFloat {
        #if os(macOS)
        return 560
        #else
        return 320
        #endif
    }
}

enum RelativityFontScale {
    static let storageKey = "relativity.macFontScale"
    static let defaultScale: Double = 1.0
    static let minScale: Double = 0.75
    static let maxScale: Double = 1.75
    static let step: Double = 0.10

    static func clamped(_ value: Double) -> Double {
        let bounded = min(max(value, minScale), maxScale)
        return (bounded * 100).rounded() / 100
    }

    static func zoomIn(_ current: Double) -> Double {
        clamped(current + step)
    }

    static func zoomOut(_ current: Double) -> Double {
        clamped(current - step)
    }

    static func isDefault(_ value: Double) -> Bool {
        abs(clamped(value) - defaultScale) < 0.001
    }

    static func percentageLabel(_ value: Double) -> String {
        "\(Int((clamped(value) * 100).rounded()))%"
    }
}

private struct RelativityFontScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1.0
}

extension EnvironmentValues {
    var relativityFontScale: CGFloat {
        get { self[RelativityFontScaleKey.self] }
        set { self[RelativityFontScaleKey.self] = newValue }
    }
}

enum PlatformClipboard {
    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = text
        #endif
    }

    static func readString() -> String? {
        #if os(macOS)
        return NSPasteboard.general.string(forType: .string)
        #elseif os(iOS)
        return UIPasteboard.general.string
        #else
        return nil
        #endif
    }
}

struct HostBadge: View {
    let name: String
    let color: HostAccentColor
    var isOnline: Bool = true

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(isOnline ? color.swiftUIColor : .gray)
                .frame(width: 6, height: 6)
            Text(name)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

#if os(macOS)
enum MacMenuPlacement {
    case belowLeading
    case aboveLeading
}

enum MacMenuItemSpec {
    case action(
        title: String,
        symbol: String? = nil,
        isSelected: Bool = false,
        isEnabled: Bool = true,
        handler: @MainActor () -> Void
    )
    case submenu(
        title: String,
        symbol: String? = nil,
        isSelected: Bool = false,
        children: [MacMenuItemSpec]
    )
    case separator
}

private final class MacMenuAnchorHolder {
    weak var view: FlippedMenuAnchorNSView?
}

private final class FlippedMenuAnchorNSView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class MacMenuActionTarget: NSObject {
    private let handler: @MainActor () -> Void

    init(handler: @escaping @MainActor () -> Void) {
        self.handler = handler
    }

    @objc func invoke() {
        MainActor.assumeIsolated {
            handler()
        }
    }
}

private struct MacMenuAnchorRepresentable: NSViewRepresentable {
    let holder: MacMenuAnchorHolder

    func makeNSView(context: Context) -> FlippedMenuAnchorNSView {
        let view = FlippedMenuAnchorNSView(frame: .zero)
        holder.view = view
        return view
    }

    func updateNSView(_ nsView: FlippedMenuAnchorNSView, context: Context) {
        holder.view = nsView
    }
}

/// SwiftUI-styled button whose activation pops an anchored AppKit `NSMenu` at its bounds.
struct MacAnchoredMenuButton<Label: View>: View {
    var placement: MacMenuPlacement = .belowLeading
    let items: () -> [MacMenuItemSpec]
    @ViewBuilder let label: () -> Label

    @State private var holder = MacMenuAnchorHolder()

    var body: some View {
        Button {
            presentMenu()
        } label: {
            label()
        }
        .buttonStyle(.plain)
        .background(
            MacMenuAnchorRepresentable(holder: holder)
                .allowsHitTesting(false)
        )
    }

    private func presentMenu() {
        guard let anchorView = holder.view else { return }
        let specs = items()
        guard !specs.isEmpty else { return }

        let menu = NSMenu()
        menu.autoenablesItems = false
        populate(menu: menu, with: specs)
        menu.update()

        let point: NSPoint
        switch placement {
        case .belowLeading:
            point = NSPoint(x: 0, y: anchorView.bounds.height + 6)
        case .aboveLeading:
            let menuHeight = max(menu.size.height, 44)
            point = NSPoint(x: 0, y: -(menuHeight + 6))
        }
        menu.popUp(positioning: nil, at: point, in: anchorView)
    }

    private func populate(menu: NSMenu, with specs: [MacMenuItemSpec]) {
        for spec in specs {
            switch spec {
            case .separator:
                menu.addItem(.separator())
            case .action(let title, let symbol, let isSelected, let isEnabled, let handler):
                let target = MacMenuActionTarget(handler: handler)
                let item = NSMenuItem(
                    title: title,
                    action: #selector(MacMenuActionTarget.invoke),
                    keyEquivalent: ""
                )
                item.target = target
                item.representedObject = target
                item.isEnabled = isEnabled
                item.state = isSelected ? .on : .off
                if let symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
                    image.isTemplate = true
                    item.image = image
                }
                menu.addItem(item)
            case .submenu(let title, let symbol, let isSelected, let children):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.state = isSelected ? .on : .off
                if let symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
                    image.isTemplate = true
                    item.image = image
                }
                let sub = NSMenu(title: title)
                sub.autoenablesItems = false
                populate(menu: sub, with: children)
                item.submenu = sub
                menu.addItem(item)
            }
        }
    }
}
#endif

extension View {
    /// Applies native Apple Liquid Glass on iOS 26 / macOS 26+, falling back to
    /// an ultra-thin material card on earlier OS versions.
    @ViewBuilder
    func relativityGlassCard(
        cornerRadius: CGFloat = 20,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, macOS 26.0, *) {
            let base = tint.map { Glass.regular.tint($0) } ?? Glass.regular
            let configured = interactive ? base.interactive() : base
            glassEffect(configured, in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                )
        }
    }

    /// Applies native Apple Liquid Glass in a Capsule on iOS 26 / macOS 26+.
    @ViewBuilder
    func relativityGlassCapsule(
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            let base = tint.map { Glass.regular.tint($0) } ?? Glass.regular
            let configured = interactive ? base.interactive() : base
            glassEffect(configured, in: Capsule())
        } else {
            background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                )
        }
    }

    /// Applies native Liquid Glass button styles on iOS 26 / macOS 26+, with
    /// bordered fallbacks on earlier OS versions.
    @ViewBuilder
    func relativityGlassButton(prominent: Bool = false) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            if prominent {
                buttonStyle(.glassProminent)
            } else {
                buttonStyle(.glass)
            }
        } else {
            if prominent {
                buttonStyle(.borderedProminent)
            } else {
                buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder
    func relativitySoftScrollEdges(_ edges: Edge.Set = .all) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            scrollEdgeEffectStyle(.soft, for: edges)
        } else {
            self
        }
    }

    @ViewBuilder
    func relativityAutomaticScrollEdges(_ edges: Edge.Set = .top) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            scrollEdgeEffectStyle(.automatic, for: edges)
        } else {
            self
        }
    }

    @ViewBuilder
    func relativitySwipeActionsContainer() -> some View {
        if #available(iOS 27.0, macOS 27.0, *) {
            swipeActionsContainer()
        } else {
            self
        }
    }

    @ViewBuilder
    func relativitySheetSurface(focused: Bool = false) -> some View {
        #if os(macOS)
        if #available(macOS 15.0, *) {
            presentationBackground(focused ? .thickMaterial : .regularMaterial)
        } else {
            self
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func relativityBackgroundExtension() -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            backgroundExtensionEffect()
        } else {
            self
        }
    }

    @ViewBuilder
    func relativityFloatingToolbar() -> some View {
        #if os(macOS)
        if #available(macOS 15.0, *) {
            toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            toolbarBackground(.hidden, for: .windowToolbar)
        }
        #else
        if #available(iOS 26.0, *) {
            self
        } else if #available(iOS 18.0, *) {
            toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        } else {
            toolbarBackground(.hidden, for: .navigationBar)
        }
        #endif
    }

    @ViewBuilder
    func relativityNavigationSubtitle(_ subtitle: String) -> some View {
        if #available(iOS 26.0, macOS 11.0, *) {
            navigationSubtitle(subtitle)
        } else {
            self
        }
    }

    @ViewBuilder
    func relativityBottomPinDetector(onNearBottomChanged: @escaping (Bool) -> Void) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            onScrollGeometryChange(for: Bool.self) { geo in
                let maxVisibleY = geo.contentOffset.y + geo.visibleRect.height
                return geo.contentSize.height - maxVisibleY <= 48
            } action: { _, nearBottom in
                onNearBottomChanged(nearBottom)
            }
        } else {
            self
        }
    }

    #if os(iOS)
    @ViewBuilder
    func relativityTabBarMinimizeOnScroll() -> some View {
        if #available(iOS 26.0, *) {
            tabBarMinimizeBehavior(.onScrollDown)
        } else {
            self
        }
    }

    @ViewBuilder
    func relativityTabBottomAccessory<Accessory: View>(
        isEnabled: Bool,
        @ViewBuilder content: () -> Accessory
    ) -> some View {
        if #available(iOS 26.1, *) {
            tabViewBottomAccessory(isEnabled: isEnabled, content: content)
        } else {
            self
        }
    }

    @ViewBuilder
    func relativityTabSearchActivation() -> some View {
        if #available(iOS 26.0, *) {
            tabViewSearchActivation(.searchTabSelection)
        } else {
            self
        }
    }
    #endif
}

extension ToolbarContent {
    @ToolbarContentBuilder
    func relativityHideSharedBackground() -> some ToolbarContent {
        if #available(iOS 26.0, macOS 26.0, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}
