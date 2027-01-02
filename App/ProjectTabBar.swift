#if !EDITOR_ONLY
import AgentKit
import MCPKit
import TaskSources
#endif
import AppKit
import CodeEditing
import Debugging
import Environments
import Running
import LanguageServers
import Store
import StudioArt
import SwiftUI

/// Pinning can move the selected tab without changing its identity.
struct TabPosition<ID: Equatable>: Equatable {
    let selection: ID
    let index: Int?
}

/// The chat and the open files, as tabs; ⌘W closes the open file.
struct TabBar: View {
    let files: OpenFiles
    /// The task the first tab shows, if one is chosen.
    let task: ProjectTask?
    /// The tasks tab is the Agents mode's; the Editor mode shows files only.
    var showsTasks = true
    /// Git's tab with how many files are changed; nil while Git isn't open.
    let git: Int?
    @Binding var active: ProjectView.Tab
    /// Files moved to the split's other half: open, but not tabs here.
    var hidden: Set<URL> = []
    /// Whether the code is split, so a tab's menu opens or moves its file to the other half rather than splitting.
    var isSplit = false
    var splitAction: ((URL, EditorSplit.Action) -> Void)?
    /// A changed file's way to its diff, nil for one with no change: "Show the Diff" in its tab's menu.
    var diffAction: (URL) -> (() -> Void)? = { _ in nil }
    let trash: ((URL) -> Void)?
    let close: ([URL]) -> Void
    let closeGit: () -> Void

    /// The files with tabs here.
    private var shownFiles: [URL] { files.ordered(files.urls.filter { !hidden.contains($0) }) }

    var body: some View {
        let tabs = shownFiles
        let position = TabPosition(selection: active, index: tabs.firstIndex { active == .file($0) })
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    if showsTasks {
                        tab(.tasks, title: Text("Tasks"), symbol: "checklist", closable: nil)
                            .id(ProjectView.Tab.tasks)
                            .help(task.map { Text(verbatim: $0.title) } ?? Text("Tasks"))
                    }
                    ForEach(tabs, id: \.self) { url in
                        tab(.file(url), title: Text(verbatim: url.lastPathComponent), symbol: "", file: url.lastPathComponent, closable: url)
                            .id(ProjectView.Tab.file(url))
                    }
                    if let git {
                        gitTab(git).id(ProjectView.Tab.git)
                    }
                }
            }
            .onChange(of: position, initial: true) {
                reader.scrollTo(active)
            }
        }
        .frame(height: 36)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, hidden.contains(url), let splitAction else { return false }
            splitAction(url, .main)
            return true
        }
        .background {
            if case .file(let url) = active {
                Button("Close Tab") { close([url]) }
                    .keyboardShortcut("w")
                    .hidden()
            }
        }
    }

    /// Git's tab: the changes with their diffs, the history and the branches behind one tab.
    private func gitTab(_ changed: Int) -> some View {
        let isActive = active == .git
        return HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.branch")
                .font(.caption)
                .foregroundStyle(isActive ? StudioColor.accent : .secondary)
            Text("Git")
                .font(.callout)
                .foregroundStyle(isActive ? .primary : .secondary)
                .lineLimit(1)
            if changed > 0 {
                Text(verbatim: "\(changed)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(StudioColor.waiting.opacity(0.2)))
                    .foregroundStyle(StudioColor.waiting)
            }
            Button(action: closeGit) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isActive ? .secondary : .tertiary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Close Git")
            .help("Close Git")
        }
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
        .studioGlassBar(active: isActive)
        .overlay(alignment: .bottom) {
            if isActive { Rectangle().fill(StudioColor.accent).frame(height: 2) }
        }
        .overlay(alignment: .trailing) {
            Rectangle().fill(StudioColor.hairline).frame(width: 1)
        }
        .contentShape(Rectangle())
        .onTapGesture { active = .git }
        .help("Changes and their diffs, history and branches (⌘9)")
    }

    /// A tab; a file's tab shows the file's own icon, others `symbol`.
    private func tab(_ tab: ProjectView.Tab, title: Text, symbol: String, file: String? = nil, closable: URL?) -> some View {
        let isActive = active == tab
        return HStack(spacing: 6) {
            if let file {
                FileIcon(fileName: file, size: 14)
            } else {
                Image(systemName: symbol)
                    .font(.caption)
                    .foregroundStyle(isActive ? StudioColor.accent : .secondary)
            }
            if let closable, files.pinned.contains(closable) { Image(systemName: "pin.fill").font(.caption2) }
            title
                .italic(closable != nil && closable == files.preview)
                .font(.callout)
                .foregroundStyle(isActive ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(file == nil ? .tail : .middle)
                .frame(maxWidth: 260, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
                .help(title)
            if let closable {
                Button {
                    close([closable])
                } label: {
                    // A dot while the file has unsaved changes, as editors mark them.
                    Image(systemName: files.isDirty(closable) ? "circle.fill" : "xmark")
                        .font(files.isDirty(closable) ? .caption2.weight(.semibold) : .caption.weight(.semibold))
                        .foregroundStyle(files.isDirty(closable) ? AnyShapeStyle(StudioColor.accent) : (isActive ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary)))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Close \(closable.lastPathComponent)")
                .help("Close \(closable.lastPathComponent)")
            }
        }
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
        .studioGlassBar(active: isActive)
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
        .simultaneousGesture(TapGesture(count: 2).onEnded { if let closable { files.keep(closable) } })
        .modifier(TabDrag(url: closable))
        .contextMenu {
            if let closable {
                Button(files.pinned.contains(closable) ? "Unpin Tab" : "Pin Tab") { files.togglePin(closable) }
                let urls = shownFiles.filter { $0 == closable || !files.pinned.contains($0) }
                let index = urls.firstIndex(of: closable) ?? 0
                Button("Save") { Task { await files.buffer(closable)?.save() } }
                    .disabled(!files.isDirty(closable))
                Button("Save All") { Task { await files.saveAll() } }
                    .disabled(!files.urls.contains(where: files.isDirty))
                Divider()
                Button("Close") { close([closable]) }
                Button("Close Saved Tabs") { close(urls.filter { !files.isDirty($0) && !files.pinned.contains($0) }) }
                    .disabled(urls.allSatisfy { files.isDirty($0) || files.pinned.contains($0) })
                Button("Close Others") { close(urls.filter { $0 != closable }) }
                    .disabled(urls.count < 2)
                Button("Close Tabs to the Left") { close(Array(urls.prefix(index))) }.disabled(index == 0)
                Button("Close Tabs to the Right") { close(Array(urls.dropFirst(index + 1))) }
                    .disabled(index == urls.count - 1)
                Divider()
                Button("Close All") { close(urls.filter { !files.pinned.contains($0) }) }
                Divider()
                if let splitAction {
                    if isSplit {
                        Button("Open in the Other Half") { splitAction(closable, .open) }
                        Button("Move to the Other Half") { splitAction(closable, .move) }
                    } else {
                        Button("Split Right") { splitAction(closable, .right) }
                        Button("Split Down") { splitAction(closable, .down) }
                    }
                    Divider()
                }
                if let showDiff = diffAction(closable) {
                    Button("Show the Diff") { showDiff() }
                }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([closable]) }
                if let trash {
                    Button("Move to Trash…", systemImage: "trash", role: .destructive) { trash(closable) }
                }
            } else if !files.urls.isEmpty {
                Button("Close All Files") { close(files.urls.filter { !files.pinned.contains($0) }) }
            }
        }
    }
}

/// The line over a bottom panel, dragged to change the panel's height.
struct BottomPanelHandle: View {
    @Binding var height: Double
    @State private var dragStart: Double?

    var body: some View {
        Rectangle()
            .fill(StudioColor.hairline)
            .frame(height: 1)
            .overlay {
                Color.clear
                    .frame(height: 9)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { drag in
                            let start = dragStart ?? height
                            dragStart = start
                            height = max(start - drag.translation.height, 90)
                        }
                        .onEnded { _ in dragStart = nil })
            }
    }
}

#if DEBUG
/// Appends a line to `-StudioSoakReport <file>`, if given.
@MainActor func soakReport(_ line: String) {
    guard let path = UserDefaults.standard.string(forKey: "StudioSoakReport") else { return }
    let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    try? (text + line + "\n").write(toFile: path, atomically: true, encoding: .utf8)
}
#endif

/// Two panes side by side — or, `vertical`, one above the other, the trailing one below as the terminal is — with a
/// draggable divider; the trailing pane's share of the width (height) is remembered.
struct RememberedSplit<Leading: View, Trailing: View>: View {
    /// A side panel (docs/DESIGN.md): its width in points, 300 until dragged, kept between 260 and 420 whatever
    /// the window's width, rather than a share of the window — the conversation between them had under half the
    /// window (an audit, 2026-12-16).
    // A resizable leading pane can use all the space beyond the trailing pane's minimum.
    enum Panel { case leading, trailing, resizableLeading }
    static var panelWidths: ClosedRange<Double> { 260...420 }

    let minLeading: CGFloat
    let minTrailing: CGFloat
    @AppStorage private var fraction: Double
    @AppStorage private var panelWidth: Double
    private let panel: Panel?
    @State private var dragStart: Double?
    private let leading: Leading
    private let trailing: Trailing
    /// A pane folded away: it slides out at its width, as the window's sidebar does, and the other keeps its views.
    private let hidesLeading: Bool
    private let hidesTrailing: Bool
    private let slidesTrailing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let vertical: Bool

    /// `defaultFraction`: the trailing pane's share until the user drags the divider.
    /// `panel`: which side is a side panel, whose width is kept in points.
    init(storageKey: String, minLeading: CGFloat, minTrailing: CGFloat, defaultFraction: Double = 0.5, panel: Panel? = nil, hidesLeading: Bool = false,
         hidesTrailing: Bool = false, slidesTrailing: Bool = false, vertical: Bool = false, @ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing) {
        _fraction = AppStorage(wrappedValue: defaultFraction, storageKey)
        _panelWidth = AppStorage(wrappedValue: 300, storageKey + "Width")
        self.panel = panel
        self.minLeading = minLeading
        self.minTrailing = minTrailing
        self.hidesLeading = hidesLeading
        self.hidesTrailing = hidesTrailing
        self.slidesTrailing = slidesTrailing
        self.vertical = vertical
        self.leading = leading()
        self.trailing = trailing()
    }

    var body: some View {
        GeometryReader { geometry in
            let length = vertical ? geometry.size.height : geometry.size.width
            let open = clamped(share(length), length: length) * length
            let trailingLength = hidesTrailing ? 0 : hidesLeading ? length : open
            let leadingFull = max(length - open - 1, 0)
            let leadingLength = hidesLeading ? 0 : hidesTrailing ? length : leadingFull
            if vertical {
                VStack(spacing: 0) {
                    leading
                        .frame(height: hidesTrailing ? length : leadingFull)
                        .frame(height: leadingLength, alignment: .bottom)
                        .clipped()
                    divider(length: length)
                    trailing
                        .frame(height: hidesLeading ? length : open)
                        .frame(height: trailingLength, alignment: .top)
                        .clipped()
                }
            } else if slidesTrailing {
                // Commit the conversation width once. Only the preview moves, at a constant
                // viewport size, so neither Markdown nor WebKit reflows with each frame.
                ZStack(alignment: .trailing) {
                    leading
                        .frame(width: leadingLength)
                        .clipped()
                        .frame(width: length, alignment: .leading)
                    trailing
                        .frame(width: open)
                        .clipped()
                        .background(.background)
                        .offset(x: hidesTrailing ? open : 0)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: hidesTrailing)
                        .allowsHitTesting(!hidesTrailing)
                        .accessibilityHidden(hidesTrailing)
                    divider(length: length)
                        .offset(x: -open)
                }
                .clipped()
            } else {
                HStack(spacing: 0) {
                    leading
                        .frame(width: hidesTrailing ? length : leadingFull)
                        .frame(width: leadingLength, alignment: .trailing)
                        .clipped()
                    divider(length: length)
                    trailing
                        .frame(width: hidesLeading ? length : open)
                        .frame(width: trailingLength, alignment: .leading)
                        .clipped()
                }
            }
        }
    }

    private func divider(length: CGFloat) -> some View {
        let folded = hidesLeading || hidesTrailing
        return Rectangle()
            .fill(StudioColor.hairline)
            .frame(width: vertical ? nil : 1, height: vertical ? 1 : nil)
            .overlay {
                Color.clear
                    .frame(width: vertical ? nil : 9, height: vertical ? 9 : nil)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { (vertical ? NSCursor.resizeUpDown : NSCursor.resizeLeftRight).push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { drag in
                            let start = dragStart ?? clamped(share(length), length: length)
                            dragStart = start
                            let moved = vertical ? drag.translation.height : drag.translation.width
                            keep(clamped(start - moved / length, length: length), length: length)
                        }
                        .onEnded { _ in dragStart = nil })
            }
            .frame(width: vertical ? nil : (folded ? 0 : 1), height: vertical ? (folded ? 0 : 1) : nil)
            .opacity(folded ? 0 : 1)
            .allowsHitTesting(!folded)
            .zIndex(1)
    }

    /// The trailing side's share of `length`: as kept, or from the side panel's width.
    private func share(_ length: CGFloat) -> Double {
        guard let panel, length > 0 else { return fraction }
        if panel == .resizableLeading { return (length - max(minLeading, panelWidth) - 1) / length }
        // The kept width, which in a narrow window is at most about a quarter of it (never under the least), so a
        // 1100-wide window doesn't give the panel a third; the kept width itself stays as it was.
        let cap = max(Self.panelWidths.lowerBound, length * 0.26)
        let width = min(max(panelWidth, Self.panelWidths.lowerBound), Self.panelWidths.upperBound, cap)
        return panel == .trailing ? width / length : (length - width - 1) / length
    }

    private func keep(_ share: Double, length: CGFloat) {
        guard let panel else { fraction = share; return }
        let trailing = share * length
        let width = panel == .trailing ? trailing : length - trailing - 1
        panelWidth = panel == .resizableLeading ? max(minLeading, width) : min(max(width, Self.panelWidths.lowerBound), Self.panelWidths.upperBound)
    }

    private func clamped(_ value: Double, length: CGFloat) -> Double {
        if panel == .resizableLeading, length > 1 {
            let available = length - 1
            let minimum = min(minLeading, available / 2)
            return min(max(value, min(minTrailing, available - minimum) / length), (available - minimum) / length)
        }
        guard length > 1 else { return 0.5 }
        let available = length - 1
        if available < minLeading + minTrailing {
            // Keep the navigator at its minimum while the document shrinks. Jumping to
            // equal halves here widened the navigator just as the window got narrower.
            switch panel {
            case .leading: return (available - min(minLeading, available / 2)) / length
            case .trailing: return min(minTrailing, available / 2) / length
            default: return 0.5
            }
        }
        return min(max(value, minTrailing / length), (available - minLeading) / length)
    }
}
