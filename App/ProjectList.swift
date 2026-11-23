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

    /// Asks for a folder on this Mac.
    func chooseFolder(prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Adds a project set up in the New Project window; returns it, or the same project added before.
    func add(_ project: Project) -> Project? {
        do {
            return try store?.add(project)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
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

    /// Saves an edited project; returns whether it was saved.
    func update(_ project: Project) -> Bool {
        do {
            try store?.update(project)
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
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

    /// The project's folder on this Mac, if its files are here.
    func localFolder(of project: Project) -> URL? {
        if case .local(let path) = project.environment { URL(filePath: path) } else { nil }
    }

    func revealInFinder(_ project: Project) {
        if let folder = localFolder(of: project) {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        }
    }
}
