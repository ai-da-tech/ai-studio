import CodeEditing
import SwiftUI

extension EditorKeymap {
    func shortcut(_ action: EditorAction) -> KeyboardShortcut? {
        guard let binding = self[action], let key = binding.key.first else { return nil }
        var modifiers: EventModifiers = []
        if binding.flags.contains(.command) { modifiers.insert(.command) }
        if binding.flags.contains(.control) { modifiers.insert(.control) }
        if binding.flags.contains(.option) { modifiers.insert(.option) }
        if binding.flags.contains(.shift) { modifiers.insert(.shift) }
        return KeyboardShortcut(KeyEquivalent(key), modifiers: modifiers)
    }

    func help(_ action: EditorAction) -> Text {
        Text(verbatim: action.title + (self[action].map { " (\($0.display))" } ?? ""))
    }
}

extension EditorAction {
    var title: String {
        switch self {
        case .duplicate: String(localized: "Duplicate Line or Selection")
        case .assist: String(localized: "Edit with AI…")
        case .zen: String(localized: "Zen Mode")
        case .focusCode: String(localized: "Distraction Free Mode")
        case .presentCode: String(localized: "Presentation Mode")
        case .panelProfiles: String(localized: "Panel Layouts…")
        case .refactor: String(localized: "Refactor…")
        case .extractVariable: String(localized: "Extract Variable")
        case .extractMethod: String(localized: "Extract Method")
        case .extractConstant: String(localized: "Extract Constant")
        case .inlineVariable: String(localized: "Inline Variable")
        case .imports: String(localized: "Optimize Imports")
        case .everywhere: String(localized: "Search Everywhere")
        case .recentFiles: String(localized: "Recent Files")
        case .recentPlaces: String(localized: "Recent Locations")
        case .switchTabs: String(localized: "Switch Tabs")
        case .reopen: String(localized: "Reopen Closed Tab")
        case .bookmark: String(localized: "Toggle Bookmark")
        case .bookmarks: String(localized: "Bookmarks")
        case .nextIssue: String(localized: "Next Problem")
        case .prevIssue: String(localized: "Previous Problem")
        case .quickDoc: String(localized: "Quick Documentation")
        case .parameters: String(localized: "Parameter Info")
        case .peek: String(localized: "Quick Definition")
        case .expand: String(localized: "Expand Selection")
        case .shrink: String(localized: "Shrink Selection")
        case .nextMatch: String(localized: "Select Next Occurrence")
        case .allMatches: String(localized: "Select All Occurrences")
        case .join: String(localized: "Join Lines")
        case .blockComment: String(localized: "Toggle Block Comment")
        case .finish: String(localized: "Complete Statement")
        case .moveScopeUp: String(localized: "Move Function Up")
        case .moveScopeDown: String(localized: "Move Function Down")
        case .deleteWordEnd: String(localized: "Delete to Word End")
        case .smartPaste: String(localized: "Paste with Indentation")
        case .delete: String(localized: "Delete Lines")
        case .up: String(localized: "Move Lines Up")
        case .down: String(localized: "Move Lines Down")
        case .above: String(localized: "Insert Line Above")
        case .below: String(localized: "Insert Line Below")
        case .selectLine: String(localized: "Select Line")
        case .selectWord: String(localized: "Select Word")
        case .toggleCase: String(localized: "Toggle Case")
        case .definition: String(localized: "Go to Definition")
        case .implementations: String(localized: "Go to Implementations")
        case .usages: String(localized: "Find Usages")
        case .fileSymbols: String(localized: "Go to Symbol in File…")
        case .workspaceSymbols: String(localized: "Go to Symbol in Project…")
        case .goToLine: String(localized: "Go to Line…")
        case .back: String(localized: "Go Back")
        case .forward: String(localized: "Go Forward")
        case .format: String(localized: "Format the file")
        case .fixes: String(localized: "Fixes at the cursor")
        case .rename: String(localized: "Rename symbol")
        case .completions: String(localized: "Completions at the cursor")
        case .goToFile: String(localized: "Go to File…")
        case .findInFiles: String(localized: "Find in Files…")
        case .saveAll: String(localized: "Save All")
        }
    }
}

struct EditorKeymapSettings: View {
    @AppStorage(EditorKeymap.storageKey) private var map = EditorKeymap()
    @State private var showing = false
    @AppStorage("editor.previewTabs") private var preview = false
    @AppStorage("editor.restoreTabs") private var restore = true
    @AppStorage(LocalHistory.preference) private var history = false
    @AppStorage("editor.guides") private var guides = true
    @AppStorage("editor.rainbow") private var rainbow = false
    @AppStorage("editor.occurrences") private var occurrences = true
    @AppStorage("editor.sticky") private var sticky = false
    @AppStorage("editor.vision") private var vision = true
    @AppStorage("editor.inlay") private var inlay = false
    @AppStorage("editor.gitMarks") private var gitMarks = false
    @AppStorage("editor.inlineBlame") private var blame = false

    var body: some View {
        Section("Keyboard shortcuts") {
            Picker("Keymap", selection: $map.jetBrains) {
                Text(verbatim: "AI Studio").tag(false)
                Text(verbatim: "JetBrains (macOS)").tag(true)
            }
            Button("Customize Shortcuts…") { showing = true }
                .sheet(isPresented: $showing) { KeymapSheet(map: $map) }
        }
        Section("Editor Tabs") {
            Toggle("Preview files on single click", isOn: $preview)
            Toggle("Restore tabs and cursor positions", isOn: $restore)
            Toggle("Local History", isOn: $history)
            Text("Keep 30 unencrypted snapshots per local file up to 1 MB on this Mac, including unsaved edits.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section("Code Guides") {
            Toggle("Indent guides and active scope", isOn: $guides)
            Toggle("Highlight occurrences", isOn: $occurrences)
            Toggle("Color nested brackets", isOn: $rainbow)
            Toggle("Sticky scope headers", isOn: $sticky)
            Toggle("Show usage and implementation counts", isOn: $vision)
            Toggle("Language hints at line ends", isOn: $inlay)
            Toggle("Show changes against Git HEAD", isOn: $gitMarks)
            Toggle("Show Git author on the current line", isOn: $blame)
        }
    }
}

private struct KeymapSheet: View {
    @Binding var map: EditorKeymap
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var recording: EditorAction?
    @State private var monitor: Any?
    @State private var error = ""
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Keyboard shortcuts").font(.headline)
                Spacer()
                Text(verbatim: map.jetBrains ? "JetBrains (macOS)" : "AI Studio").foregroundStyle(.secondary)
            }
            TextField("Search actions", text: $search).textFieldStyle(.roundedBorder)
                .disabled(recording != nil)
            List(EditorAction.allCases.filter { action in
                search.isEmpty || action.title.localizedCaseInsensitiveContains(search)
                    || map[action]?.display.localizedCaseInsensitiveContains(search) == true
            }, id: \.self) { action in
                HStack {
                    Text(verbatim: action.title)
                    Spacer()
                    Button {
                        if recording == action { stop() } else { record(action) }
                    } label: {
                        Text(verbatim: recording == action ? String(localized: "Press shortcut…")
                             : map[action]?.display ?? String(localized: "Unassigned"))
                            .frame(minWidth: 120)
                    }
                    .accessibilityLabel(Text(verbatim: action.title))
                    Button {
                        stop()
                        map.assign(nil, to: action)
                    } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.borderless)
                    .help("Remove Shortcut")
                    .disabled(map[action] == nil)
                }.padding(.vertical, 3)
            }.listStyle(.bordered)
            if !error.isEmpty { Text(verbatim: error).foregroundStyle(.red) }
            HStack {
                Button("Reset Keymap…") { stop(); confirming = true }
                    .confirmationDialog("Reset all shortcuts in this profile?", isPresented: $confirming) {
                        Button("Reset", role: .destructive) { map.reset() }
                    }
                Spacer()
                if recording != nil { Button("Cancel") { stop() } }
                Button("Done") { stop(); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540, height: 510)
        .onDisappear { stop() }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = nil
        error = ""
    }

    private func record(_ action: EditorAction) {
        stop()
        recording = action
        let window = NSApp.keyWindow?.windowNumber
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.windowNumber == window else { return event }
            MainActor.assumeIsolated {
                if event.keyCode == 53 { stop(); return }
                let shortcut = EditorShortcut.eventKey(event)
                if let other = map.action(for: shortcut), other != action {
                    error = String(localized: "Already assigned to \(other.title)")
                } else if map.assign(shortcut, to: action) {
                    stop()
                } else {
                    error = String(localized: "Reserved or unsupported shortcut. Try another combination.")
                }
            }
            return nil
        }
    }
}
