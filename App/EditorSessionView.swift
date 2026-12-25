import CodeEditing
import SwiftUI

extension ProjectView {
    struct TabSnapshot: Equatable {
        let tabs: [URL], pinned: Set<URL>, active: URL?, secondary: [URL], hidden: Set<URL>, other: URL?, vertical: Bool
    }

    var tabSnapshot: TabSnapshot {
        TabSnapshot(tabs: files.urls, pinned: files.pinned, active: fileToShow, secondary: split.urls,
                    hidden: split.hiddenInMain, other: split.active, vertical: split.axis == .vertical)
    }

    func saveEditorSession(_ snapshot: TabSnapshot) {
        let session = files.session
        guard session.key != nil else { return }
        var state = session.state
        state.tabs = snapshot.tabs
        state.pinned = snapshot.pinned
        state.active = snapshot.active
        state.secondary = snapshot.secondary
        state.other = snapshot.other
        state.hidden = snapshot.hidden
        state.vertical = snapshot.vertical
        state.cursors = state.cursors.filter { snapshot.tabs.contains($0.key) }
        session.state = state
        if let url = split.isFocused ? split.active : snapshot.active { session.visit(url) }
    }

    func restoreEditorSession() {
        guard !Task.isCancelled, !fileRoots.isEmpty else { return }
        let session = files.session
        let key = "editor.session.\(project.id.uuidString).\(fileRoots.map(\.path).joined(separator: "|"))"
        // Another window or an earlier visit may have already loaded this workspace.
        if session.key == key {
            if lastFile == nil, !split.isOn { restoreLayout(session.state) }
            return
        }
        session.load(key)
        let state = session.state
        guard files.urls.isEmpty, UserDefaults.standard.object(forKey: "editor.restoreTabs") as? Bool ?? true else { return }
        for url in state.tabs where url.isFileURL && fileRoots.contains(where: {
            url.standardizedFileURL.path.hasPrefix($0.standardizedFileURL.path + "/")
        }) {
            files.open(url)
            if let place = state.cursors[url] {
                workspace.debugger.marks(for: url.path(percentEncoded: false)).reveal(line: place.line + 1, character: place.column)
            }
        }
        files.pinned = state.pinned.intersection(files.urls)
        restoreLayout(state)
    }

    private func restoreLayout(_ state: EditorSession.State) {
        guard activeTab == .tasks else { return }
        for url in state.secondary where files.urls.contains(url) {
            split.axis = state.vertical ? .vertical : .horizontal
            if state.hidden.contains(url) { split.moveHere(url) } else { split.add(url) }
        }
        if let other = state.other, split.urls.contains(other) { split.active = other }
        lastFile = state.active.flatMap { mainFiles.contains($0) ? $0 : nil } ?? mainFiles.first
        if mode == .editor, let lastFile { activeTab = .file(lastFile) }
    }
}
