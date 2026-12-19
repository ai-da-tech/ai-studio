import CodeEditing
import SwiftUI
import UniformTypeIdentifiers

struct EditorSnippetsSection: View {
    @AppStorage(UserSnippet.storageKey, store: SnippetLibrary.store) private var data = Data()
    @State private var draft: UserSnippet?
    @State private var search = ""
    @State private var message: String?
    @State private var removing: UserSnippet?
    @State private var snippets: [UserSnippet] = []
    @State private var visibleCount = 40

    var body: some View {
        Section {
            if !snippets.isEmpty {
                TextField("Search snippets", text: $search)
            }
            let matches = snippets.filter { item in
                search.isEmpty || [item.trigger, item.title, item.extensions, item.project ?? "", item.body].contains { $0.localizedCaseInsensitiveContains(search) }
            }
            ForEach(matches.prefix(visibleCount)) { snippet in
                HStack {
                    Text(verbatim: snippet.trigger).font(.body.monospaced().bold())
                    if !snippet.title.isEmpty { Text(verbatim: snippet.title).lineLimit(1) }
                    if let key = snippet.hotkey { Text(verbatim: "⌃⌥" + String(key)).font(.caption) }
                    if let project = snippet.project {
                        Image(systemName: "folder").help(Text(verbatim: project))
                    }
                    Spacer()
                    Group {
                        if snippet.suffixes.isEmpty { Text("All file types") }
                        else { Text(verbatim: snippet.suffixes.sorted().joined(separator: ", ")) }
                    }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Button { draft = snippet } label: { Image(systemName: "pencil") }
                        .help("Edit Snippet").accessibilityLabel("Edit Snippet")
                    Button { removing = snippet } label: { Image(systemName: "trash") }
                        .help("Delete Snippet").accessibilityLabel("Delete Snippet")
                }
                .buttonStyle(.borderless)
            }
            if matches.count > visibleCount {
                Button("Show More") { visibleCount += 40 }
            }
            HStack {
                Button("New Snippet…", systemImage: "plus") { draft = UserSnippet() }
                Menu("Examples") {
                    ForEach(UserSnippet.examples) { item in
                        Button { draft = item } label: { Text(verbatim: item.trigger + " · " + item.extensions) }
                    }
                }.fixedSize()
                Spacer()
                Menu("VS Code") {
                    Button("Import…") { importFile() }
                    Button("Export All…") { exportFile() }.disabled(snippets.isEmpty)
                }.fixedSize()
            }
            if let message { Text(verbatim: message).font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("Code Snippets")
        } footer: {
            Text("Type a shortcut in the editor or press ⌥Space. Use Tab and ⇧Tab to move between fields.")
        }
        .task(id: data) {
            let snapshot = data
            let decoded = await Task.detached { UserSnippet.read(snapshot) }.value
            guard !Task.isCancelled else { return }
            snippets = decoded
        }
        .onChange(of: search) { visibleCount = 40 }
        .sheet(item: $draft) { SnippetEditor(snippet: $0) }
        .confirmationDialog("Delete this snippet?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { snippet in
            Button("Delete", role: .destructive) {
                if let updated = try? JSONEncoder().encode(UserSnippet.read(data).filter { $0.id != snippet.id }) { data = updated }
            }
        } message: { Text(verbatim: $0.trigger) }
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, UTType(filenameExtension: "code-snippets") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let language = url.pathExtension == "json" ? url.deletingPathExtension().lastPathComponent : nil
            let items = try UserSnippet.importVSCode(Data(contentsOf: url), language: language)
            var all = UserSnippet.read(data)
            let previous = all.count
            for item in items where item.validTrigger && !item.body.isEmpty && !all.contains(where: item.conflicts) {
                all.append(item)
            }
            data = try JSONEncoder().encode(all)
            let added = all.count - previous
            search = ""
            message = String(localized: "Imported: \(added). Skipped: \(items.count - added).")
        } catch { message = error.localizedDescription }
    }

    private func exportFile() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "editor.code-snippets"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try UserSnippet.exportVSCode(UserSnippet.read(data)).write(to: url, options: .atomic)
            message = nil
        } catch { message = error.localizedDescription }
    }
}

struct EditorSnippetMenu: View {
    let languages: ProjectLanguages
    let url: URL
    let buffer: FileBuffer
    private var project: String { languages.snippetProject(for: url) }
    private var language: EditorLanguage? { languages.editor(for: url, text: buffer.text) }
    @AppStorage(UserSnippet.storageKey, store: SnippetLibrary.store) private var data = Data()
    @State private var draft: UserSnippet?

    @State private var testDraft: TestDraft?
    @State private var searching = false
    @State private var query = ""
    @FocusState private var focused: Bool
    private var snippets: [UserSnippet] {
        UserSnippet.read(data).filter { ($0.project == nil || $0.project == project) && $0.matches(fileName: url.lastPathComponent) }
    }
    private func pick(_ snippet: UserSnippet) {
        searching = false
        language?.insertSnippet(snippet)
    }

    var body: some View {
        Menu {
            Button("New Snippet…") {
                draft = UserSnippet(extensions: url.pathExtension, body: UserSnippet.literal(language?.selectedText ?? ""))
            }
            Button("Generate Tests for Selection…") {
                testDraft = TestDraft(file: url.lastPathComponent, source: language?.selectedText.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            }
            Divider()
            Button("Search snippets") { query = ""; searching = true }
                .keyboardShortcut("j", modifiers: [.command, .shift])
            if !snippets.isEmpty {
                Divider()
                ForEach(snippets) { snippet in
                    Button { language?.insertSnippet(snippet) } label: {
                        Text(verbatim: snippet.title.isEmpty ? snippet.trigger : snippet.trigger + " — " + snippet.title)
                    }
                }
            }
        } label: { Image(systemName: "curlybraces.square") }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Insert a snippet or create one from selected code")
        .accessibilityLabel("Code Snippets")
        .sheet(item: $draft) { SnippetEditor(snippet: $0, project: project) }
        .sheet(item: $testDraft) { TestDraftSheet(draft: $0) }
        .popover(isPresented: $searching) {
            let results = snippets.filter { query.isEmpty || $0.trigger.localizedCaseInsensitiveContains(query) || $0.title.localizedCaseInsensitiveContains(query) }
            VStack(alignment: .leading) {
                TextField("Search snippets", text: $query).focused($focused)
                    .onSubmit { if let first = results.first { pick(first) } }
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(results) { item in
                            Button { pick(item) } label: {
                                HStack {
                                    Text(verbatim: item.trigger).monospaced().bold()
                                    Text(verbatim: item.title).lineLimit(1)
                                    Spacer()
                                }.padding(5).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }.padding(12).frame(width: 350, height: 245).onAppear { focused = true }
        }
    }
}

struct SnippetEditor: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(UserSnippet.storageKey, store: SnippetLibrary.store) private var data = Data()
    @State private var draft: UserSnippet
    @FocusState private var focusShortcut: Bool

    private let project: String?
    init(snippet: UserSnippet, project: String? = nil) {
        self.project = project ?? snippet.project
        _draft = State(initialValue: snippet)
    }

    private var issue: LocalizedStringKey? {
        if !draft.trigger.isEmpty && !draft.validTrigger { return "Use letters, numbers, _ or $. Start with a letter, _ or $." }
        if draft.suffixes.contains(where: { $0.isEmpty || $0.contains("/") || $0.contains(".") || $0.contains("*") }) {
            return "Enter extensions such as swift, js or ts. Leave empty for all files."
        }
        if UserSnippet.read(data).contains(where: draft.conflicts) { return "This shortcut or hotkey is already in use for one of these file types." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if UserSnippet.read(data).contains(where: { $0.id == draft.id }) {
                Text("Edit Snippet").font(.title2.bold())
            } else { Text("New Snippet").font(.title2.bold()) }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("Shortcut")
                    TextField("Shortcut", text: $draft.trigger, prompt: Text(verbatim: "log")).focused($focusShortcut)
                }
                GridRow {
                    Text("Description")
                    TextField("Description", text: $draft.title, prompt: Text("Optional"))
                }
                GridRow {
                    Text("File extensions")
                    TextField("File extensions", text: $draft.extensions, prompt: Text("All file types"))
                }
            }
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            Text("Separate extensions with commas. Leave empty for all files.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Picker("Hotkey", selection: $draft.hotkey) {
                    Text("None").tag(Int?.none)
                    ForEach(1...9, id: \.self) { n in
                        Text(verbatim: "⌃⌥" + String(n)).tag(Optional(n))
                    }
                }.fixedSize()
                Spacer()
                if let project {
                    Toggle("Only in this project", isOn: Binding(get: { draft.project != nil }, set: { draft.project = $0 ? project : nil }))
                        .help(Text(verbatim: project))
                }
            }
            Text("Snippet body").font(.headline)
            TextEditor(text: $draft.body)
                .font(.body.monospaced())
                .autocorrectionDisabled()
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 100)
                .background(.background, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                .accessibilityLabel("Snippet body")
            Text("Use ${1:name} for a field, $2 for the next field and $0 for the final cursor position.")
                .font(.caption).foregroundStyle(.secondary)
            Text(verbatim: "$TM_FILENAME  ·  $TM_SELECTED_TEXT  ·  $CURRENT_YEAR-$CURRENT_MONTH-$CURRENT_DATE")
                .font(.caption.monospaced()).foregroundStyle(.secondary)
            Text("Preview").font(.headline)
            ScrollView([.vertical, .horizontal]) {
                Text(verbatim: draft.expansion().text).font(.body.monospaced()).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, minHeight: 60, maxHeight: 104, alignment: .topLeading)
            Divider()
            HStack {
                if let issue { Text(issue).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Save") {
                    var items = UserSnippet.read(data)
                    if let i = items.firstIndex(where: { $0.id == draft.id }) { items[i] = draft }
                    else { items.append(draft) }
                    if let encoded = try? JSONEncoder().encode(items) { data = encoded; dismiss() }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(issue != nil || !draft.validTrigger || draft.body.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 540, idealWidth: 610, minHeight: 580, idealHeight: 630)
        .onAppear { focusShortcut = true }
    }
}

struct EditorCompletionSettings: View {
    @AppStorage(CompletionPreferences.delay) private var delay = 60
    @AppStorage(CompletionPreferences.limit) private var limit = 100
    @AppStorage(CompletionPreferences.words) private var words = true
    @AppStorage(CompletionPreferences.accept) private var accept = "both"

    var body: some View {
        Section("Code Completion") {
            Toggle("Suggest words from the current file", isOn: $words)
            Stepper("Delay in milliseconds: \(delay)", value: $delay, in: 0...500, step: 20)
            Stepper("Maximum suggestions: \(limit)", value: $limit, in: 5...200, step: 5)
            Picker("Accept suggestion with", selection: $accept) {
                Text("Enter or Tab").tag("both")
                Text("Enter").tag("enter")
                Text(verbatim: "Tab").tag("tab")
            }
        }
    }
}
