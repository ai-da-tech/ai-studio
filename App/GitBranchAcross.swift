import Environments
import StudioArt
import SwiftUI
import SourceControl

/// One branch across the project's repositories, as JetBrains' synchronous branch control does: each repository
/// chosen switches to the branch by its name — its own, else the remote's — and, if asked, makes it where it is
/// missing. Each row says beforehand what will happen, and afterwards what did.
struct BranchAcrossSheet: View {
    let git: ProjectGit
    let done: () -> Void
    @State private var name = ""
    @State private var creating = false
    @State private var chosen = Set<String>()
    @State private var names: [String: (local: Set<String>, remote: Set<String>)] = [:]
    @State private var results: [String: Result<BranchSwitch, Error>] = [:]
    @State private var running: String?

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    /// Branch names found in more than one repository, the most widespread first.
    private var common: [String] {
        var counts: [String: Int] = [:]
        for (_, refs) in names {
            let short = refs.local.union(refs.remote.compactMap { $0.split(separator: "/", maxSplits: 1).last.map(String.init) })
            for name in short where name != "HEAD" { counts[name, default: 0] += 1 }
        }
        return counts.filter { $0.value > 1 }.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(30).map(\.key)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Branch in Repositories").font(.headline)
            Text("Switch the chosen repositories to one branch by its name — the local branch, else the remote’s — and make it where it is missing.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("Branch name, such as feat/SHN-123", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: name) { results = [:] }
                if !common.isEmpty {
                    Menu("In Several") {
                        ForEach(common, id: \.self) { branch in Button(branch) { name = branch } }
                    }
                    .fixedSize()
                    .help("Branches more than one repository has")
                }
            }
            Toggle("Create it where it doesn’t exist, from the current branch", isOn: $creating)
            List {
                ForEach(git.roots, id: \.self) { root in row(root) }
            }
            .frame(minHeight: 260)
            HStack {
                Button("Choose All") { chosen = Set(git.roots) }
                Button("Choose None") { chosen = [] }
                Spacer()
                if let running {
                    ProgressView().controlSize(.small)
                    Text(verbatim: (running as NSString).lastPathComponent).font(.caption).foregroundStyle(.secondary)
                }
                Button(results.isEmpty ? "Cancel" : "Close", action: done).keyboardShortcut(.cancelAction)
                Button("Switch \(chosen.count) Repositories", action: run)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty || chosen.isEmpty || running != nil || trimmed.contains(" "))
            }
        }
        .padding(18)
        .frame(width: 640, height: 600)
        .task {
            chosen = Set(git.roots)
            #if DEBUG
            if let debugName = UserDefaults.standard.string(forKey: "StudioBranchAcross") { name = debugName }
            #endif
            await withTaskGroup(of: (String, (local: Set<String>, remote: Set<String>)?).self) { group in
                for root in git.roots {
                    guard let repository = git.repository(at: root) else { continue }
                    group.addTask { (root, try? await repository.branchNames()) }
                }
                for await (root, refs) in group { if let refs { names[root] = refs } }
            }
        }
    }

    private func row(_ root: String) -> some View {
        HStack(spacing: 8) {
            Toggle(isOn: Binding(get: { chosen.contains(root) }, set: { if $0 { chosen.insert(root) } else { chosen.remove(root) } })) {
                Text(verbatim: (root as NSString).lastPathComponent).fontWeight(.medium)
            }
            .disabled(running != nil)
            if let branch = git.summaries[root]?.branch {
                Label { Text(verbatim: branch) } icon: { Image(systemName: "arrow.triangle.branch") }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            outcome(root)
        }
    }

    /// What happened, once run; before, what will.
    @ViewBuilder private func outcome(_ root: String) -> some View {
        if let result = results[root] {
            switch result {
            case .success(.alreadyOn): tag("on it", StudioColor.success)
            case .success(.switched): tag("switched", StudioColor.success)
            case .success(.created): tag("created", StudioColor.success)
            case .success(.missing): tag("not there", .secondary)
            case .failure(let error): tag("failed", StudioColor.failure).help(Text(verbatim: error.localizedDescription))
            }
        } else if !trimmed.isEmpty, let refs = names[root] {
            if git.summaries[root]?.branch == trimmed {
                tag("on it", .secondary)
            } else if refs.local.contains(trimmed) {
                tag("has it", StudioColor.accent)
            } else if refs.remote.contains(where: { $0.split(separator: "/", maxSplits: 1).last.map(String.init) == trimmed }) {
                tag("on the remote", .purple)
            } else {
                tag(creating ? "will be made" : "not there", creating ? .orange : .secondary)
            }
        }
    }

    private func tag(_ text: LocalizedStringKey, _ color: Color) -> some View {
        Text(text)
            .font(.caption)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.15)))
            .foregroundStyle(color)
    }

    private func run() {
        let name = trimmed, creating = creating
        let roots = git.roots.filter(chosen.contains)
        results = [:]
        Task {
            for root in roots {
                guard let repository = git.repository(at: root) else { continue }
                running = root
                do {
                    results[root] = .success(try await repository.switchBranch(named: name, creating: creating))
                } catch {
                    results[root] = .failure(error)
                }
            }
            running = nil
            await git.reload()
        }
    }
}
