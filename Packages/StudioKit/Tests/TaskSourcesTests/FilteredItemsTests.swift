import Foundation
import Store
import Synchronization
import Testing
@testable import TaskSources

/// A tracker whose list is a filter over its items: `open()` gives the listed ones, `current()` any.
private final class Tracker: ItemReader, Sendable {
    let items = Mutex<[String: SourceItem]>([:])
    let listed = Mutex<Set<String>>([])
    func open() async throws -> [SourceItem] {
        let listed = listed.withLock { $0 }
        return items.withLock { $0 }.values.filter { listed.contains($0.reference) }.sorted { $0.reference < $1.reference }
    }
    func current(_ reference: String) async throws -> SourceItem? { items.withLock { $0[reference] } }
    func set(_ reference: String, state: String, title: String = "Fix", isOpen: Bool = true) {
        items.withLock { $0[reference] = SourceItem(reference: reference, title: title, details: "", url: "https://j/\(reference)", isOpen: isOpen, state: state) }
    }
}

@Suite struct FilteredItemsTests {
    /// An item that left the source's list — moved on to testing, given to someone else — still shows its state as
    /// the tracker has it now, not the one first read (the user, 2026-12-15: cards stood at “В разработке”).
    @Test func aCardFollowsItsItemAfterItLeavesTheList() async throws {
        let database = try StudioDatabase()
        let project = try database.projects.addLocal(folder: URL(filePath: "/tmp/tracker-state-\(UUID().uuidString)"))
        let source = TaskSourceConfig(kind: .jira(site: "https://acme.atlassian.net", email: "me@acme.com", jql: "assignee = currentUser()"))
        let tracker = Tracker()
        tracker.set("SHN-1", state: "В разработке")
        tracker.set("SHN-2", state: "В разработке")
        tracker.listed.withLock { $0 = ["SHN-1", "SHN-2"] }
        _ = try await TaskSourceSync.sync(with: tracker, source: source, project: project.id, tasks: database.tasks, settings: TrackerSyncSettings())

        // Out of the filter, one still open in another state and renamed, one closed.
        tracker.set("SHN-1", state: "Тестирование", title: "Fix it")
        tracker.set("SHN-2", state: "Готово", isOpen: false)
        tracker.listed.withLock { $0 = [] }
        _ = try await TaskSourceSync.sync(with: tracker, source: source, project: project.id, tasks: database.tasks, settings: TrackerSyncSettings(isOn: true, states: [.done: "Готово"]))
        var tasks = try database.tasks.tasks(from: source.id, in: project.id)
        #expect(tasks["SHN-1"]?.trackerState == "Тестирование")
        #expect(tasks["SHN-1"]?.title == "Fix it")
        #expect(tasks["SHN-1"]?.status != .done)
        #expect(tasks["SHN-2"]?.status == .done)

        // A done task still on the board: its state moves on too.
        tracker.set("SHN-2", state: "Выпущено", isOpen: false)
        _ = try await TaskSourceSync.sync(with: tracker, source: source, project: project.id, tasks: database.tasks, settings: TrackerSyncSettings())
        tasks = try database.tasks.tasks(from: source.id, in: project.id)
        #expect(tasks["SHN-2"]?.trackerState == "Выпущено")
    }
}
