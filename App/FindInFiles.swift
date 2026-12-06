import Environments
import StudioArt
import SwiftUI

/// ⇧⌘F: text in the project's files across all its repositories, by repository and file; a line opens its file there.
struct FindInFiles: View {
    let roots: [String]
    let host: any ProjectHost
    /// What was looked for last, kept while the project is open.
    @Binding var query: String
    @Binding var options: TextSearch.Options
    let open: (TextMatch) -> Void
    let close: () -> Void

    /// One repository alone, or nil for all.
    @State private var scope: String?
    @State private var found: [TextMatch] = []
    @State private var searching = false
    @State private var highlighted = 0
    @FocusState private var focused: Bool

    private var isMulti: Bool { roots.count > 1 }

    private struct Request: Equatable {
        let query: String
        let options: TextSearch.Options
        let scope: String?
    }

    /// The found lines by repository, then by file, in the order they came.
    private var groups: [(root: String, files: [(path: String, lines: [(index: Int, match: TextMatch)])])] {
        var result: [(root: String, files: [(path: String, lines: [(index: Int, match: TextMatch)])])] = []
        for (index, match) in found.enumerated() {
            if result.last?.root != match.root { result.append((match.root, [])) }
            if result[result.count - 1].files.last?.path != match.path { result[result.count - 1].files.append((match.path, [])) }
            let last = result[result.count - 1].files.count - 1
            result[result.count - 1].files[last].lines.append((index, match))
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "text.magnifyingglass").foregroundStyle(.secondary)
                TextField("Find in Files", text: $query, prompt: Text("Text to find in the project's files"))
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit(run)
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.escape) { close(); return .handled }
                if searching { ProgressView().controlSize(.small) }
                optionToggle("textformat", isOn: $options.matchCase, help: "Match Case")
                optionToggle("w.square", isOn: $options.wholeWords, help: "Words")
                optionToggle("asterisk", isOn: $options.regularExpression, help: "Regular Expression")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            HStack(spacing: 10) {
                Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary)
                TextField("File Mask", text: $options.files, prompt: Text("File mask, such as *.go, *.dart"))
                    .textFieldStyle(.plain)
                    .frame(maxWidth: 240)
                Spacer()
                if isMulti {
                    Picker("In", selection: $scope) {
                        Text("All Repositories (\(roots.count))").tag(String?.none)
                        Divider()
                        ForEach(roots, id: \.self) { root in
                            Text(verbatim: (root as NSString).lastPathComponent).tag(Optional(root))
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Text(summary).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            results
        }
        .frame(width: 820, height: 560)
        .onAppear { focused = true }
        // A moment after the last key, the newest request only.
        .task(id: Request(query: query, options: options, scope: scope)) {
            let request = Request(query: query, options: options, scope: scope)
            guard request.query.count >= 2 else {
                found = []
                searching = false
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            searching = true
            let matches = await TextSearch.search(request.query, options: request.options, in: request.scope.map { [$0] } ?? roots, on: host)
            guard !Task.isCancelled else { return }
            found = matches
            highlighted = 0
            searching = false
            #if DEBUG
            // `-StudioFindOpen YES` opens the first line found, for screenshots.
            if UserDefaults.standard.bool(forKey: "StudioFindOpen"), !matches.isEmpty { run() }
            #endif
        }
    }

    private var summary: String {
        guard !found.isEmpty else { return "" }
        let files = Set(found.map(\.file)).count
        // A repository with as many lines as are read from one had more.
        let full = Dictionary(grouping: found, by: \.root).values.contains { $0.count >= TextSearch.limit }
        return full ? String(localized: "\(found.count) lines in \(files) files; the first \(TextSearch.limit) per repository")
                    : String(localized: "\(found.count) lines in \(files) files")
    }

    private func optionToggle(_ symbol: String, isOn: Binding<Bool>, help: LocalizedStringKey) -> some View {
        Toggle(isOn: isOn) { Image(systemName: symbol) }
            .toggleStyle(.button)
            .buttonStyle(.borderless)
            .foregroundStyle(isOn.wrappedValue ? StudioColor.accent : .secondary)
            .help(help)
            .accessibilityLabel(Text(help))
    }

    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    ForEach(groups, id: \.root) { group in
                        Section {
                            ForEach(group.files, id: \.path) { file in
                                fileHeader(file.path, count: file.lines.count)
                                ForEach(file.lines, id: \.match.id) { line in
                                    lineRow(line.match, highlighted: line.index == highlighted)
                                        .contentShape(Rectangle())
                                        .onTapGesture { highlighted = line.index; run() }
                                        .id(line.index)
                                }
                            }
                        } header: {
                            if isMulti { repositoryHeader(group.root, count: group.files.reduce(0) { $0 + $1.lines.count }) }
                        }
                    }
                }
                .padding(.vertical, 6)
            }
            .overlay {
                if found.isEmpty {
                    Group {
                        if query.count < 2 { Text("Type at least two characters") }
                        else if searching { Text("Searching…") }
                        else { Text("Nothing found") }
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .onChange(of: highlighted) { proxy.scrollTo(highlighted) }
        }
    }

    private func repositoryHeader(_ root: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "shippingbox").foregroundStyle(StudioColor.accent)
            Text(verbatim: (root as NSString).lastPathComponent).fontWeight(.semibold)
            Text(verbatim: "\(count)").foregroundStyle(.tertiary)
            Spacer()
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(.bar)
    }

    private func fileHeader(_ path: String, count: Int) -> some View {
        HStack(spacing: 6) {
            FileIcon(fileName: (path as NSString).lastPathComponent)
            Text(verbatim: (path as NSString).lastPathComponent).font(.callout.weight(.medium))
            Text(verbatim: (path as NSString).deletingLastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            Spacer()
        }
        .padding(.leading, isMulti ? 24 : 14)
        .padding(.trailing, 14)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }

    private func lineRow(_ match: TextMatch, highlighted: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: "\(match.line)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(highlighted ? .white.opacity(0.8) : .secondary)
                .frame(minWidth: 36, alignment: .trailing)
            Text(marked(match.text, highlighted: highlighted))
                .font(.system(.callout, design: .monospaced))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .foregroundStyle(highlighted ? .white : .primary)
        .background(highlighted ? StudioColor.accent : .clear, in: RoundedRectangle(cornerRadius: 6))
        .padding(.leading, isMulti ? 24 : 8)
        .padding(.trailing, 8)
    }

    /// The line with what was found in it marked.
    private func marked(_ text: String, highlighted: Bool) -> AttributedString {
        let text = TextSearch.excerpt(of: query, in: text, options: options)
        var result = AttributedString(text)
        for range in TextSearch.ranges(of: query, in: text, options: options) {
            guard let lower = AttributedString.Index(range.lowerBound, within: result),
                  let upper = AttributedString.Index(range.upperBound, within: result) else { continue }
            result[lower..<upper].backgroundColor = highlighted ? Color.white.opacity(0.3) : StudioColor.accent.opacity(0.28)
            result[lower..<upper].font = .system(.callout, design: .monospaced).bold()
        }
        return result
    }

    private func move(_ step: Int) {
        guard !found.isEmpty else { return }
        highlighted = (highlighted + step + found.count) % found.count
    }

    private func run() {
        guard found.indices.contains(highlighted) else { return }
        let match = found[highlighted]
        close()
        open(match)
    }
}
