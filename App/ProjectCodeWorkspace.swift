import CodeEditing
import SourceControl
import StudioArt
import SwiftUI

extension ProjectView {
    var codeVisible: Bool { !mode.isResource && (layout != .modes || mode == .editor) }

    var usesChangesNavigator: Bool {
        codeLayout == .compact && changesNavigator && hasGit && (shownTab != .git || workspace.git.part == .changes)
    }

    var gitWorkspace: GitPanel {
        GitPanel(git: workspace.git, changes: workspace.changes, draft: workspace.gitDraft,
                 externalChanges: usesChangesNavigator && showsSidePanel, askAgents: newTaskFromGit, openFile: show) {
            AnyView(diffPage($0))
        }
    }

    @ViewBuilder var navigatorContent: some View {
        if usesChangesNavigator {
            VStack(spacing: 0) {
                HStack {
                    Label("Changes", systemImage: "arrow.triangle.branch")
                    Text(verbatim: String(changedFiles)).foregroundStyle(.secondary)
                    Spacer()
                    Button { showGit(.history) } label: { Image(systemName: "clock") }
                        .help("History").accessibilityLabel("History")
                }
                .buttonStyle(.borderless)
                .font(.callout.weight(.medium))
                .padding(.horizontal, 12).frame(height: 32)
                .studioGlassBar()
                Divider()
                gitWorkspace.changeList
            }
        } else {
            filesPanel
        }
    }

    var codeWorkspace: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if codeVisible && codeLayout != .studio {
                    toolRail
                    Divider()
                }
                RememberedVSplit(storageKey: "CodeGitDock", minTop: 140, minBottom: 250, defaultFraction: 0.46) {
                    layoutBody
                } bottom: {
                    if codeVisible && shownTab != .git && hasGit && gitDockOpen {
                        gitWorkspace
                    }
                }
            }
            if codeVisible {
                Divider()
                codeStatusBar
            }
        }
        .onChange(of: codeLayout) { old, new in
            let wasGit = gitDockOpen || activeTab == .git
            gitDockOpen = false
            changesNavigator = false
            if wasGit && hasGit {
                if new == .ide {
                    activeTab = fileToShow.map(Tab.file) ?? .tasks
                    if codeVisible { workspace.runs.showsPanel = false }
                    gitDockOpen = true
                } else {
                    workspace.git.showsPage = true
                    activeTab = .git
                    changesNavigator = new == .compact && workspace.git.part == .changes
                }
            }
        }
        .onChange(of: workspace.git.part) {
            if codeLayout == .compact && shownTab == .git && workspace.git.part == .changes {
                changesNavigator = true
                showsPanel = true
            }
        }
        .onChange(of: workspace.runs.showsPanel) {
            if workspace.runs.showsPanel { gitDockOpen = false }
        }
        .onChange(of: hasGit) {
            if !hasGit { gitDockOpen = false; changesNavigator = false }
        }
    }

    func returnToCode() {
        if let fileToShow { activeTab = .file(fileToShow) }
        else {
            workspace.git.showsPage = false
            activeTab = .tasks
        }
    }

    var studioBar: some View {
        HStack(spacing: 8) {
            if hasGit {
                Picker("Code and Git", selection: Binding(get: { shownTab == .git }, set: { git in
                    if git { showGit() } else { returnToCode() }
                })) {
                    Text("Code").tag(false)
                    Text(changedFiles > 0 ? "Git · \(changedFiles)" : "Git").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                if shownTab != .git {
                    Button { showGit(.history) } label: { Label("History", systemImage: "clock") }
                }
            }
            Spacer()
            Button { showsGoToFile = true } label: { Label("Go to File", systemImage: "doc.text.magnifyingglass") }
            Button { showsFindInFiles = true } label: { Label("Find in Files", systemImage: "magnifyingglass") }
        }
        .buttonStyle(.borderless).controlSize(.small)
        .padding(.horizontal, 10).frame(height: 32)
        .studioGlassBar()
    }

    private func tool(_ title: LocalizedStringKey, _ symbol: String, selected: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                .frame(width: 32, height: 32)
                .foregroundStyle(selected ? StudioColor.accent : Color.secondary)
                .background(selected ? StudioColor.accent.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(Text(title)).accessibilityLabel(Text(title))
    }

    private var toolRail: some View {
        VStack(spacing: 5) {
            tool("Files", "folder", selected: showsSidePanel && !usesChangesNavigator) {
                if shownTab == .git {
                    returnToCode()
                    showsPanel = true
                } else {
                    showsPanel = changesNavigator || !showsPanel
                }
                changesNavigator = false
            }
            tool("Find in Files", "magnifyingglass") { showsFindInFiles = true }
            if hasGit {
                tool("Changes", "arrow.triangle.branch", selected: usesChangesNavigator && showsPanel || gitDockOpen && workspace.git.part == .changes) {
                    if codeLayout == .compact {
                        let fromGit = shownTab == .git
                        if fromGit { returnToCode() }
                        changesNavigator = fromGit || !changesNavigator || !showsPanel
                        showsPanel = true
                    } else {
                        toggleDock(.changes)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if changedFiles > 0 {
                        Text(verbatim: String(changedFiles)).font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 4).frame(minWidth: 14, minHeight: 14)
                            .background(StudioColor.accent, in: Capsule()).allowsHitTesting(false)
                    }
                }
                tool("History", "clock", selected: (gitDockOpen || shownTab == .git) && workspace.git.part == .history) {
                    if codeLayout == .ide { toggleDock(.history) } else { showGit(.history) }
                }
            }
            Divider().frame(width: 24)
            tool("Run", "play", selected: workspace.runs.showsPanel && workspace.runs.panelTab == .run) { toggleRunPanel(.run) }
            tool("Debug", "ladybug", selected: workspace.runs.showsPanel && workspace.runs.panelTab == .debug) { toggleRunPanel(.debug) }
            Spacer()
            tool("Terminal", "terminal", selected: workspace.runs.showsPanel && workspace.runs.panelTab == .terminal) { toggleRunPanel(.terminal) }
        }
        .frame(width: 42).padding(.vertical, 7)
        .background(.quaternary.opacity(0.18))
    }

    private func toggleRunPanel(_ tab: ProjectRuns.PanelTab) {
        let runs = workspace.runs
        if runs.showsPanel && runs.panelTab == tab { runs.showsPanel = false }
        else if tab == .terminal { runs.showTerminal() }
        else { runs.panelTab = tab; runs.showsPanel = true }
    }

    private func toggleDock(_ part: ProjectGit.Part) {
        if gitDockOpen && workspace.git.part == part { gitDockOpen = false }
        else { showGit(part) }
    }

    private var codeStatusBar: some View {
        HStack(spacing: 12) {
            if hasGit {
                Button { showGit(.changes) } label: {
                    Label(changedFiles == 0 ? "No changes" : "Changed files: \(changedFiles)", systemImage: "arrow.triangle.branch")
                }
                if let root = workspace.git.root, let summary = workspace.git.summaries[root], summary.hasUpstream {
                    Button { showGit(.history) } label: {
                        Text(verbatim: "↑\(summary.ahead)  ↓\(summary.behind)")
                    }.help("History")
                }
            }
            ProblemSummary(languages: workspace.languages)
            #if !EDITOR_ONLY
            AgentEditorActivity(workspace: workspace, roots: fileRoots)
            #endif
            Spacer(minLength: 4)
            if codeLayout == .studio {
                Button { toggleRunPanel(.terminal) } label: { Label("Terminal", systemImage: "terminal") }
            }
            if hasGit && !gitDockOpen && codeLayout != .ide {
                Button {
                    if shownTab == .git { returnToCode() }
                    workspace.runs.showsPanel = false
                    gitDockOpen = true
                } label: { Label("Show Git below editor", systemImage: "rectangle.bottomthird.inset.filled") }
            }
            if gitDockOpen {
                Button { gitDockOpen = false } label: { Label("Hide Git panel", systemImage: "xmark") }
            }
        }
        .buttonStyle(.borderless).font(.caption).monospacedDigit().lineLimit(1)
        .padding(.horizontal, 12).frame(height: 25)
    }
}

private struct ProblemSummary: View {
    let languages: ProjectLanguages
    @State private var visible = false

    var body: some View {
        let items = languages.problems.values.joined()
        let errors = items.count { $0.severity == .error }
        let warnings = items.count { $0.severity == .warning }
        Button { visible.toggle() } label: {
            HStack(spacing: 7) {
                Label(String(errors), systemImage: "xmark.circle")
                    .foregroundStyle(errors == 0 ? Color.secondary : StudioColor.failure)
                Label(String(warnings), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(warnings == 0 ? Color.secondary : StudioColor.waiting)
            }
        }
        .help("Problems in open files").accessibilityLabel("Problems in open files")
        .popover(isPresented: $visible) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Problems in open files").font(.headline)
                if errors + warnings == 0 {
                    Text("No reported errors or warnings").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(languages.problems.keys.sorted(), id: \.self) { path in
                                let issues = (languages.problems[path] ?? []).filter { $0.severity <= .warning }
                                if !issues.isEmpty {
                                    Text(verbatim: path).font(.caption).foregroundStyle(.secondary).truncationMode(.middle).lineLimit(1)
                                    ForEach(issues, id: \.self) { issue in
                                        Button {
                                            visible = false
                                            languages.go(to: EditorLocation(path: path, line: issue.start.line, character: issue.start.character))
                                        } label: {
                                            HStack(alignment: .top) {
                                                Image(systemName: issue.severity == .error ? "xmark.circle" : "exclamationmark.triangle")
                                                    .foregroundStyle(issue.severity == .error ? StudioColor.failure : StudioColor.waiting)
                                                Text(verbatim: "\(issue.start.line + 1) · \(issue.message)").multilineTextAlignment(.leading)
                                            }
                                        }.buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }.frame(height: 260)
                }
            }.font(.callout).lineLimit(nil).padding(14).frame(width: 390, alignment: .leading)
        }
    }
}
