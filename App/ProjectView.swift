import AgentKit
import Environments
import Store
import StudioArt
import SwiftUI

/// A project's page, laid out like Orca: the task chosen in the sidebar and the files opened from the tree as
/// tabs in the middle, the project's files or setup on the right. One bar on top carries the tabs and the
/// project's actions; the files panel can be hidden, and the split is remembered.
struct ProjectView: View {
    let project: Project
    let projects: ProjectList
    let workspace: TaskWorkspace
    @Binding var taskID: ProjectTask.ID?
    let edit: () -> Void
    let newTask: () -> Void
    @State private var panel = Panel.files
    @State private var openFiles: [URL] = []
    @State private var activeTab = Tab.tasks
    @State private var treeSelection: URL?
    @AppStorage("ShowsProjectPanel") private var showsPanel = true

    private enum Panel: Hashable { case files, project }

    enum Tab: Hashable {
        case tasks
        case file(URL)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                TabBar(openFiles: openFiles, task: taskID.flatMap(workspace.task), active: $activeTab, close: close)
                Spacer(minLength: 8)
                Label { Text(verbatim: project.environment.summary) } icon: { Image(systemName: project.environment.symbol) }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(Text(verbatim: project.source.summary))
                Button(action: edit) {
                    Image(systemName: "slider.horizontal.3")
                }
                .buttonStyle(.borderless)
                .help("Edit Project…")
                .accessibilityLabel("Edit Project…")
                .padding(.leading, 12)
                Button {
                    withAnimation(.snappy) { showsPanel.toggle() }
                } label: {
                    Image(systemName: "sidebar.right")
                        .foregroundStyle(showsPanel ? StudioColor.accent : .secondary)
                }
                .buttonStyle(.borderless)
                .keyboardShortcut("0", modifiers: [.command, .option])
                .help("Show or hide the files panel (⌥⌘0)")
                .accessibilityLabel("Files panel")
                .padding(.horizontal, 12)
            }
            .frame(height: 36)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if showsPanel {
                RememberedSplit(storageKey: "ProjectPanelFraction", minLeading: 420, minTrailing: 240) {
                    center
                } trailing: {
                    sidePanel
                }
            } else {
                center
            }
        }
        #if DEBUG
        // `-StudioOpenFile <path in the project>` opens that file's tab, for screenshots.
        .task(id: project.id) {
            try? await Task.sleep(for: .milliseconds(500))
            if UserDefaults.standard.bool(forKey: "StudioDemo") { taskID = workspace.tasks.first(where: { $0.status == .review })?.id }
            if let path = UserDefaults.standard.string(forKey: "StudioOpenFile"), let root = filesRoot {
                treeSelection = root.appending(path: path)
            }
        }
        #endif
        .onChange(of: project.id) {
            openFiles = []
            activeTab = .tasks
            treeSelection = nil
        }
        .onChange(of: taskID) { activeTab = .tasks }
        .onChange(of: treeSelection) { _, url in
            guard let url else { return }
            if !openFiles.contains(url) { openFiles.append(url) }
            activeTab = .file(url)
        }
    }

    private func close(_ url: URL) {
        guard let index = openFiles.firstIndex(of: url) else { return }
        openFiles.remove(at: index)
        if activeTab == .file(url) {
            activeTab = openFiles.isEmpty ? .tasks : .file(openFiles[min(index, openFiles.count - 1)])
        }
        if treeSelection == url { treeSelection = nil }
    }


    /// The chosen task, or the way to one; and the open file over it.
    private var center: some View {
        ZStack {
            Group {
                if let id = taskID, let task = workspace.task(id) {
                    TaskDetail(task: task, workspace: workspace)
                        .id(task.id)
                } else {
                    NoTaskChosen(hasTasks: !workspace.tasks.isEmpty, create: newTask)
                }
            }
            .opacity(activeTab == .tasks ? 1 : 0)
            .allowsHitTesting(activeTab == .tasks)
            if case .file(let url) = activeTab, let root = filesRoot {
                FileViewer(url: url, root: root)
            }
        }
    }

    /// The folder on this Mac whose files the panel shows.
    private var filesRoot: URL? {
        switch project.environment {
        case .local(let path): URL(filePath: path, directoryHint: .isDirectory)
        case .sandbox:
            FileManager.default.fileExists(atPath: ProjectSandbox(project: project).hostFolder.path) ? ProjectSandbox(project: project).hostFolder : nil
        case .ssh: nil
        }
    }

    private var sidePanel: some View {
        VStack(spacing: 0) {
            Picker("Panel", selection: $panel) {
                Text("Files").tag(Panel.files)
                Text("Project").tag(Panel.project)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)
            switch panel {
            case .files:
                if let root = filesRoot {
                    FileTree(root: root, selection: $treeSelection)
                } else {
                    note("The files of an SSH project show here once SSH arrives (stage 3.5).")
                        .multilineTextAlignment(.center)
                        .padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .project:
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        EnvironmentCard(project: project, projects: projects)
                        if project.environment.kind == .sandbox {
                            SandboxPanel(project: project)
                        }
                        ChipGroup(title: "Agents", items: project.agentIDs.map { "@\($0)" }, empty: "No agents")
                        ChipGroup(title: "MCP servers", items: project.mcpServers.map(\.name), empty: "None")
                    }
                    .padding(12)
                }
            }
        }
        .frame(maxHeight: .infinity)
        .background(.quaternary.opacity(0.15))
    }
}

/// The chat and the open files, as tabs; ⌘W closes the open file.
private struct TabBar: View {
    let openFiles: [URL]
    /// The task the first tab shows, if one is chosen.
    let task: ProjectTask?
    @Binding var active: ProjectView.Tab
    let close: (URL) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                tab(.tasks, title: task.map { Text(verbatim: $0.title) } ?? Text("Tasks"), symbol: "checklist", closable: nil)
                ForEach(openFiles, id: \.self) { url in
                    tab(.file(url), title: Text(verbatim: url.lastPathComponent), symbol: FileEntry(url: url, isFolder: false).symbol, closable: url)
                }
            }
        }
        .frame(height: 36)
        .background {
            if case .file(let url) = active {
                Button("Close Tab") { close(url) }
                    .keyboardShortcut("w")
                    .hidden()
            }
        }
    }

    private func tab(_ tab: ProjectView.Tab, title: Text, symbol: String, closable: URL?) -> some View {
        let isActive = active == tab
        return HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.caption)
                .foregroundStyle(isActive ? StudioColor.accent : .secondary)
            title
                .font(.callout)
                .foregroundStyle(isActive ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 260, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            if let closable {
                Button {
                    close(closable)
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Close \(closable.lastPathComponent)")
            }
        }
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            if isActive {
                Rectangle().fill(StudioColor.accent).frame(height: 2)
            }
        }
        .overlay(alignment: .trailing) {
            Rectangle().fill(StudioColor.hairline).frame(width: 1)
        }
        .contentShape(Rectangle())
        .onTapGesture { active = tab }
    }
}

/// Two panes side by side with a draggable divider; the trailing pane's share of the width is remembered.
struct RememberedSplit<Leading: View, Trailing: View>: View {
    let minLeading: CGFloat
    let minTrailing: CGFloat
    @AppStorage private var fraction: Double
    @State private var dragStart: Double?
    private let leading: Leading
    private let trailing: Trailing

    init(storageKey: String, minLeading: CGFloat, minTrailing: CGFloat, @ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing) {
        _fraction = AppStorage(wrappedValue: 0.5, storageKey)
        self.minLeading = minLeading
        self.minTrailing = minTrailing
        self.leading = leading()
        self.trailing = trailing()
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let trailingWidth = clamped(fraction, width: width) * width
            HStack(spacing: 0) {
                leading
                    .frame(width: max(width - trailingWidth - 1, 0))
                Rectangle()
                    .fill(StudioColor.hairline)
                    .frame(width: 1)
                    .overlay {
                        Color.clear
                            .frame(width: 9)
                            .contentShape(Rectangle())
                            .onHover { inside in
                                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                            }
                            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                .onChanged { drag in
                                    let start = dragStart ?? clamped(fraction, width: width)
                                    dragStart = start
                                    fraction = clamped(start - drag.translation.width / width, width: width)
                                }
                                .onEnded { _ in dragStart = nil })
                    }
                trailing
                    .frame(width: trailingWidth)
            }
        }
    }

    private func clamped(_ value: Double, width: CGFloat) -> Double {
        guard width > minLeading + minTrailing else { return 0.5 }
        return min(max(value, minTrailing / width), 1 - minLeading / width)
    }
}

/// Where the project's code comes from, and where its files live and its commands run.
private struct EnvironmentCard: View {
    let project: Project
    let projects: ProjectList

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: project.environment.symbol)
                .font(.title2)
                .foregroundStyle(StudioColor.accent)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 6) {
                Text(project.environment.kindTitle)
                    .font(.body.weight(.semibold))
                Text(verbatim: project.environment.summary)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .truncationMode(.middle)
                    .lineLimit(1)
                Text(verbatim: project.source.summary)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                if project.environment.kind == .ssh {
                    Text("Agents start working here with stage 3.5.")
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                }
            }
            Spacer()
            if projects.localFolder(of: project) != nil {
                Button("Show in Finder") { projects.revealInFinder(project) }
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

private struct ChipGroup: View {
    let title: LocalizedStringKey
    let items: [String]
    let empty: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            if items.isEmpty {
                Text(empty)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 6) {
                    ForEach(items, id: \.self) { item in
                        Text(verbatim: item)
                            .font(.callout)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.quaternary.opacity(0.6), in: Capsule())
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension ProjectEnvironment {
    /// Where the files are, in one line, with the home folder shortened to `~`.
    var summary: String {
        switch self {
        case .local(let path): (path as NSString).abbreviatingWithTildeInPath
        case .ssh(let host, let path): "\(host):\(path)"
        case .sandbox(let kit): "sbx · \(kit.isEmpty ? "shell" : kit)"
        }
    }

    var kindTitle: LocalizedStringKey {
        switch self {
        case .local: "This Mac"
        case .ssh: "SSH"
        case .sandbox: "Docker Sandbox"
        }
    }

    var symbol: String {
        switch self {
        case .local: "folder"
        case .ssh: "server.rack"
        case .sandbox: "shippingbox"
        }
    }
}

extension ProjectSource {
    var summary: String {
        switch self {
        case .folder(let path): String(localized: "From the folder \((path as NSString).abbreviatingWithTildeInPath)")
        case .repository(let url): String(localized: "From \(url)")
        }
    }
}
