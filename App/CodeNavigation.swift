import CodeEditing
import StudioArt
import SwiftUI

/// What the Navigate menu asks of the file in front: its language server's answers, and the places jumped from.
struct CodeNavigation {
    var assist: (() -> Void)?
    var zen, focusCode, presentCode, panelProfiles: (() -> Void)?
    var refactor, extractVariable, extractMethod, extractConstant, inlineVariable, imports: (() -> Void)?
    var everywhere, recentFiles, recentPlaces, switchTabs, reopen, bookmark, bookmarks, nextIssue, prevIssue, quickDoc, parameters, peek: (() -> Void)?
    var declaration: (() -> Void)?
    var definition: (() -> Void)?
    var implementations: (() -> Void)?
    var usages: (() -> Void)?
    var fileSymbols: (() -> Void)?
    var workspaceSymbols: (() -> Void)?
    var goToLine: (() -> Void)?
    var back: (() -> Void)?
    var forward: (() -> Void)?
}

extension FocusedValues {
    @Entry var codeNavigation: CodeNavigation?
}

/// The menu and Settings use the same shortcut profile.
struct NavigateCommands: Commands {
    @FocusedValue(\.codeNavigation) private var navigation
    @AppStorage(EditorKeymap.storageKey) private var keymap = EditorKeymap()

    var body: some Commands {
        CommandMenu("Navigate") {
            Button("Go to Definition") { navigation?.definition?() }
                .keyboardShortcut(keymap.shortcut(.definition))
                .disabled(navigation?.definition == nil)
            Button("Go to Declaration") { navigation?.declaration?() }
                .disabled(navigation?.declaration == nil)
            Button("Go to Implementations") { navigation?.implementations?() }
                .keyboardShortcut(keymap.shortcut(.implementations))
                .disabled(navigation?.implementations == nil)
            Button("Find Usages") { navigation?.usages?() }
                .keyboardShortcut(keymap.shortcut(.usages))
                .disabled(navigation?.usages == nil)
            Divider()
            Button("Go to Symbol in File…") { navigation?.fileSymbols?() }
                .keyboardShortcut(keymap.shortcut(.fileSymbols))
                .disabled(navigation?.fileSymbols == nil)
            Button("Go to Symbol in Project…") { navigation?.workspaceSymbols?() }
                .keyboardShortcut(keymap.shortcut(.workspaceSymbols))
                .disabled(navigation?.workspaceSymbols == nil)
            Button("Go to Line…") { navigation?.goToLine?() }
                .keyboardShortcut(keymap.shortcut(.goToLine))
                .disabled(navigation?.goToLine == nil)
            Divider()
            Button("Go Back") { navigation?.back?() }
                .keyboardShortcut(keymap.shortcut(.back))
                .disabled(navigation?.back == nil)
            Button("Go Forward") { navigation?.forward?() }
                .keyboardShortcut(keymap.shortcut(.forward))
                .disabled(navigation?.forward == nil)
        }
        CommandMenu("Editor") {
            Button("Edit with AI…") { navigation?.assist?() }
                .keyboardShortcut(keymap.shortcut(.assist))
                .disabled(navigation?.assist == nil)
            Divider()
            Button("Zen Mode") { navigation?.zen?() }
                .keyboardShortcut(keymap.shortcut(.zen))
                .disabled(navigation?.zen == nil)
            Button("Distraction Free Mode") { navigation?.focusCode?() }
                .keyboardShortcut(keymap.shortcut(.focusCode))
                .disabled(navigation?.focusCode == nil)
            Button("Presentation Mode") { navigation?.presentCode?() }
                .keyboardShortcut(keymap.shortcut(.presentCode))
                .disabled(navigation?.presentCode == nil)
            Button("Panel Layouts…") { navigation?.panelProfiles?() }
                .keyboardShortcut(keymap.shortcut(.panelProfiles))
                .disabled(navigation?.panelProfiles == nil)
            Divider()
            Button("Refactor…") { navigation?.refactor?() }
                .keyboardShortcut(keymap.shortcut(.refactor))
                .disabled(navigation?.refactor == nil)
            Button("Extract Variable") { navigation?.extractVariable?() }
                .keyboardShortcut(keymap.shortcut(.extractVariable))
                .disabled(navigation?.extractVariable == nil)
            Button("Extract Method") { navigation?.extractMethod?() }
                .keyboardShortcut(keymap.shortcut(.extractMethod))
                .disabled(navigation?.extractMethod == nil)
            Button("Extract Constant") { navigation?.extractConstant?() }
                .keyboardShortcut(keymap.shortcut(.extractConstant))
                .disabled(navigation?.extractConstant == nil)
            Button("Inline Variable") { navigation?.inlineVariable?() }
                .keyboardShortcut(keymap.shortcut(.inlineVariable))
                .disabled(navigation?.inlineVariable == nil)
            Button("Optimize Imports") { navigation?.imports?() }
                .keyboardShortcut(keymap.shortcut(.imports))
                .disabled(navigation?.imports == nil)
        }
        CommandMenu("Quick Access") {
            Button("Search Everywhere") { navigation?.everywhere?() }
                .keyboardShortcut(keymap.shortcut(.everywhere))
                .disabled(navigation?.everywhere == nil)
            Button("Recent Files") { navigation?.recentFiles?() }
                .keyboardShortcut(keymap.shortcut(.recentFiles))
                .disabled(navigation?.recentFiles == nil)
            Button("Recent Locations") { navigation?.recentPlaces?() }
                .keyboardShortcut(keymap.shortcut(.recentPlaces))
                .disabled(navigation?.recentPlaces == nil)
            Button("Switch Tabs") { navigation?.switchTabs?() }
                .keyboardShortcut(keymap.shortcut(.switchTabs))
                .disabled(navigation?.switchTabs == nil)
            Button("Reopen Closed Tab") { navigation?.reopen?() }
                .keyboardShortcut(keymap.shortcut(.reopen))
                .disabled(navigation?.reopen == nil)
            Button("Toggle Bookmark") { navigation?.bookmark?() }
                .keyboardShortcut(keymap.shortcut(.bookmark))
                .disabled(navigation?.bookmark == nil)
            Button("Bookmarks") { navigation?.bookmarks?() }
                .keyboardShortcut(keymap.shortcut(.bookmarks))
                .disabled(navigation?.bookmarks == nil)
            Button("Next Problem") { navigation?.nextIssue?() }
                .keyboardShortcut(keymap.shortcut(.nextIssue))
                .disabled(navigation?.nextIssue == nil)
            Button("Previous Problem") { navigation?.prevIssue?() }
                .keyboardShortcut(keymap.shortcut(.prevIssue))
                .disabled(navigation?.prevIssue == nil)
            Button("Quick Documentation") { navigation?.quickDoc?() }
                .keyboardShortcut(keymap.shortcut(.quickDoc))
                .disabled(navigation?.quickDoc == nil)
            Button("Parameter Info") { navigation?.parameters?() }
                .keyboardShortcut(keymap.shortcut(.parameters))
                .disabled(navigation?.parameters == nil)
            Button("Quick Definition") { navigation?.peek?() }
                .keyboardShortcut(keymap.shortcut(.peek))
                .disabled(navigation?.peek == nil)
        }
    }
}

/// A path as shown in the lists: from its repository's folder, else from home.
private func shownPath(_ path: String, roots: [String]) -> (name: String, folder: String) {
    let name = (path as NSString).lastPathComponent
    var folder = (path as NSString).deletingLastPathComponent
    if let root = roots.filter({ folder == $0 || folder.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }).max(by: { $0.count < $1.count }) {
        let repository = (root as NSString).lastPathComponent
        let inside = String(folder.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        folder = roots.count > 1 ? (inside.isEmpty ? repository : repository + "/" + inside) : inside
    } else {
        folder = (folder as NSString).abbreviatingWithTildeInPath
    }
    return (name, folder)
}

/// ⇧F12 and ⌘F12: the places a language server found, by file, each line with the symbol marked. Arrows move,
/// Return opens, Escape closes; typing filters by file or text.
struct CodeUsagesSheet: View {
    let title: String
    let roots: [String]
    let load: () async throws -> [CodeUsage]
    /// The one place found opens at once, as for implementations.
    var opensSingle = false
    let open: (EditorLocation) -> Void
    let close: () -> Void

    @State private var found: [CodeUsage] = []
    @State private var loading = true
    @State private var problem: String?
    @State private var filter = ""
    @State private var highlighted = 0
    @FocusState private var focused: Bool

    private var shown: [CodeUsage] {
        let query = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return found }
        return found.filter { $0.location.path.lowercased().contains(query) || $0.text.lowercased().contains(query) }
    }

    private var groups: [(path: String, items: [(index: Int, usage: CodeUsage)])] {
        var result: [(path: String, items: [(index: Int, usage: CodeUsage)])] = []
        for (index, usage) in shown.enumerated() {
            if result.last?.path == usage.location.path {
                result[result.count - 1].items.append((index, usage))
            } else {
                result.append((usage.location.path, [(index, usage)]))
            }
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(.secondary)
                Text(verbatim: title).font(.title3).lineLimit(1)
                if !loading, problem == nil, !found.isEmpty {
                    Text("\(found.count) in \(Set(found.map(\.location.path)).count) files")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if loading { ProgressView().controlSize(.small) }
                TextField("Filter", text: $filter, prompt: Text("File or text"))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
                    .focused($focused)
                    .onSubmit(run)
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.escape) { close(); return .handled }
                    .onChange(of: filter) { highlighted = 0 }
            }
            .padding(14)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(groups, id: \.path) { group in
                            let place = shownPath(group.path, roots: roots)
                            HStack(spacing: 6) {
                                FileIcon(fileName: place.name)
                                Text(verbatim: place.name).fontWeight(.semibold)
                                Text(verbatim: place.folder).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                                Text(verbatim: "\(group.items.count)").font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.top, 8)
                            .padding(.bottom, 2)
                            ForEach(group.items, id: \.usage.id) { item in
                                row(item.usage, highlighted: item.index == highlighted)
                                    .contentShape(Rectangle())
                                    .onTapGesture(count: 2) { highlighted = item.index; run() }
                                    .onTapGesture { highlighted = item.index }
                                    .id(item.index)
                            }
                        }
                    }
                    .padding(8)
                }
                .overlay {
                    if !loading, shown.isEmpty {
                        Text(problem ?? (found.isEmpty ? String(localized: "No usages found") : String(localized: "Nothing matches")))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding()
                    }
                }
                .onChange(of: highlighted) { proxy.scrollTo(highlighted) }
            }
            if shown.indices.contains(highlighted), !shown[highlighted].preview.isEmpty {
                Divider()
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: shown[highlighted].preview).font(.code()).textSelection(.enabled).padding(10)
                }.frame(maxWidth: .infinity, maxHeight: 140, alignment: .leading)
            }
        }
        .frame(width: 760, height: 480)
        .onAppear { focused = true }
        .task {
            do {
                found = try await load()
                if opensSingle, found.count == 1 {
                    close()
                    open(found[0].location)
                }
            } catch {
                problem = error.localizedDescription
            }
            loading = false
        }
    }

    private func row(_ usage: CodeUsage, highlighted: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: "\(usage.location.line + 1)")
                .font(.code(-2))
                .foregroundStyle(highlighted ? .white.opacity(0.8) : .secondary)
                .frame(width: 44, alignment: .trailing)
            Text(marked(usage, highlighted: highlighted))
                .font(.code())
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .foregroundStyle(highlighted ? .white : .primary)
        .background(highlighted ? StudioColor.accent : .clear, in: RoundedRectangle(cornerRadius: 7))
    }

    /// The line without its indentation, the symbol in bold.
    private func marked(_ usage: CodeUsage, highlighted: Bool) -> AttributedString {
        let utf16 = Array(usage.text.utf16)
        let indent = utf16.prefix { $0 == 32 || $0 == 9 }.count
        let start = min(max(usage.location.character, indent), utf16.count)
        var end = min(start + usage.length, utf16.count)
        // A server that gives an empty range: the identifier there.
        if end == start {
            while end < utf16.count, let scalar = Unicode.Scalar(utf16[end]), scalar == "_" || scalar == "$" || CharacterSet.alphanumerics.contains(scalar) { end += 1 }
        }
        func piece(_ from: Int, _ to: Int) -> String { String(decoding: utf16[from..<max(from, to)], as: UTF16.self) }
        var before = AttributedString(piece(indent, start))
        var symbol = AttributedString(piece(start, end))
        symbol.inlinePresentationIntent = .stronglyEmphasized
        if !highlighted { symbol.backgroundColor = StudioColor.accent.opacity(0.18) }
        let after = AttributedString(piece(end, utf16.count))
        before.append(symbol)
        before.append(after)
        return before
    }

    private func move(_ step: Int) {
        let count = shown.count
        guard count > 0 else { return }
        highlighted = (highlighted + step + count) % count
    }

    private func run() {
        let list = shown
        guard list.indices.contains(highlighted) else { return }
        close()
        open(list[highlighted].location)
    }
}

/// ⌥⌘O and ⌘T: a symbol by a few letters of its name — the file's, filtered here, or the project's, asked of
/// the language server as typed.
struct SymbolsSheet: View {
    let title: LocalizedStringKey
    let roots: [String]
    /// The file's symbols, all at once; nil for the project's.
    let all: (() async -> [CodeSymbol])?
    /// The project's symbols matching a query.
    let search: ((String) async -> [CodeSymbol])?
    let open: (EditorLocation) -> Void
    let close: () -> Void

    @State private var query = ""
    @State private var loaded: [CodeSymbol] = []
    @State private var found: [CodeSymbol] = []
    @State private var loading = false
    @State private var highlighted = 0
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "curlybraces").foregroundStyle(.secondary)
                TextField(title, text: $query, prompt: Text(title))
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit(run)
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.escape) { close(); return .handled }
                if loading { ProgressView().controlSize(.small) }
            }
            .padding(14)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(found.enumerated()), id: \.element.id) { position, symbol in
                            row(symbol, highlighted: position == highlighted)
                                .contentShape(Rectangle())
                                .onTapGesture { highlighted = position; run() }
                                .id(position)
                        }
                    }
                    .padding(8)
                }
                .overlay {
                    if !loading, found.isEmpty {
                        Text(all == nil && query.trimmingCharacters(in: .whitespaces).isEmpty
                             ? String(localized: "Type a name: the language server looks across the project")
                             : String(localized: "Nothing matches"))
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
            // `-StudioSymbolQuery <text>` types it, for screenshots.
            if let text = UserDefaults.standard.string(forKey: "StudioSymbolQuery") { query = text }
            #endif
        }
        .task {
            guard let all else { return }
            loading = true
            loaded = await all()
            found = Self.filtered(loaded, by: query)
            loading = false
        }
        .task(id: query) {
            if all != nil {
                found = Self.filtered(loaded, by: query)
                highlighted = 0
                return
            }
            let text = query.trimmingCharacters(in: .whitespaces)
            guard let search, !text.isEmpty else { found = []; return }
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            loading = true
            let results = await search(text)
            guard !Task.isCancelled else { return }
            found = Self.filtered(results, by: text)
            highlighted = 0
            loading = false
        }
    }

    /// Names starting with the query first, then holding it, then whose word starts spell it (`gts` for
    /// getTaskStatus); the project's own before its dependencies', in the server's order otherwise. Compiler-mangled
    /// names and empty ones are left out.
    static func filtered(_ symbols: [CodeSymbol], by query: String) -> [CodeSymbol] {
        let wanted = query.trimmingCharacters(in: .whitespaces).lowercased()
        let named = symbols.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty && !$0.name.hasPrefix("$s") }
        guard !wanted.isEmpty else { return named }
        func initials(_ name: String) -> String {
            var result = ""
            var previous: Character = " "
            for character in name {
                if character.isLetter || character.isNumber,
                   result.isEmpty || !(previous.isLetter || previous.isNumber) || (character.isUppercase && !previous.isUppercase) {
                    result.append(character)
                }
                previous = character
            }
            return result.lowercased()
        }
        func rank(_ symbol: CodeSymbol) -> Int? {
            let name = symbol.name.lowercased()
            let tier: Int
            if name.hasPrefix(wanted) { tier = 0 }
            else if name.contains(wanted) { tier = 1 }
            else if initials(symbol.name).hasPrefix(wanted) { tier = 2 }
            else { return nil }
            let path = symbol.location.path
            let dependency = ["/.build/", "/checkouts/", "/SourcePackages/", "/DerivedData/", "/node_modules/", "/.pub-cache/"].contains { path.contains($0) }
            return tier + (dependency ? 3 : 0)
        }
        return named.enumerated()
            .compactMap { index, symbol in rank(symbol).map { (rank: $0, index: index, symbol: symbol) } }
            .sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
            .map(\.symbol)
    }

    private func row(_ symbol: CodeSymbol, highlighted: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol.systemImage)
                .foregroundStyle(highlighted ? .white : StudioColor.accent)
            Text(verbatim: symbol.name).lineLimit(1)
            if let container = symbol.container, !container.isEmpty {
                Text(verbatim: container)
                    .font(.caption)
                    .foregroundStyle(highlighted ? .white.opacity(0.8) : .secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if all == nil {
                let place = shownPath(symbol.location.path, roots: roots)
                Text(verbatim: "\(place.name):\(symbol.location.line + 1)")
                    .font(.caption)
                    .foregroundStyle(highlighted ? .white.opacity(0.8) : .secondary)
                    .lineLimit(1)
            } else {
                Text(verbatim: "\(symbol.location.line + 1)")
                    .font(.code(-2))
                    .foregroundStyle(highlighted ? .white.opacity(0.8) : .secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .foregroundStyle(highlighted ? .white : .primary)
        .background(highlighted ? StudioColor.accent : .clear, in: RoundedRectangle(cornerRadius: 7))
    }

    private func move(_ step: Int) {
        guard !found.isEmpty else { return }
        highlighted = (highlighted + step + found.count) % found.count
    }

    private func run() {
        guard found.indices.contains(highlighted) else { return }
        let symbol = found[highlighted]
        close()
        open(symbol.location)
    }
}
