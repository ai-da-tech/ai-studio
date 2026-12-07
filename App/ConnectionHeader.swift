import SwiftUI

/// The head of a connection in the Databases sidebar: its name, then what it is and where — engine, version, and
/// `user@host:port/database` — with a button that connects again. One look for every kind of database.
struct ConnectionHeader: View {
    let icon: String
    let name: String
    var details: [String?] = []
    var help: LocalizedStringKey = "Connect again"
    let reload: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                let line = details.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                if !line.isEmpty {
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
