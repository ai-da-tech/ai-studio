import StudioArt
import SwiftUI

/// The head of a connection in the Databases sidebar, on one line: its name, then where it is
/// (`user@host:port/database`) in grey, what it is (engine, version) on hover, and a button that connects again.
/// One look for every kind of database.
struct ConnectionHeader: View {
    let icon: String
    let name: String
    var details: [String?] = []
    var help: LocalizedStringKey = "Connect again"
    /// Whether what is under the header shows; a chevron before the icon folds it when given.
    var isExpanded: Binding<Bool>?
    let reload: () -> Void

    var body: some View {
        // One line, as a tree's connection: the name, then where it is in grey; what it is shows on hover.
        let shown = details.compactMap { $0 }.filter { !$0.isEmpty }
        HStack(spacing: 5) {
            if let isExpanded {
                Button {
                    withAnimation(.snappy) { isExpanded.wrappedValue.toggle() }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                        .frame(width: 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(isExpanded.wrappedValue ? "Hide" : "Show")
            }
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(StudioColor.success)
                .frame(width: 14)
            Text(verbatim: name)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .layoutPriority(1)
            if let place = shown.last {
                Text(verbatim: place)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 2)
            Button(action: reload) {
                Image(systemName: "arrow.clockwise").font(.caption)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(help)
            .accessibilityLabel(help)
        }
        .help(Text(verbatim: ([name] + shown).joined(separator: "\n")))
        .textCase(nil)
        .padding(.vertical, 1)
    }
}
