import SwiftUI

/// The head of a connection in the Databases sidebar: its name, then what it is (engine, version) and, on a line of
/// its own, where (`user@host:port/database`) — with a button that connects again. One look for every kind of database.
struct ConnectionHeader: View {
    let icon: String
    let name: String
    var details: [String?] = []
    var help: LocalizedStringKey = "Connect again"
    /// Whether what is under the header shows; a chevron before the icon folds it when given.
    var isExpanded: Binding<Bool>?
    let reload: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let isExpanded {
                Button {
                    withAnimation(.snappy) { isExpanded.wrappedValue.toggle() }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                        .frame(width: 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(isExpanded.wrappedValue ? "Hide" : "Show")
            }
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                // What it is on one line, where it is — the longest, often a host name — on its own.
                let shown = details.compactMap { $0 }.filter { !$0.isEmpty }
                ForEach(Array([shown.dropLast().joined(separator: " · "), shown.last ?? ""].filter { !$0.isEmpty }.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(Text(verbatim: line))
                }
            }
            Spacer(minLength: 4)
            Button(action: reload) {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help(help)
            .accessibilityLabel(help)
        }
        .textCase(nil)
        .padding(.vertical, 2)
    }
}
