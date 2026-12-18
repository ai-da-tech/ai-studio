import Foundation
import GRDB
import Secrets
import Store
import Testing

@Test func feedbackMigrationKeepsHistoryAndCascadesOnRemoval() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "studio.sqlite")
    let entry: TaskEntry
    do {
        let db = try StudioDatabase(url: url, vault: MemoryVault())
        let project = try db.projects.addLocal(folder: folder)
        let task = try db.tasks.add(ProjectTask(projectID: project.id, title: "Existing task"))
        entry = TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "Fix", answer: "Fixed", steps: [], error: nil))
        try db.tasks.append(entry)
    }
    let queue = try DatabaseQueue(path: url.path)
    try queue.write { db in
        try db.execute(sql: """
            DROP TRIGGER taskEntryEdited;
            ALTER TABLE taskEntry DROP COLUMN revision;
            DROP TABLE answerFeedback;
            DELETE FROM grdb_migrations WHERE identifier IN ('v34: explicit answer feedback', 'v35: track history edits');
            """)
    }
    try queue.close()
    do {
        let db = try StudioDatabase(url: url, vault: MemoryVault())
        #expect(try db.tasks.entries(of: entry.taskID).map(\.id) == [entry.id])
        #expect(try db.tasks.feedback(for: entry.taskID).isEmpty)
        try db.tasks.setFeedback(.accepted, entryID: entry.id, taskID: entry.taskID)
    }
    do {
        let db = try StudioDatabase(url: url, vault: MemoryVault())
        #expect(try db.tasks.feedback(for: entry.taskID) == [entry.id: .accepted])
        try db.tasks.remove(entry.taskID)
    }
    let check = try DatabaseQueue(path: url.path)
    let remaining = try check.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM answerFeedback") }
    #expect(remaining == 0)
    try check.close()
}
