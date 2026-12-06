import Environments
import StudioArt
import SwiftUI

/// ⇧⌘O: a file of the project by a few letters of its name or path, across all its repositories, each result
/// saying which repository it is in. `api/` in the query keeps to the repository api.
struct GoToFile: View {
    let roots: [String]
    let host: any ProjectHost
    /// The files read last time, shown at once while they are read again.
    @Binding var index: [IndexedFile]
    let open: (IndexedFile) -> Void
    let close: () -> Void

    @State private var query = ""
    @State private var found: [IndexedFile] = []
    @State private var highlighted = 0
    @State private var reading = true
    @FocusState private var focused: Bool

    private var isMulti: Bool { roots.count > 1 }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass").foregroundStyle(.secondary)
                TextField("Go to File", text: $query, prompt: Text(isMulti ? "File name or path; repo/ for one repository" : "File name or path"))
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit(run)
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.escape) { close(); return .handled }
                if reading { ProgressView().controlSize(.small) }
            }
            .padding(14)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(found.enumerated()), id: \.element) { position, file in
                            row(file, highlighted: position == highlighted)
                                .contentShape(Rectangle())
                                .onTapGesture { highlighted = position; run() }
                                .id(position)
                        }
                    }
                    .padding(8)
                }
                .overlay {
                    if found.isEmpty {
                        Group {
                            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                                Text("\(index.count) files in \(roots.count) repositories")
                            } else if reading && index.isEmpty {
                                Text("Reading the files…")
                            } else {
                                Text("Nothing matches")
                            }
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: highlighted) { proxy.scrollTo(highlighted) }
            }
        }
        .frame(width: 680, height: 460)
        .onAppear {
            focused = true
            #if DEBUG
            if let query = UserDefaults.standard.string(forKey: "StudioGoToFile") { self.query = query }
            #endif
        }
        .task { await read() }
        // Searching a large project takes a moment: off the main actor, the newest query only.
        .task(id: SearchKey(query: query, count: index.count)) {
            let query = query
            let files = index
            let results = await Task.detached(priority: .userInitiated) { FileIndex.search(query, in: files, count: 80) }.value
            guard !Task.isCancelled else { return }
            found = results
            highlighted = 0
        }
    }

    private struct SearchKey: Equatable {
        let query: String
        let count: Int
    }

    private func row(_ file: IndexedFile, highlighted: Bool) -> some View {
        HStack(spacing: 8) {
            FileIcon(fileName: file.name)
            Text(verbatim: file.name).lineLimit(1)
            Text(verbatim: file.folder)
                .font(.caption)
                .foregroundStyle(highlighted ? .white.opacity(0.8) : .secondary)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer(minLength: 8)
            if isMulti {
                HStack(spacing: 3) {
                    Image(systemName: "shippingbox")
                    Text(verbatim: file.repository).lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(highlighted ? .white : StudioColor.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Capsule().fill(highlighted ? Color.white.opacity(0.2) : StudioColor.accent.opacity(0.12)))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .foregroundStyle(highlighted ? .white : .primary)
        .background(highlighted ? StudioColor.accent : .clear, in: RoundedRectangle(cornerRadius: 7))
    }

    private func read() async {
        reading = true
        let files = await FileIndex.files(in: roots, on: host)
        if !Task.isCancelled { index = files }
        reading = false
    }

    private func move(_ step: Int) {
        guard !found.isEmpty else { return }
        highlighted = (highlighted + step + found.count) % found.count
    }

    private func run() {
        guard found.indices.contains(highlighted) else { return }
        let file = found[highlighted]
        close()
        open(file)
    }
}
