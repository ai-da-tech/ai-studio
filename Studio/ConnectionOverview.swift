import SwiftUI

/// A destination picker that only reads the navigator's existing state.
struct ConnectionOverview<Content: View>: View {
    let title: LocalizedStringKey
    let hint: LocalizedStringKey
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.title2.weight(.semibold))
                Text(hint).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                LazyVStack(spacing: 6, content: content)
                    .padding(.top, 6)
            }
            .frame(maxWidth: 620, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity)
        }
    }
}

struct ConnectionChoice: View {
    let name: String
    let icon: String
    var detail: String?
    var reconnect = false
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(.secondary).frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: name).fontWeight(.medium)
                    if let detail, !detail.isEmpty {
                        Text(verbatim: detail).font(.callout).foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if reconnect { Text("Connect Again").font(.callout).foregroundStyle(.tint) }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            .padding(12)
            .background(.primary.opacity(hovered ? 0.1 : 0.045), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}
