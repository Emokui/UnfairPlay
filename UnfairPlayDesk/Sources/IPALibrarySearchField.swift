import AppKit
import SwiftUI

struct IPALibrarySearchField: View {
    let prompt: LocalizedStringKey
    @Binding var query: String
    @FocusState private var editing: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $query)
                .textFieldStyle(.plain)
                .focused($editing)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain).help("清除搜索")
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(DeskAppearance.background, in: RoundedRectangle(cornerRadius: 8))
        .endSearchOnOutsideClick(when: editing) { editing = false }
    }
}

extension View {
    func endSearchOnOutsideClick(when focused: Bool, _ endEditing: @escaping @MainActor () -> Void) -> some View {
        background {
            if focused {
                OutsideSearchClick(endEditing: endEditing).allowsHitTesting(false)
            }
        }
    }
}

// SwiftUI buttons and empty space on macOS can leave the text editor active.
// Observe only clicks in this search field's own window while it's focused.
// Never consume the click that should activate a row, filter or button.
private struct OutsideSearchClick: NSViewRepresentable {
    let endEditing: @MainActor () -> Void

    final class Coordinator {
        var monitor: Any?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let field = NSView()
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak field, endEditing] event in
            guard let field, let window = field.window, event.window === window,
                  !field.bounds.contains(field.convert(event.locationInWindow, from: nil)) else { return event }
            endEditing()
            return event
        }
        return field
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
        coordinator.monitor = nil
    }
}
