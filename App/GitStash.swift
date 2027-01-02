import Environments
import StudioArt
import SwiftUI
import SourceControl

/// The Git tab's Stashes: the changes put aside, newest first, with what each holds and the way back.
struct GitStashView: View {
    let git: ProjectGit
    let search: String
    /// Asks for a branch name and makes it from the stash.
    let branch: (GitStash) -> Void
    /// Opens Stash Changes.
    let stashChanges: () -> Void
    @State private var chosen: GitStash.ID?
    @State private var dropping: GitStash?
    @State private var untracked: [String] = []

    private var shown: [GitStash] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? git.stashes : git.stashes.filter { $0.message.localizedCaseInsensitiveContains(query) }
    }

    private var stash: GitStash? { git.stashes.first { $0.id == chosen } }

    var body: some View {
        if git.stashes.isEmpty {
            ContentUnavailableView {
                Label("No Stashes", systemImage: "tray")
            } description: {
                Text("Stash Changes puts the working copy’s changes aside until you bring them back.")
            } actions: {
                Button("Stash Changes…", action: stashChanges)
            }
        } else {
            list
        }
    }

    private var list: some View {
        HSplitView {
            List(shown, selection: $chosen) { stash in
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: stash.message).lineLimit(2)
                    HStack(spacing: 6) {
                        Text(verbatim: stash.ref).font(.code(-2))
                        Text(stash.date, format: .relative(presentation: .named))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 3)
                .tag(stash.id)
                .contextMenu { menu(for: stash) }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .frame(minWidth: 280, idealWidth: 360, maxWidth: 520)
            Group {
                if let stash {
                    VStack(spacing: 0) {
                        FlowLayout(spacing: 6, centerVertically: true) {
                            Button("Apply") { apply(stash, pop: false) }
                                .help("Bring the changes back and keep the stash")
                            Button("Pop") { apply(stash, pop: true) }
                                .help("Bring the changes back and drop the stash")
                            Button("Branch…") { branch(stash) }
                                .help("A new branch at the commit the stash was made on, with its changes")
                            Button("Drop…", role: .destructive) { dropping = stash }
                        }
                        .controlSize(.small)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                        .studioGlassBar()
                        if !untracked.isEmpty {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: "plus.square.dashed").foregroundStyle(StudioColor.success)
                                Text("New files: \(untracked.joined(separator: ", "))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.bottom, 6)
                        }
                        Rectangle().fill(StudioColor.hairline).frame(height: 1)
                        CommitDetailsView(git: git, entry: stash.entry)
                    }
                    .task(id: stash.id) { untracked = await git.repository?.untrackedFiles(in: stash) ?? [] }
                } else {
                    Text(git.stashes.isEmpty ? "" : "Pick a stash to see what it holds.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 320, maxWidth: .infinity)
        }
        .onChange(of: git.stashes) { if stash == nil { chosen = git.stashes.first?.id } }
        .onAppear { if stash == nil { chosen = git.stashes.first?.id } }
        .confirmationDialog("Drop \(dropping?.ref ?? "")?", isPresented: Binding(get: { dropping != nil }, set: { if !$0 { dropping = nil } }), presenting: dropping) { stash in
            Button("Drop", role: .destructive) {
                git.perform(String(localized: "Dropping \(stash.ref)…")) { try await $0.dropStash(stash) }
            }
        } message: { _ in
            Text("Its changes are gone for good.")
        }
    }

    @ViewBuilder private func menu(for stash: GitStash) -> some View {
        Button("Apply") { apply(stash, pop: false) }
        Button("Pop") { apply(stash, pop: true) }
        Button("Branch…") { branch(stash) }
        Divider()
        Button("Drop…", role: .destructive) { dropping = stash }
    }

    private func apply(_ stash: GitStash, pop: Bool) {
        git.perform(pop ? String(localized: "Popping \(stash.ref)…") : String(localized: "Applying \(stash.ref)…")) {
            try await $0.applyStash(stash, pop: pop)
        }
    }
}

/// Stash Changes: a message and whether new files go too.
struct StashChangesSheet: View {
    let git: ProjectGit
    let done: () -> Void
    @State private var message = ""
    @State private var includeUntracked = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Stash Changes").font(.headline)
            Text("The working copy’s changes go aside and the files go back to the last commit; Apply or Pop brings them back.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Message", text: $message, prompt: Text("What the changes are"))
                .textFieldStyle(.roundedBorder)
            Toggle("New files too", isOn: $includeUntracked).toggleStyle(.checkbox)
            HStack {
                Spacer()
                Button("Cancel", action: done).buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Stash") {
                    let message = message, includeUntracked = includeUntracked
                    done()
                    git.perform(String(localized: "Stashing…")) { try await $0.stash(message: message, includeUntracked: includeUntracked) }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 440)
    }
}
