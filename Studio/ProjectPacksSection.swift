import Environments
import Store
import SwiftUI

/// Edit Project → Rules: the packs the project links. Linked, not copied: the project's agents get each pack's rules
/// and skills as the pack is at their turn, its own rules below on top.
struct ProjectPacksSection: View {
    @Bindable var draft: ProjectDraft
    @State private var library = PackLibrary.shared

    /// Packs the project names that aren't on this Mac (removed, or not cloned here yet).
    private var missing: [String] { draft.packs.filter { id in !library.installed.contains { $0.id == id } } }

    var body: some View {
        Section {
            LabeledContent {
                Text("Always").foregroundStyle(.secondary)
            } label: {
                packLabel(library.base)
            }
            ForEach(library.installed) { pack in
                Toggle(isOn: Binding(get: { draft.packs.contains(pack.id) }, set: { on in
                    draft.packs.removeAll { $0 == pack.id }
                    if on { draft.packs.append(pack.id) }
                })) {
                    packLabel(pack)
                }
            }
            ForEach(missing, id: \.self) { id in
                HStack {
                    Label { Text("\(id) is not on this Mac") } icon: { Image(systemName: "exclamationmark.triangle") }
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Unlink") { draft.packs.removeAll { $0 == id } }
                }
            }
        } header: {
            Text("Packs")
        } footer: {
            Text("Rules and skills for every role, linked rather than copied: a change to a pack reaches this project at its agents’ next turn. This project’s own rules below come on top. Agents → Library → Packs adds packs.")
        }
        .onAppear { library.reload() }
    }

    private func packLabel(_ pack: Pack) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: pack.name)
            if !pack.summary.isEmpty {
                Text(verbatim: pack.summary).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }
}
