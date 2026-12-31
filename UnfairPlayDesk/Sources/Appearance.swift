import SwiftUI
import AppKit
import Combine

@MainActor
final class DeskTheme: ObservableObject {
    static let shared = DeskTheme()
    @Published private(set) var preference: String = UserDefaults.standard.string(forKey: "deskAppearance") ?? "system"
    @Published private(set) var isDark: Bool = DeskTheme.resolveIsDark(for: UserDefaults.standard.string(forKey: "deskAppearance") ?? "system")
    private var observer: AnyCancellable?

    private init() {
        observer = DistributedNotificationCenter.default()
            .publisher(for: Notification.Name("AppleInterfaceThemeChangedNotification"))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.preference == "system" else { return }
                for window in NSApp.windows {
                    window.appearance = nil
                    window.invalidateShadow()
                    window.contentView?.needsDisplay = true
                }
                let nextDark = Self.resolveIsDark(for: "system")
                if self.isDark != nextDark {
                    self.isDark = nextDark
                } else {
                    self.objectWillChange.send()
                }
            }
    }

    static func resolveIsDark(for preference: String) -> Bool {
        switch preference {
        case "dark":
            return true
        case "light":
            return false
        default:
            return (UserDefaults.standard.string(forKey: "AppleInterfaceStyle") ?? "").lowercased() == "dark"
        }
    }

    func apply(_ newPreference: String) {
        preference = newPreference
        let target: NSAppearance? = switch newPreference {
        case "dark": NSAppearance(named: .darkAqua)
        case "light": NSAppearance(named: .aqua)
        default: nil
        }
        NSApp.appearance = target
        for window in NSApp.windows {
            window.appearance = target
            window.invalidateShadow()
            window.contentView?.needsDisplay = true
        }
        let nextDark = Self.resolveIsDark(for: newPreference)
        if isDark != nextDark {
            isDark = nextDark
        } else {
            objectWillChange.send()
        }
    }
}

enum DeskAppearance {
    static let icon = Bundle.main.resourceURL.flatMap { NSImage(contentsOf: $0.appendingPathComponent("AppIcon.png")) }

    private static var dark: Bool {
        MainActor.assumeIsolated { DeskTheme.shared.isDark }
    }

    static var accent: Color {
        dark ? Color(.sRGB, red: 0.68, green: 0.66, blue: 1.0, opacity: 1)
             : Color(.sRGB, red: 0.36, green: 0.36, blue: 0.82, opacity: 1)
    }
    static var activeFill: Color {
        dark ? Color(.sRGB, red: 0.36, green: 0.33, blue: 0.72, opacity: 1)
             : Color(.sRGB, red: 0.36, green: 0.36, blue: 0.82, opacity: 1)
    }
    static var background: Color {
        dark ? Color(.sRGB, red: 0.105, green: 0.11, blue: 0.14, opacity: 1)
             : Color(.sRGB, red: 0.965, green: 0.968, blue: 0.982, opacity: 1)
    }
    static var sidebar: Color {
        dark ? Color(.sRGB, red: 0.125, green: 0.13, blue: 0.165, opacity: 1)
             : Color(.sRGB, red: 0.935, green: 0.941, blue: 0.964, opacity: 1)
    }
    static var surface: Color {
        dark ? Color(.sRGB, red: 0.16, green: 0.165, blue: 0.20, opacity: 1)
             : Color(.sRGB, red: 1.0, green: 1.0, blue: 1.0, opacity: 1)
    }
    static let contentWidth: CGFloat = 880

    @MainActor static func apply(_ preference: String) {
        DeskTheme.shared.apply(preference)
    }
}

// Keep a stable hit area at the trailing edge, disjoint from row buttons inside content.
struct AccountScrollList<Content: View>: View {
    private static var gutterWidth: CGFloat { 14 }
    @ViewBuilder let content: () -> Content
    @Namespace private var contentID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var frame: CGRect?
    @ViewState private var moving = false
    @ViewState private var hovering = false
    @ViewState private var hideTask: Task<Void, Never>?
    @GestureState private var grabOffset: CGFloat? = nil

    static func thumb(content: CGRect, visible: CGFloat) -> CGRect? {
        guard visible > 0, content.height > visible + 0.5 else { return nil }
        let height = min(visible, max(22, visible * visible / content.height))
        let progress = min(1, max(0, -content.minY / (content.height - visible)))
        return CGRect(x: 0, y: progress * (visible - height), width: 6, height: height)
    }

    static func grab(at y: CGFloat, in thumb: CGRect) -> CGFloat {
        (thumb.minY...thumb.maxY).contains(y) ? y - thumb.minY : thumb.height / 2
    }

    static func progress(at y: CGFloat, grab: CGFloat, height: CGFloat, visible: CGFloat) -> CGFloat {
        guard visible > height else { return 0 }
        return min(1, max(0, (y - grab) / (visible - height)))
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.vertical, showsIndicators: false) {
                content()
                    .padding(.trailing, Self.gutterWidth)
                    .id(contentID)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView(axis: .vertical)) } action: { next in
                        if let frame, frame.minY != next.minY {
                            if !moving { moving = true }
                            hideTask?.cancel()
                            hideTask = Task { @MainActor in
                                do { try await Task.sleep(for: .milliseconds(550)) } catch { return }
                                moving = false
                            }
                        }
                        frame = next
                    }
            }
            .scrollIndicators(.never)
            .overlay(alignment: .trailing) {
                GeometryReader { proxy in
                    let visible = proxy.size.height
                    if let frame, let thumb = Self.thumb(content: frame, visible: visible) {
                        let active = hovering || grabOffset != nil
                        let show = active || moving
                        ZStack(alignment: .topTrailing) {
                            Color.clear
                            Capsule().fill(.secondary.opacity(active ? 0.82 : 0.60))
                                .frame(width: active ? 8 : thumb.width, height: thumb.height)
                                .padding(.trailing, 1)
                                .offset(y: thumb.minY)
                                .opacity(show ? 1 : 0)
                                .animation(reduceMotion ? nil : .easeOut(duration: show ? 0.08 : 0.2), value: show)
                        }
                        .contentShape(Rectangle())
                        .onHover { hovering = $0 }
                        .gesture(DragGesture(minimumDistance: 0)
                            .updating($grabOffset) { value, offset, _ in
                                if offset == nil { offset = Self.grab(at: value.startLocation.y, in: thumb) }
                            }
                            .onChanged { value in
                                let grab = grabOffset ?? Self.grab(at: value.startLocation.y, in: thumb)
                                let y = Self.progress(at: value.location.y, grab: grab, height: thumb.height, visible: visible)
                                // Align the same fraction of the full content and viewport.
                                reader.scrollTo(contentID, anchor: UnitPoint(x: 0.5, y: y))
                            })
                    }
                }
                .frame(width: Self.gutterWidth)
                .accessibilityHidden(true)
            }
        }
        .onDisappear {
            hideTask?.cancel()
            hideTask = nil
            moving = false
            hovering = false
        }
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

private struct DeskCardModifier: ViewModifier {
    let cornerRadius: CGFloat
    @ObservedObject private var theme = DeskTheme.shared
    func body(content: Content) -> some View {
        let _ = theme.isDark
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DeskAppearance.surface, in: RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(Color.primary.opacity(theme.isDark ? 0.06 : 0.035), lineWidth: 1))
    }
}

extension View {
    func deskCard(cornerRadius: CGFloat = 16) -> some View {
        modifier(DeskCardModifier(cornerRadius: cornerRadius))
    }
}

struct DeskPrimaryButtonStyle: ButtonStyle {
    var compact = false
    @ObservedObject private var theme = DeskTheme.shared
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

struct DeskDestructiveButtonStyle: ButtonStyle {
    var compact = false
    @ObservedObject private var theme = DeskTheme.shared
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        let fill = theme.isDark
            ? Color(.sRGB, red: 0.82, green: 0.24, blue: 0.26, opacity: 1)
            : Color(.sRGB, red: 0.86, green: 0.21, blue: 0.23, opacity: 1)
        configuration.label
            .font(.system(size: compact ? 11 : 12, weight: .semibold))
            .padding(.horizontal, compact ? 14 : 18).padding(.vertical, compact ? 7 : 11)
            .foregroundStyle(enabled ? Color.white : Color.secondary)
            .background(enabled ? fill.opacity(configuration.isPressed ? 0.82 : 1) : Color.red.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.975 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct DeskConfirmationPrompt: Identifiable {
    let id = UUID()
    let symbol: String
    let title: String
    let subtitle: String?
    let message: String
    let highlights: [String]
    let confirmTitle: String
    let destructive: Bool
    let action: () -> Void
}

struct DeskConfirmationSheet: View {
    let prompt: DeskConfirmationPrompt
    let dismiss: () -> Void

    var body: some View {
        let tint = prompt.destructive ? Color.red : DeskAppearance.accent
        VStack(spacing: 15) {
            VStack(spacing: 8) {
                Image(systemName: prompt.symbol)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: 48, height: 48)
                    .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 13))
                    .accessibilityHidden(true)
                Text(prompt.title)
                    .font(.system(size: 17, weight: .semibold))
                    .multilineTextAlignment(.center)
                if let subtitle = prompt.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(prompt.message)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)

            if !prompt.highlights.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(prompt.highlights, id: \.self) { line in
                        HStack(alignment: .top, spacing: 7) {
                            Circle()
                                .fill(tint.opacity(0.65))
                                .frame(width: 5, height: 5)
                                .padding(.top, 5)
                            Text(line)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DeskAppearance.background, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.045), lineWidth: 1))
            }

            HStack(spacing: 10) {
                Spacer()
                Button("取消", role: .cancel, action: dismiss)
                    .keyboardShortcut(.cancelAction)
                if prompt.destructive {
                    Button(prompt.confirmTitle) {
                        let work = prompt.action
                        dismiss()
                        work()
                    }
                    .buttonStyle(DeskDestructiveButtonStyle(compact: true))
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button(prompt.confirmTitle) {
                        let work = prompt.action
                        dismiss()
                        work()
                    }
                    .buttonStyle(DeskPrimaryButtonStyle(compact: true))
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 410)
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
    @ObservedObject private var theme = DeskTheme.shared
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
