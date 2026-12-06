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
                .font(.caption2.weight(.medium))
                .foregroundStyle(.primary.opacity(0.85))
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Color.primary.opacity(0.09), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        )
    }
}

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
}
