import CodeEditing
import Environments
import Kube
import StudioArt
import SwiftUI

/// What Apply YAML starts from: a template's objects, or nothing to paste into.
struct KubeApplyDraft: Identifiable {
    let id = UUID()
    let text: String
}

/// Apply YAML to a cluster, as the kuberneties extension's Apply YAML to Cluster and New Resource From Template:
/// objects written or pasted, or a template's, as YAML. Review Changes applies them with dryRun, so the cluster
/// checks and defaults them and keeps nothing, and shows each as new or against what it is; Apply sends them
/// as `kubectl apply --server-side` does.
struct KubeApplySheet: View {
    let cluster: KubeCluster
    let draft: KubeApplyDraft
    let close: () -> Void
    /// Opens an applied object in its list.
    let open: (KubeLink) -> Void

    @State private var text: String
    /// Bumped when a template replaces the text: the editor takes its text when it is made.
    @State private var revision = 0
    @State private var review: [KubeApplied]?
    @State private var applied: [KubeApplied]?
    @State private var working = false
    @State private var problem: String?

    init(cluster: KubeCluster, draft: KubeApplyDraft, close: @escaping () -> Void, open: @escaping (KubeLink) -> Void) {
        self.cluster = cluster
        self.draft = draft
        self.close = close
        self.open = open
        _text = State(initialValue: draft.text)
    }

    /// Where objects without a namespace go: the namespace shown, else `default`.
    private var namespace: String { cluster.namespace.isEmpty ? "default" : cluster.namespace }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Group {
                if let applied {
                    done(applied)
                } else if let review {
                    reviewList(review)
                } else {
                    CodeEditorView(text: $text, url: URL(filePath: "/kubernetes/apply.yaml"))
                        .id(revision)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            footer
        }
        .frame(width: 820, height: 640)
        .onAppear {
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "StudioKubeApplyReview") { Task { await check() } }
            #endif
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "square.and.arrow.up.on.square").foregroundStyle(.secondary)
            Text("Apply YAML to \(cluster.context.name)").font(.headline)
            Spacer()
            if review == nil, applied == nil {
                Menu("Template") {
                    ForEach(KubeTemplate.all) { template in
                        Button {
                            text = template.text(namespace: cluster.namespace)
                            revision += 1
                            problem = nil
                        } label: {
                            Text(verbatim: template.title)
                            Text(verbatim: template.detail)
                        }
                    }
                }
                .fixedSize()
                .help("Start from a template; it replaces what is written")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let problem {
                Label { Text(verbatim: problem).textSelection(.enabled).lineLimit(3) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .foregroundStyle(StudioColor.failure)
            } else if applied != nil {
                Text("Applied.").foregroundStyle(.secondary)
            } else if review != nil {
                Text("Checked by the cluster, not applied yet").foregroundStyle(.secondary)
            } else {
                Text("Objects without a namespace go to \(namespace). Review Changes asks the cluster first.")
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            if working { ProgressView().controlSize(.small) }
            if applied != nil {
                Button("Done", action: close)
                    .buttonStyle(.glass)
                    .keyboardShortcut(.defaultAction)
            } else if review != nil {
                Button("Back to Editing") { review = nil }
                Button("Apply") { Task { await apply() } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.glassProminent)
                    .disabled(working)
            } else {
                Button("Cancel", action: close)
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Review Changes") { Task { await check() } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.glassProminent)
                    .disabled(working || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .controlSize(.small)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    /// Each object: new, changed with its diff, or unchanged.
    private func reviewList(_ objects: [KubeApplied]) -> some View {
        GeometryReader { geometry in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(objects) { object in
                        let lines = KubeYAML.diff(object.before ?? "", object.after)
                        HStack(spacing: 8) {
                            Text(verbatim: object.document.kind).font(.callout.weight(.semibold))
                            Text(verbatim: object.document.name)
                            if let namespace = object.namespace { Text(verbatim: namespace).foregroundStyle(.secondary) }
                            badge(object.before == nil ? "New" : lines.isEmpty ? "Unchanged" : "Changed",
                                  tint: object.before == nil ? StudioColor.success : lines.isEmpty ? .secondary : .orange)
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                        .padding(.bottom, 4)
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            DiffRow(line: DiffLine(kind: line.kind.diffKind, text: line.kind == .gap ? "⋯" : line.text,
                                                   oldNumber: line.old, newNumber: line.new), runs: nil)
                        }
                    }
                }
                .padding(.bottom, 8)
                .frame(minWidth: geometry.size.width, alignment: .leading)
            }
        }
    }

    private func done(_ objects: [KubeApplied]) -> some View {
        List(objects) { object in
            Button {
                close()
                open(KubeLink(kind: object.plural, name: object.document.name, namespace: object.namespace))
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.success)
                    Text(verbatim: object.document.kind).fontWeight(.semibold)
                    Text(verbatim: object.document.name)
                    if let namespace = object.namespace { Text(verbatim: namespace).foregroundStyle(.secondary) }
                    Spacer()
                    if cluster.kind(object.plural) != nil { Image(systemName: "arrow.right.circle").foregroundStyle(.secondary) }
                }
            }
            .buttonStyle(.plain)
            .disabled(cluster.kind(object.plural) == nil)
            .help("Open it in its list")
        }
    }

    private func badge(_ title: LocalizedStringKey, tint: Color) -> some View {
        Text(title)
            .font(.caption)
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.14)))
    }

    private func check() async {
        guard let client = cluster.client else { return }
        working = true
        defer { working = false }
        do {
            review = try await client.apply(try KubeManifest(text), namespace: namespace, dryRun: true)
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func apply() async {
        guard let client = cluster.client else { return }
        working = true
        defer { working = false }
        do {
            applied = try await client.apply(try KubeManifest(text), namespace: namespace, dryRun: false)
            review = nil
            problem = nil
        } catch {
            review = nil
            problem = error.localizedDescription
        }
    }
}
