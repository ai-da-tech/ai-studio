import AppKit
import CodeEditing
import Environments
import Kube
import StudioArt
import SwiftUI

/// An object's YAML, as `kubectl edit` shows it, and its edit: Review Changes sends the edit with dryRun, so the
/// cluster checks and defaults it and keeps nothing, and shows what the object would become against what it is;
/// Apply sends it for real. A Secret's values are dots until Edit; a read-only cluster shows the YAML alone.
struct KubeYAMLView: View {
    let kind: KubeKind
    let row: KubeRow
    let client: KubeClient
    let allowed: Bool
    let cluster: String
    let editProject: () -> Void
    /// Reads the list again once the cluster took the change.
    let changed: () async -> Void

    @State private var text = ""
    @State private var loading = true
    @State private var editing = false
    @State private var draft = ""
    /// What the edit makes, once the cluster checked it.
    @State private var review: [KubeYAML.Line]?
    @State private var working = false
    @State private var problem: String?
    @State private var note: String?

    private var isSecret: Bool { kind == .secrets }
    private var url: URL { URL(filePath: "/kubernetes/\(row.name).yaml") }

    var body: some View {
        VStack(spacing: 0) {
            bar
            if let problem {
                Label { Text(verbatim: problem).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .foregroundStyle(StudioColor.failure)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let review {
                KubeDiffList(lines: review)
            } else if editing {
                CodeEditorView(text: $draft, url: url)
            } else {
                CodeEditorView(text: .constant(isSecret ? KubeYAML.maskingSecretValues(text) : text), url: url, isEditable: false)
            }
        }
        .task(id: row.id) { await load() }
    }

    private var bar: some View {
        HStack(spacing: 8) {
            if let note {
                Text(verbatim: note).foregroundStyle(.secondary).lineLimit(1)
            } else if review != nil {
                Text("Checked by the cluster, not applied yet").foregroundStyle(.secondary).lineLimit(1)
            } else if editing {
                Text("Review Changes asks the cluster first").foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if working { ProgressView().controlSize(.small) }
            if review != nil {
                Button("Back to Editing") { review = nil }
                Button("Apply") { Task { await apply() } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(working)
            } else if editing {
                Button("Cancel") {
                    editing = false
                    problem = nil
                }
                .keyboardShortcut(.cancelAction)
                Button("Review Changes") { Task { await check() } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(working || draft == text)
            } else {
                Button {
                    Task { await load() }
                } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .help("Read again")
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(isSecret ? KubeYAML.maskingSecretValues(text) : text, forType: .string)
                } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless)
                .help(isSecret ? "Copy the YAML, the values left out" : "Copy the YAML")
                if allowed {
                    Button("Edit") {
                        draft = text
                        note = nil
                        problem = nil
                        editing = true
                    }
                    .help(isSecret ? "Edit the YAML; the Secret's values show, as base64" : "Edit the YAML")
                } else {
                    Menu("Edit") {
                        Section("\(cluster) is read only in this project") {
                            Button("Allow Changes in the Project’s Settings…", action: editProject)
                        }
                    }
                    .fixedSize()
                    .help("\(cluster) is read only in this project")
                }
            }
        }
        .controlSize(.small)
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .disabled(loading)
    }

    private func load() async {
        loading = text.isEmpty
        do {
            text = try await client.yaml(kind, name: row.name, namespace: row.namespace)
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
        loading = false
        #if DEBUG
        // `-StudioKubeYAMLEdit "old=>new"` makes that edit and asks the cluster to review it, for screenshots.
        if !editing, let edit = UserDefaults.standard.string(forKey: "StudioKubeYAMLEdit")?.components(separatedBy: "=>"), edit.count == 2, allowed {
            draft = text.replacingOccurrences(of: edit[0], with: edit[1])
            editing = true
            await check()
        }
        #endif
    }

    private func check() async {
        working = true
        defer { working = false }
        do {
            let after = try await client.replace(kind, name: row.name, namespace: row.namespace, yaml: draft, dryRun: true)
            problem = nil
            let lines = KubeYAML.diff(text, after)
            if lines.isEmpty {
                note = String(localized: "The cluster finds nothing to change.")
                editing = false
            } else {
                review = lines
            }
        } catch {
            problem = error.localizedDescription
        }
    }

    private func apply() async {
        working = true
        defer { working = false }
        do {
            text = try await client.replace(kind, name: row.name, namespace: row.namespace, yaml: draft, dryRun: false)
            problem = nil
            review = nil
            editing = false
            note = String(localized: "Applied.")
            await changed()
        } catch {
            review = nil
            problem = error.localizedDescription
        }
    }
}


/// A diff of two YAML texts, as Review Changes shows it: each line's stripe across the whole pane, however wide.
struct KubeDiffList: View {
    let lines: [KubeYAML.Line]

    var body: some View {
        GeometryReader { geometry in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        DiffRow(line: DiffLine(kind: line.kind.diffKind, text: line.kind == .gap ? "⋯" : line.text,
                                               oldNumber: line.old, newNumber: line.new), runs: nil)
                    }
                }
                .padding(.vertical, 6)
                .frame(minWidth: geometry.size.width, alignment: .leading)
            }
        }
    }
}

extension KubeYAML.Line.Kind {
    var diffKind: DiffLine.Kind {
        switch self {
        case .same: .context
        case .added: .added
        case .removed: .removed
        case .gap: .hunk
        }
    }
}
