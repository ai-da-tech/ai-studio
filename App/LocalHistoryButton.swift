import CodeEditing
import LanguageServers
import SwiftUI

struct RecoverHistory: View {
    let url: URL
    let files: OpenFiles
    @AppStorage(LocalHistory.preference) private var enabled = false
    @State private var versions: [LocalHistory.Version] = []
    @State private var error = ""
    var body: some View {
        Group {
            if !versions.isEmpty {
                Menu("Recover Deleted File") {
                    ForEach(versions) { version in
                        Button(version.label ?? version.date.formatted()) {
                            do {
                                try Data(version.text.utf8).write(to: url, options: .withoutOverwriting)
                                files.close(url)
                                files.open(url)
                            } catch { self.error = error.localizedDescription }
                        }
                    }
                }.fixedSize()
            }
            if !error.isEmpty { Text(verbatim: error).foregroundStyle(.red) }
        }.task(id: url) {
            error = ""
            versions = []
            if enabled && !FileManager.default.fileExists(atPath: url.path) {
                do {
                    let result = try await LocalHistory.shared.read(url)
                    guard !Task.isCancelled else { return }
                    versions = result.versions
                    error = result.hasDamage ? String(localized: "Some local snapshots are damaged.") : ""
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
        }
    }
}

struct LocalHistoryButton: View {
    let buffer: FileBuffer
    @AppStorage(LocalHistory.preference) private var enabled = false
    @State private var visible = false
    var body: some View {
        if enabled && buffer.supportsHistory {
            Button { visible = true } label: { Image(systemName: "clock.badge.checkmark") }
                .buttonStyle(.borderless).help("Local History").accessibilityLabel("Local History")
                .sheet(isPresented: $visible) { LocalHistoryView(buffer: buffer) }
        }
    }
}

private struct LocalHistoryView: View {
    let buffer: FileBuffer
    @Environment(\.dismiss) private var dismiss
    @State private var versions: [LocalHistory.Version] = []
    @State private var selected: UUID?
    @State private var label = ""
    @State private var error = ""
    @State private var confirm = false
    @State private var period = 0
    private var shown: [LocalHistory.Version] {
        versions.filter { period == 0 || $0.date.timeIntervalSinceNow > -Double(period) * 86400 }
    }
    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Local History").font(.headline)
                Text(verbatim: buffer.url.lastPathComponent).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $period) {
                    Text("24 hours").tag(1)
                    Text("7 days").tag(7)
                    Text("All versions").tag(0)
                }.fixedSize()
            }
            HStack {
                TextField("Snapshot label", text: $label)
                Button("Save Snapshot") { Task { await load(save: true) } }
            }
            HSplitView {
                List(shown, selection: $selected) { item in
                    VStack(alignment: .leading) {
                        if let label = item.label { Text(verbatim: label).bold() }
                        Text(item.date, format: .dateTime.month().day().hour().minute().second()).font(.caption)
                    }.tag(item.id)
                }.frame(width: 185)
                if let item = shown.first(where: { $0.id == selected }) {
                    VStack {
                        DiffLines(diff: WorkspaceChange.changes(buffer.text, item.text), colours: [:], wraps: true)
                        DisclosureGroup("Version text") {
                            ScrollView { Text(verbatim: item.text).font(.code()).textSelection(.enabled) }.frame(height: 150)
                        }
                        HStack {
                            Button("Restore in Editor") {
                                buffer.restoreVersion(item.text)
                                dismiss()
                            }
                            Menu("Restore Block") {
                                let source = buffer.text
                                let proposal = EditorProposal(original: source, proposed: item.text)
                                ForEach(proposal.blocks) { block in
                                    let line = block.range.lowerBound + 1
                                    let content = block.proposed.isEmpty ? block.original : block.proposed
                                    Button("\(line) · " + String(content.prefix(48))) {
                                        guard buffer.text.utf8.elementsEqual(source.utf8) else { return }
                                        buffer.restoreVersion(proposal.applying([block.id]))
                                        dismiss()
                                    }
                                }
                            }.fixedSize()
                        }.disabled(buffer.savingFile || item.text.utf8.elementsEqual(buffer.text.utf8))
                    }.padding(8)
                } else { Text("Select a version").frame(maxWidth: .infinity) }
            }
            if !error.isEmpty { Text(verbatim: error).foregroundStyle(.red) }
            HStack {
                Button("Clear File History…") { confirm = true }
                    .confirmationDialog("Delete all local snapshots of this file?", isPresented: $confirm) {
                        Button("Delete", role: .destructive) { Task { await load(clear: true) } }
                    }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding().frame(width: 780, height: 510).task { await load() }
    }
    private func load(save: Bool = false, clear: Bool = false) async {
        do {
            let history = LocalHistory.shared
            if clear { try await buffer.clearLocalHistory() }
            if save {
                try await history.record(buffer.url, text: buffer.text, label: label.isEmpty ? nil : label)
                label = ""
            }
            let result = try await history.read(buffer.url)
            versions = result.versions
            selected = shown.first?.id
            error = result.hasDamage ? String(localized: "Some local snapshots are damaged.") : ""
        } catch { self.error = error.localizedDescription }
    }
}
