import CodeEditing
import LanguageServers
import SwiftUI

extension LanguageServer.Relation {
    var title: String {
        switch self {
        case .callers: String(localized: "Incoming calls")
        case .callees: String(localized: "Outgoing calls")
        case .parents: String(localized: "Supertypes")
        case .children: String(localized: "Subtypes")
        }
    }
}

struct EditorHierarchy: View {
    let languages: ProjectLanguages
    let url: URL
    let text: String
    let point: (Int, Int)
    let relation: LanguageServer.Relation
    let close: () -> Void
    @State private var server: LanguageServer?
    @State private var trail: [LanguageServer.HierarchyItem] = []
    @State private var items: [LanguageServer.HierarchyItem] = []
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Button { trail.removeLast() } label: { Image(systemName: "chevron.left") }
                    .disabled(trail.isEmpty || loading)
                Text(verbatim: relation.title).font(.headline)
                Text(verbatim: trail.map(\.name).joined(separator: " › ")).lineLimit(1).truncationMode(.head)
                Spacer()
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
            List(items.indices, id: \.self) { i in
                let item = items[i]
                let location = item.location
                let start = location.range.start
                HStack {
                    Button {
                        close()
                        languages.go(to: EditorLocation(path: location.path, line: start.line, character: start.character))
                    } label: {
                        VStack(alignment: .leading) {
                            Text(verbatim: item.name)
                            Text(verbatim: "\(location.path):\(start.line + 1)").font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.head)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Button { trail.append(item) } label: { Image(systemName: "chevron.right") }
                        .help(Text(verbatim: relation.title))
                }
            }
            .disabled(loading)
            .overlay {
                if loading { ProgressView() }
                else if items.isEmpty { Text(error ?? String(localized: "No related symbols")).foregroundStyle(.secondary) }
            }
        }
        .padding().frame(width: 650, height: 420)
        .task(id: trail.count) {
            loading = true
            items = []
            error = nil
            do {
                if let item = trail.last, let server {
                    let result = try await server.related(to: item, by: relation)
                    try Task.checkCancellation()
                    items = result
                } else {
                    let (source, roots) = try await languages.hierarchy(url, text: text, at: point, relation: relation)
                    try Task.checkCancellation()
                    server = source
                    if roots.count == 1, let root = roots.first {
                        let result = try await source.related(to: root, by: relation)
                        try Task.checkCancellation()
                        items = result
                    } else { items = roots }
                }
            } catch {
                if Task.isCancelled { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
    }
}
