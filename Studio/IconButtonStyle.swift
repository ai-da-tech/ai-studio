import StudioArt
import SwiftUI

/// An icon button in a row — edit, copy, delete — that shows it is there and that it was pressed: a soft background
/// on hover, a darker one while pressed. Borderless icons gave no sign of either (the user, 2026-12-11).
struct IconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        IconButtonBody(configuration: configuration)
    }
}

private struct IconButtonBody: View {
    let configuration: ButtonStyle.Configuration
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .foregroundStyle(hovering && isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .frame(minWidth: 22, minHeight: 20)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.22 : hovering && isEnabled ? 0.09 : 0))
            )
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.snappy(duration: 0.12), value: configuration.isPressed)
            .onHover { hovering = $0 }
    }
}

/// Copies a text, and says so: the icon turns into a green check for a moment.
struct CopyIconButton: View {
    let text: () -> String
    var help: LocalizedStringKey = "Copy"
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text(), forType: .string)
            withAnimation(.snappy) { copied = true }
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                withAnimation(.snappy) { copied = false }
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.clipboard")
                .foregroundStyle(copied ? AnyShapeStyle(StudioColor.success) : AnyShapeStyle(.secondary))
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(IconButtonStyle())
        .help(copied ? "Copied" : help)
        .accessibilityLabel(copied ? "Copied" : help)
    }
}
