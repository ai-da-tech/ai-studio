import AppKit
import Observation
import StudioArt
import SwiftUI

/// The code split in two halves, as Xcode and VS Code split an editor: to the right or down, each half with its tabs.
/// The main half keeps the project's tab bar; this is the other one. A file can be open in both; one moved here is
/// hidden from the main half, and comes back to it when the split closes (the user, 2026-12-14: two halves, right
/// or down).
@MainActor
@Observable
final class EditorSplit {
    /// What a main tab's menu does with its file.
    enum Action {
        /// Splits to the right, the file in both halves.
        case right
        /// Splits down, the file in both halves.
        case down
        /// Opens the file in the other half too.
        case open
        /// Takes the file from the main half to the other.
        case move, main
    }

    /// Right (`.horizontal`) or down (`.vertical`); nil while the code is one half.
    var axis: Axis?
    /// The other half's tabs, in order.
    private(set) var urls: [URL] = []
    /// The file the other half shows.
    var active: URL?
    /// Files moved to the other half: open, but not among the main half's tabs.
    private(set) var hiddenInMain: Set<URL> = []
    /// The half the last click was in: files opened from the tree, Go to File and links go there.
    var isFocused = false

    var isOn: Bool { axis != nil }

    /// Splits with `url` in the other half — still in the main one too.
    func split(_ axis: Axis, showing url: URL) {
        self.axis = axis
        add(url)
        isFocused = true
    }

    /// Puts `url` among the other half's tabs and shows it.
    func add(_ url: URL) {
        if !urls.contains(url) { urls.append(url) }
        active = url
    }

    /// Opens `url` here; a file that wasn't open before is this half's alone, with no tab in the main one.
    func open(_ url: URL, isNew: Bool) {
        add(url)
        if isNew { hiddenInMain.insert(url) }
    }

    /// Moves `url` from the main half to this one.
    func moveHere(_ url: URL, axis: Axis = .horizontal) {
        if self.axis == nil { self.axis = axis }
        add(url)
        hiddenInMain.insert(url)
    }

    /// Takes `url` out of this half, to the main one.
    func moveToMain(_ url: URL) {
        hiddenInMain.remove(url)
        remove(url)
    }

    /// Closes `url`'s tab here. Returns true when no half shows it any more, so the file itself should close.
    @discardableResult
    func close(_ url: URL) -> Bool {
        let wasHidden = hiddenInMain.contains(url)
        hiddenInMain.remove(url)
        remove(url)
        return wasHidden
    }

    /// `url` opened in the main half: shown among its tabs again if it was moved here.
    func showInMain(_ url: URL) {
        hiddenInMain.remove(url)
    }

    /// The main half closed `url`: it stays open while this half shows it. Returns whether it does.
    func keepsOpen(_ url: URL) -> Bool {
        guard urls.contains(url) else { return false }
        hiddenInMain.insert(url)
        return true
    }

    /// The file closed everywhere: forgotten here too.
    func forget(_ url: URL) {
        hiddenInMain.remove(url)
        remove(url)
    }

    /// Back to one half: what was moved here shows in the main half again.
    func unsplit() {
        axis = nil
        urls = []
        active = nil
        hiddenInMain = []
        isFocused = false
    }

    private func remove(_ url: URL) {
        guard let index = urls.firstIndex(of: url) else { return }
        urls.remove(at: index)
        if active == url { active = urls.isEmpty ? nil : urls[min(index, urls.count - 1)] }
        if urls.isEmpty { unsplit() }
    }
}

/// The other half's tab bar: its files, the way back to the main half, and closing the split.
struct SplitTabBar: View {
    let split: EditorSplit
    let files: OpenFiles
    let moveHere: (URL) -> Void
    /// A changed file's way to its diff, nil for one with no change.
    var diffAction: (URL) -> (() -> Void)? = { _ in nil }
    /// Closes the tab; the file itself closes when no half shows it.
    let close: ([URL]) -> Void

    var body: some View {
        HStack(spacing: 0) {
            let tabs = files.ordered(split.urls)
            let position = TabPosition(selection: split.active, index: split.active.flatMap { tabs.firstIndex(of: $0) })
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(tabs, id: \.self) { url in tab(url) }
                    }
                    .dropDestination(for: URL.self) { urls, _ in
                        guard let url = urls.first, files.urls.contains(url), !split.hiddenInMain.contains(url) else { return false }
                        files.keep(url)
                        moveHere(url)
                        return true
                    }
                }
                .onChange(of: position, initial: true) {
                    if let url = split.active { reader.scrollTo(url) }
                }
            }
            Spacer(minLength: 4)
            Button {
                split.axis = split.axis == .horizontal ? .vertical : .horizontal
            } label: {
                Image(systemName: split.axis == .horizontal ? "rectangle.split.1x2" : "rectangle.split.2x1")
            }
            .buttonStyle(.borderless)
            .help(split.axis == .horizontal ? "Split down instead" : "Split right instead")
            .accessibilityLabel("Change the split's direction")
            Button { split.unsplit() } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
                .buttonStyle(.borderless)
                .help("Close the split: its files go back to the main half (⌘\\)")
                .accessibilityLabel("Close the split")
                .padding(.horizontal, 10)
        }
        .frame(height: 36)
    }

    private func tab(_ url: URL) -> some View {
        let isActive = split.active == url
        return HStack(spacing: 6) {
            if files.pinned.contains(url) { Image(systemName: "pin.fill").font(.caption2) }
            FileIcon(fileName: url.lastPathComponent, size: 14)
            Text(verbatim: url.lastPathComponent)
                .italic(files.preview == url)
                .font(.callout)
                .foregroundStyle(isActive ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 260, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
                .help(Text(verbatim: url.lastPathComponent))
            // The same as the main half's tabs: one size, one contrast, one hint (an audit, 2026-12-17).
            Button { close([url]) } label: {
                Image(systemName: files.isDirty(url) ? "circle.fill" : "xmark")
                    .font(files.isDirty(url) ? .caption2.weight(.semibold) : .caption.weight(.semibold))
                    .foregroundStyle(files.isDirty(url) ? AnyShapeStyle(StudioColor.accent) : (isActive ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary)))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Close \(url.lastPathComponent)")
            .help("Close \(url.lastPathComponent)")
        }
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
        .studioGlassBar(active: isActive)
        .overlay(alignment: .bottom) {
            if isActive { Rectangle().fill(StudioColor.accent).frame(height: 2) }
        }
        .overlay(alignment: .trailing) { Rectangle().fill(StudioColor.hairline).frame(width: 1) }
        .contentShape(Rectangle())
        .onTapGesture {
            split.active = url
            split.isFocused = true
        }
        .draggable(url)
        .simultaneousGesture(TapGesture(count: 2).onEnded { files.keep(url) })
        .contextMenu {
            Button(files.pinned.contains(url) ? "Unpin Tab" : "Pin Tab") { files.togglePin(url) }
            Button("Save") { Task { await files.buffer(url)?.save() } }.disabled(!files.isDirty(url))
            Button("Save All") { Task { await files.saveAll() } }.disabled(!files.urls.contains(where: files.isDirty))
            Divider()
            Button("Close") { close([url]) }
            let tabs = files.ordered(split.urls).filter { !files.pinned.contains($0) || $0 == url }
            let index = tabs.firstIndex(of: url) ?? 0
            Button("Close Saved Tabs") { close(tabs.filter { !files.isDirty($0) && !files.pinned.contains($0) }) }
                .disabled(tabs.allSatisfy { files.isDirty($0) || files.pinned.contains($0) })
            Button("Close Others") { close(tabs.filter { $0 != url }) }.disabled(tabs.count < 2)
            Button("Close Tabs to the Left") { close(Array(tabs.prefix(index))) }.disabled(index == 0)
            Button("Close Tabs to the Right") { close(Array(tabs.dropFirst(index + 1))) }.disabled(index + 1 >= tabs.count)
            Divider()
            Button("Move to the Main Half") { split.moveToMain(url) }
            Divider()
            if let showDiff = diffAction(url) {
                Button("Show the Diff") { showDiff() }
            }
            Divider()
            Button("Close the Split") { split.unsplit() }
        }
    }
}

struct TabDrag: ViewModifier {
    let url: URL?
    @ViewBuilder func body(content: Content) -> some View {
        if let url { content.draggable(url) } else { content }
    }
}
