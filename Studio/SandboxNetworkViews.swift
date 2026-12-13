import Environments
import Observation
import Store
import StudioArt
import SwiftUI

extension Project {
    /// The sbx sandbox whose network the project's views show; nil unless it runs in one.
    var networkSandbox: String? {
        guard environment.kind == .sandbox else { return nil }
        #if DEBUG
        // `-StudioDemoSandbox <name>` points the demo at a real sandbox, to check these views.
        if let name = UserDefaults.standard.string(forKey: "StudioDemoSandbox") { return name }
        #endif
        return ProjectSandbox(project: self).name
    }
}

/// The project's sandbox's blocked requests waiting for an answer, looked at every few seconds while the
/// project is open, so an agent stuck on a closed host is seen at once.
@MainActor
@Observable
final class SandboxNetworkWatch {
    private(set) var approvals: [SandboxNetwork.Approval] = []
    private(set) var errorMessage: String?
    @ObservationIgnored var sandbox: String?

    static let interval: Duration = .seconds(6)

    func refresh() async {
        guard let sandbox else {
            approvals = []
            return
        }
        // A stopped daemon or sandbox has nothing waiting; it isn't an error worth showing here.
        approvals = (try? await SandboxNetwork.approvals(of: sandbox)) ?? []
    }

    /// Allows (a rule for this sandbox) or dismisses; the agent retries on its own or when asked.
    func answer(_ approval: SandboxNetwork.Approval, with option: String) async {
        do {
            try await SandboxNetwork.answer(approval, with: option)
            approvals.removeAll { $0.id == approval.id }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Over the project: the first blocked request, with Allow and Dismiss, and how many more wait.
struct SandboxApprovalBar: View {
    let watch: SandboxNetworkWatch
    let openNetwork: () -> Void

    var body: some View {
        if let approval = watch.approvals.first {
            HStack(spacing: 10) {
                Image(systemName: "network.badge.shield.half.filled")
                    .foregroundStyle(StudioColor.waiting)
                Text("The sandbox wants to reach \(Text(verbatim: approval.host).monospaced().fontWeight(.semibold))")
                    .lineLimit(1)
                if watch.approvals.count > 1 {
                    Button("and \(watch.approvals.count - 1) more", action: openNetwork)
                        .buttonStyle(.link)
                }
                if let error = watch.errorMessage {
                    Text(verbatim: error).font(.caption).foregroundStyle(StudioColor.failure).lineLimit(1)
                }
                Spacer(minLength: 8)
                Button("Network…", action: openNetwork)
                    .controlSize(.small)
                Button("Dismiss") { Task { await watch.answer(approval, with: "dismiss") } }
                    .controlSize(.small)
                Button("Allow") { Task { await watch.answer(approval, with: "allow") } }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(StudioColor.waiting.opacity(0.10))
            .overlay(alignment: .bottom) { Rectangle().fill(StudioColor.hairline).frame(height: 1) }
        }
    }
}

/// The sandbox's network: what waits for an answer, every host it reached or was refused, and its rules —
/// this sandbox's own to add and take away, and sbx's for every sandbox to read.
struct SandboxNetworkSheet: View {
    let sandbox: String
    let watch: SandboxNetworkWatch
    let finish: () -> Void

    private enum Page: Hashable { case requests, rules }
    @State private var page = Page.requests
    @State private var requests: [SandboxNetwork.Request] = []
    @State private var rules: [SandboxNetwork.Rule] = []
    @State private var blockedOnly = false
    @State private var newHost = ""
    @State private var newDecision = SandboxNetwork.Decision.allow
    @State private var error: String?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Sandbox Network", subtitle: "What \(sandbox) may reach, and what it tried")
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                if !watch.approvals.isEmpty { waiting }
                Picker("Show", selection: $page) {
                    Text("Requests").tag(Page.requests)
                    Text("Rules").tag(Page.rules)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                switch page {
                case .requests: requestList
                case .rules: ruleList
                }
                if let error {
                    Text(verbatim: error)
                        .font(.code(-2))
                        .foregroundStyle(StudioColor.failure)
                        .textSelection(.enabled)
                        .lineLimit(4)
                }
            }
            .padding(16)
            .frame(maxHeight: .infinity, alignment: .top)
            Divider()
            HStack {
                Text("Rules match the host a connection goes to. A rule added here applies to this sandbox only.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done", action: finish)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 720, height: 620)
        .task {
            // Live while open: sbx counts requests as they happen.
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    // MARK: Waiting

    private var waiting: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Waiting for you").font(.headline)
            ForEach(watch.approvals) { approval in
                HStack(spacing: 10) {
                    Image(systemName: "hand.raised.fill").foregroundStyle(StudioColor.waiting)
                    Text(verbatim: approval.host).font(.code())
                    if let created = approval.createdAt {
                        Text(created, style: .relative).font(.caption).foregroundStyle(.tertiary)
                    }
                    Spacer()
                    ForEach(approval.options.reversed(), id: \.id) { option in
                        Button(option.id == "allow" ? String(localized: "Allow") : option.id == "dismiss" ? String(localized: "Dismiss") : option.label) {
                            Task { await watch.answer(approval, with: option.id); await load() }
                        }
                        .controlSize(.small)
                        .buttonStyle(option.id == "allow" ? AnyButtonStyle(.borderedProminent) : AnyButtonStyle(.bordered))
                    }
                }
            }
        }
        .padding(12)
        .background(StudioColor.waiting.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: Requests

    private var requestList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle("Blocked only", isOn: $blockedOnly)
                    .toggleStyle(.checkbox)
                Spacer()
                let blocked = requests.filter { !$0.isAllowed }.count
                Text("\(requests.count - blocked) allowed · \(blocked) blocked")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            let shown = requests.filter { !blockedOnly || !$0.isAllowed }
            List {
                ForEach(shown) { request in
                    HStack(spacing: 10) {
                        Image(systemName: request.isAllowed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(request.isAllowed ? StudioColor.success : StudioColor.failure)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: request.host).font(.code())
                            if let reason = request.reason {
                                Text(verbatim: reason).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer()
                        Text(verbatim: "×\(request.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        if let last = request.lastSeen {
                            Text(last, style: .relative).font(.caption).foregroundStyle(.tertiary).frame(width: 90, alignment: .trailing)
                        }
                        if request.isAllowed {
                            Button("Block") { change(.deny, request.host) }.controlSize(.small)
                        } else {
                            Button("Allow") { change(.allow, request.host) }.controlSize(.small)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .listStyle(.bordered)
            .overlay {
                if loaded && shown.isEmpty {
                    Text(blockedOnly ? "Nothing was blocked." : "No requests yet.")
                        .foregroundStyle(.secondary)
                } else if !loaded && error != nil {
                    // The reason is under the list, as sbx gave it.
                    Text("Couldn’t read the sandbox’s requests.")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Rules

    private var ruleList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Picker("Decision", selection: $newDecision) {
                    Text("Allow").tag(SandboxNetwork.Decision.allow)
                    Text("Block").tag(SandboxNetwork.Decision.deny)
                }
                .labelsHidden()
                .fixedSize()
                TextField("Hosts", text: $newHost, prompt: Text(verbatim: "api.example.com, *.example.org:443, 10.0.0.0/8"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addRule)
                Button("Add", action: addRule)
                    .disabled(newHost.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            List {
                Section("This sandbox") {
                    let own = rules.filter(\.isSandboxOwn)
                    if own.isEmpty {
                        Text("No rules of its own: the rules for every sandbox decide.").foregroundStyle(.secondary)
                    }
                    ForEach(own) { rule in
                        RuleRow(rule: rule) {
                            Task {
                                do { try await SandboxNetwork.remove(rule, from: sandbox) } catch { self.error = error.localizedDescription }
                                await load()
                            }
                        }
                    }
                }
                Section("Every sandbox (sbx’s policy)") {
                    ForEach(rules.filter { !$0.isSandboxOwn }) { rule in
                        RuleRow(rule: rule, remove: nil)
                    }
                }
            }
            .listStyle(.bordered)
        }
    }

    private func addRule() {
        let hosts = newHost.split(separator: ",").map(String.init)
        Task {
            do {
                try await SandboxNetwork.add(newDecision, hosts, to: sandbox)
                newHost = ""
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
            await load()
        }
    }

    /// A rule for this sandbox from a request's row; a rule of the opposite decision for the same host goes first,
    /// as sbx refuses both at once.
    private func change(_ decision: SandboxNetwork.Decision, _ host: String) {
        Task {
            do {
                for rule in rules where rule.isSandboxOwn && rule.decision != decision && rule.resources.contains(where: { $0 == host || host.hasPrefix($0 + ":") }) {
                    try await SandboxNetwork.remove(rule, from: sandbox)
                }
                try await SandboxNetwork.add(decision, [host], to: sandbox)
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
            await load()
        }
    }

    private func load() async {
        do {
            async let requests = SandboxNetwork.requests(of: sandbox)
            async let rules = SandboxNetwork.rules(of: sandbox)
            (self.requests, self.rules) = try await (requests, rules)
            await watch.refresh()
            loaded = true
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct RuleRow: View {
    let rule: SandboxNetwork.Rule
    let remove: (() -> Void)?
    @State private var expanded = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(rule.decision == .allow ? "Allow" : "Block")
                .font(.caption.weight(.semibold))
                .foregroundStyle(rule.decision == .allow ? StudioColor.success : StudioColor.failure)
                .frame(width: 52, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                if rule.resources.count <= 3 || expanded {
                    Text(verbatim: rule.resources.joined(separator: ", "))
                        .font(.code())
                        .textSelection(.enabled)
                } else {
                    Button {
                        expanded = true
                    } label: {
                        HStack(spacing: 6) {
                            Text(verbatim: rule.resources.prefix(3).joined(separator: ", ") + " …").font(.code())
                            Text("\(rule.resources.count) hosts").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
                if !rule.isSandboxOwn || rule.createdVia == "approval" {
                    Text(verbatim: rule.isSandboxOwn ? String(localized: "From an approval") : rule.name)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            if let remove, rule.isEditable {
                Button(action: remove) { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .help("Remove this rule")
                    .accessibilityLabel("Remove this rule")
            }
        }
    }
}

/// A button style chosen at run time.
struct AnyButtonStyle: PrimitiveButtonStyle {
    private let make: (Configuration) -> AnyView

    init<S: PrimitiveButtonStyle>(_ style: S) {
        make = { AnyView(style.makeBody(configuration: $0)) }
    }

    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

/// A sandbox's network at a glance, in the Sandboxes page's details: how many requests went through and how many
/// were blocked, the latest blocked hosts with Allow, the latest allowed ones, and the whole traffic and rules a
/// click away. Kept current while shown.
struct SandboxNetworkSummary: View {
    let sandbox: String
    let openAll: () -> Void
    @State private var requests: [SandboxNetwork.Request] = []
    @State private var error: String?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Network", systemImage: "network").font(.headline)
                Spacer()
                if loaded {
                    let blocked = requests.filter { !$0.isAllowed }.count
                    Text("\(requests.count - blocked) allowed · \(blocked) blocked")
                        .font(.caption)
                        .foregroundStyle(blocked > 0 ? StudioColor.failure : .secondary)
                }
            }
            if !loaded {
                ProgressView().controlSize(.small)
            } else if requests.isEmpty {
                Text("No requests yet.").font(.caption).foregroundStyle(.secondary)
            } else {
                hosts(requests.filter { !$0.isAllowed }, allowed: false)
                hosts(requests.filter(\.isAllowed), allowed: true)
            }
            if let error {
                Text(verbatim: error).font(.code(-2)).foregroundStyle(StudioColor.failure).lineLimit(3)
            }
            Button("All Traffic and Rules…", systemImage: "list.bullet.rectangle", action: openAll)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(14)
        .task(id: sandbox) {
            loaded = false
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    /// The five latest hosts of one kind, each once: sbx may log a host under more than one rule.
    @ViewBuilder private func hosts(_ list: [SandboxNetwork.Request], allowed: Bool) -> some View {
        let merged = Dictionary(grouping: list, by: \.host).map { host, entries in
            SandboxNetwork.Request(host: host, isAllowed: allowed, count: entries.reduce(0) { $0 + $1.count },
                                   firstSeen: entries.compactMap(\.firstSeen).min(), lastSeen: entries.compactMap(\.lastSeen).max(),
                                   reason: entries.compactMap(\.reason).first)
        }
        let latest = merged.sorted { ($0.lastSeen ?? .distantPast) > ($1.lastSeen ?? .distantPast) }.prefix(5)
        if !latest.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(allowed ? LocalizedStringKey("Latest allowed") : LocalizedStringKey("Latest blocked"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                ForEach(Array(latest)) { request in
                    HStack(spacing: 6) {
                        Image(systemName: allowed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(allowed ? StudioColor.success : StudioColor.failure)
                            .font(.caption)
                        Text(verbatim: request.host)
                            .font(.code(-2))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(Text(verbatim: request.reason ?? request.host))
                        Spacer(minLength: 4)
                        Text(verbatim: "×\(request.count)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        if !allowed {
                            Button("Allow") { allow(request.host) }
                                .buttonStyle(.borderless)
                                .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private func allow(_ host: String) {
        Task {
            do {
                try await SandboxNetwork.add(.allow, [host], to: sandbox)
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
            await load()
        }
    }

    private func load() async {
        do {
            requests = try await SandboxNetwork.requests(of: sandbox)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        loaded = true
    }
}
