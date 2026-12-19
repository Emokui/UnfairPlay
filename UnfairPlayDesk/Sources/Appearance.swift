import SwiftUI

enum DeskAppearance {
    static let icon = Bundle.main.resourceURL.flatMap { NSImage(contentsOf: $0.appendingPathComponent("AppIcon.png")) }
    private static func adaptive(_ name: String, light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: NSColor.Name(name)) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        })
    }
    static let accent = adaptive("deskAccent", light: NSColor(srgbRed: 0.36, green: 0.36, blue: 0.82, alpha: 1),
                                 dark: NSColor(srgbRed: 0.68, green: 0.66, blue: 1, alpha: 1))
    static let activeFill = adaptive("deskActiveFill", light: NSColor(srgbRed: 0.36, green: 0.36, blue: 0.82, alpha: 1),
                                     dark: NSColor(srgbRed: 0.36, green: 0.33, blue: 0.72, alpha: 1))
    static let background = adaptive("deskBackground", light: NSColor(srgbRed: 0.965, green: 0.968, blue: 0.982, alpha: 1),
                                     dark: NSColor(srgbRed: 0.105, green: 0.11, blue: 0.14, alpha: 1))
    static let sidebar = adaptive("deskSidebar", light: NSColor(srgbRed: 0.935, green: 0.941, blue: 0.964, alpha: 1),
                                  dark: NSColor(srgbRed: 0.125, green: 0.13, blue: 0.165, alpha: 1))
    static let surface = adaptive("deskSurface", light: .white,
                                  dark: NSColor(srgbRed: 0.16, green: 0.165, blue: 0.20, alpha: 1))
    static let contentWidth: CGFloat = 880
    @MainActor static func apply(_ preference: String) {
        let name: NSAppearance.Name? = preference == "dark" ? .darkAqua : preference == "light" ? .aqua : nil
        NSApp.appearance = name.flatMap { NSAppearance(named: $0) }
    }
}

struct DeskSheetHeader: View {
    let symbol: String
    let title: String
    let message: String
    var subtitle = ""

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 24, weight: .medium))
                .foregroundStyle(DeskAppearance.accent).frame(width: 48, height: 48)
                .background(DeskAppearance.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 13))
                .accessibilityHidden(true)
            Text(title).font(.system(size: 17, weight: .semibold))
            if !subtitle.isEmpty { Text(subtitle).font(.system(size: 12, weight: .medium)).lineLimit(1) }
            Text(message).font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity)
    }
}

extension View {
    func deskCard(cornerRadius: CGFloat = 16) -> some View {
        self.frame(maxWidth: .infinity, alignment: .leading)
            .background(DeskAppearance.surface, in: RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(Color.primary.opacity(0.035), lineWidth: 1))
    }
}

struct DeskPrimaryButtonStyle: ButtonStyle {
    var compact = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 11 : 12, weight: .semibold))
            .padding(.horizontal, compact ? 13 : 18).padding(.vertical, compact ? 7 : 11)
            .foregroundStyle(enabled ? Color.white : Color.secondary)
            .background(enabled ? DeskAppearance.activeFill.opacity(configuration.isPressed ? 0.8 : 1) : DeskAppearance.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.975 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct DeskEmptyState: View {
    var symbol: String
    var title: String
    var message: String
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: symbol).font(.system(size: 34, weight: .ultraLight))
                .foregroundStyle(DeskAppearance.accent).frame(width: 68, height: 68)
                .background(DeskAppearance.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 20))
            if !title.isEmpty { Text(title).font(.system(size: 16, weight: .medium)) }
            Text(message).font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(5)
        }.padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct DeskHover: ViewModifier {
    @ViewState private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.isEnabled) private var enabled
    func body(content: Content) -> some View {
        content.background(DeskAppearance.accent.opacity(hovered && enabled ? 0.075 : 0),
                           in: RoundedRectangle(cornerRadius: 9))
            .onHover { hovered = $0 }
            .animation(reduce ? nil : .easeOut(duration: 0.12), value: hovered)
    }
}

extension View {
    func deskHover() -> some View { modifier(DeskHover()) }
}
