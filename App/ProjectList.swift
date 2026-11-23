import AppKit
import Observation
import Store

/// The projects the sidebar shows, kept in step with the database, and the actions on them.
@MainActor
@Observable
final class ProjectList {
    private(set) var projects: [Project] = []
    /// Why projects can't be shown or changed, if they can't.
    private(set) var errorMessage: String?
    private let store: ProjectStore?

    init(database: StudioDatabase?, openError: String? = nil) {
        store = database?.projects
        errorMessage = openError
        guard let store else { return }
        Task { [weak self] in
            do {
                for try await projects in store.changes() {
                    self?.projects = projects
                }
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func project(_ id: Project.ID) -> Project? {
        projects.first { $0.id == id }
    }

    /// Asks for a folder on this Mac and adds it as a project; returns the project, also when it was added before.
    func addLocal() -> Project? {
        guard store != nil else { return nil }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Add Project")
        panel.message = String(localized: "Choose the project's folder. AI Studio reads and changes files only in it.")
        guard panel.runModal() == .OK, let folder = panel.url else { return nil }
        return addLocal(folder: folder)
    }

    /// Adds `folder` on this Mac without asking, as the panel's choice would.
    @discardableResult
    func addLocal(folder: URL) -> Project? {
        do {
            return try store?.addLocal(folder: folder)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Forgets the project; its files stay where they are.
    func remove(_ project: Project) {
        do {
            try store?.remove(project.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func revealInFinder(_ project: Project) {
        switch project.environment {
        case .local(let path):
            NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: path)])
        }
    }
}
