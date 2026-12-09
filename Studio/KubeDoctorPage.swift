import Kube
import Observation
import StudioArt
import SwiftUI

/// A cluster's last check-up, kept while the cluster is open.
@MainActor
@Observable
final class KubeDoctorState {
    var checks: [KubeDoctorCheck] = []
    var ran: Date?
    var running = false
    /// Checks whose findings are shown.
    var opened: Set<String> = []

    func run(_ client: KubeClient) async {
        running = true
        checks = await KubeDoctor.run(client)
        ran = .now
        running = false
        // What's wrong opens by itself.
        opened = Set(checks.filter { $0.status >= .warning && !$0.items.isEmpty }.map(\.id))
    }
}

/// The cluster's health as the kuberneties extension's Cluster Doctor shows it: each check by group, the worst
/// first within it, what it found, and the list to open for it. Everything is only read.
struct KubeDoctorPage: View {
    let cluster: KubeCluster
    @Bindable var state: KubeDoctorState
    let open: (KubeLink) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "stethoscope").foregroundStyle(.secondary)
                Text("Doctor").font(.headline)
                Text(verbatim: cluster.context.name).foregroundStyle(.tertiary)
                Spacer()
                if state.running {
                    ProgressView().controlSize(.small)
                    Text("Checking…").foregroundStyle(.secondary)
                } else if let ran = state.ran {
                    Text("Checked \(ran.formatted(.relative(presentation: .named)))").foregroundStyle(.secondary)
                }
                Button("Check Again") { Task { if let client = cluster.client { await state.run(client) } } }
                    .disabled(state.running || cluster.client == nil)
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if state.checks.isEmpty {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    summary
                    ForEach(KubeDoctorCheck.Group.allCases, id: \.self) { group in
                        let checks = state.checks.filter { $0.group == group }
                        if !checks.isEmpty {
                            Section(LocalizedStringKey(group.rawValue)) {
                                ForEach(checks) { row($0) }
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
        .task(id: cluster.client != nil) {
            guard state.checks.isEmpty, !state.running, let client = cluster.client else { return }
            await state.run(client)
        }
    }

    private var summary: some View {
        let counts = Dictionary(grouping: state.checks, by: \.status).mapValues(\.count)
        return HStack(spacing: 18) {
            tally(counts[.failure] ?? 0, "Problems", .failure)
            tally(counts[.warning] ?? 0, "Warnings", .warning)
            tally((counts[.ok] ?? 0) + (counts[.info] ?? 0), "Fine", .ok)
            Spacer()
        }
    }

    private func tally(_ count: Int, _ title: LocalizedStringKey, _ status: KubeDoctorCheck.Status) -> some View {
        HStack(spacing: 6) {
            icon(status)
            Text(verbatim: "\(count)").font(.title3.weight(.semibold)).monospacedDigit()
            Text(title).foregroundStyle(.secondary)
        }
    }

    private func icon(_ status: KubeDoctorCheck.Status) -> some View {
        let (symbol, color): (String, Color) = switch status {
        case .ok: ("checkmark.circle.fill", StudioColor.success)
        case .info: ("info.circle.fill", .secondary)
        case .warning: ("exclamationmark.triangle.fill", .orange)
        case .failure: ("xmark.octagon.fill", StudioColor.failure)
        }
        return Image(systemName: symbol).foregroundStyle(color)
    }

    private func row(_ check: KubeDoctorCheck) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                icon(check.status)
                VStack(alignment: .leading, spacing: 2) {
                    Text(LocalizedStringKey(check.title)).fontWeight(.medium)
                    Text(verbatim: check.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                Spacer()
                if !check.items.isEmpty {
                    Button(state.opened.contains(check.id) ? "Hide \(check.items.count)" : "Show \(check.items.count)") {
                        if state.opened.contains(check.id) { state.opened.remove(check.id) } else { state.opened.insert(check.id) }
                    }
                    .buttonStyle(.link)
                }
                if let kind = check.kind, check.status >= .warning {
                    Button("Open \(String(localized: String.LocalizationValue(cluster.kind(kind)?.title ?? kind)))") {
                        open(KubeLink(kind: kind, name: "", namespace: nil))
                    }
                    .controlSize(.small)
                }
            }
            if state.opened.contains(check.id) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(check.items.enumerated()), id: \.offset) { _, item in
                        Text(verbatim: item).font(.callout.monospaced()).textSelection(.enabled).lineLimit(2)
                    }
                }
                .padding(.leading, 24)
            }
        }
        .padding(.vertical, 2)
    }
}
