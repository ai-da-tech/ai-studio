import Foundation
import GRDB
import Secrets
import Store
import Testing

@Test func learningKeepsOnlyKnownPathsAndRespectsManualSkills() throws {
    var skills = RoleSkills()
    for _ in 0..<30 {
        skills.learn(from: [("read_file", false), ("private text", true), ("find_symbol", true), ("read_file", true)])
    }
    let skill = try #require(skills.own.first)
    #expect(skill.learnedPaths?.count == 24)
    #expect(skill.instructions.contains("After a failure: find_symbol → read_file"))
    #expect(!skill.instructions.contains("private text"))
    skills.own[0].learnedPaths = nil
    skills.own[0].instructions = "manual"
    skills.learn(from: [("list_files", true), ("read_file", true)])
    #expect(skills.own[0].instructions == "manual")
}

@Test func extendedModelKeepsRoleProviderAndEffort() {
    let base = AgentEngine(provider: "local", model: "small", effort: "high")
    let larger = AgentEngine(provider: "local", model: "large")
    var task = ProjectTask(projectID: UUID(), title: "Short")
    #expect(base.routed(for: task, extended: larger) == base)
    task.title = "Найди причину падения при закрытии окна"
    #expect(base.routed(for: task, extended: larger).model == "large")
    #expect(base.routed(for: task, extended: nil) == base)
    task.title = "Short"
    task.details = String(repeating: "a", count: 2000)
    #expect(base.routed(for: task, extended: larger) == AgentEngine(provider: "local", model: "large", effort: "high"))
    #expect(base.routed(for: task, extended: AgentEngine(provider: "remote", model: "large")) == base)
}

@Test func interruptedPromptSurvivesStatusChangesUntilAnswerIsStored() throws {
    let db = try StudioDatabase()
    let task = try db.tasks.add(ProjectTask(projectID: project(in: db).id, title: "Restart"))
    let draft = TaskStore.Draft(text: "Run checks\n\nCheck logs", files: [URL(filePath: "/tmp/example.png")])
    try db.tasks.stagePrompt("Run checks", for: task.id, draft: draft)
    #expect(try db.tasks.interruptedDraft(for: task.id) == draft)
    _ = try db.tasks.interruptRunning(in: task.projectID)
    #expect(try db.tasks.pendingPrompt(for: task.id) == "Run checks")
    try db.tasks.append(TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "Run checks", answer: "OK", steps: [], error: nil)))
    #expect(try db.tasks.pendingPrompt(for: task.id) == nil)
}

@Test func relatedTasksOnlyIncludeOtherTasksInThisProject() throws {
    let db = try StudioDatabase()
    let p = try project(in: db)
    let other = try project(in: db)
    let current = try db.tasks.add(ProjectTask(projectID: p.id, title: "Терминал"))
    let prior = try db.tasks.add(ProjectTask(projectID: p.id, title: "Терминал проекта"))
    _ = try db.tasks.add(ProjectTask(projectID: other.id, title: "Терминал"))
    _ = try db.chats.add(Chat(title: "Терминал"))
    let hits = try db.tasks.relatedTasks("термин", projectID: p.id, excluding: current.id)
    #expect(hits.map(\.id) == [prior.id])
}

private func project(in database: StudioDatabase) throws -> Project {
    try database.projects.addLocal(folder: URL(filePath: "/tmp/search-\(UUID().uuidString)"))
}

/// The snippet without its match marks, and the words they marked.
private func marked(_ snippet: String) -> (text: String, matches: [String]) {
    var matches: [String] = []
    var rest = snippet[...]
    while let start = rest.range(of: HistorySearch.matchStart), let end = rest.range(of: HistorySearch.matchEnd, range: start.upperBound..<rest.endIndex) {
        matches.append(String(rest[start.upperBound..<end.lowerBound]))
        rest = rest[end.upperBound...]
    }
    return (snippet.replacing(HistorySearch.matchStart, with: "").replacing(HistorySearch.matchEnd, with: ""), matches)
}

@Test func chatsAreFoundByEnglishAndRussianWords() throws {
    let database = try StudioDatabase()
    let trip = try database.chats.add(Chat(title: "Trip"))
    try database.chats.append(ChatTurn(chatID: trip.id, agentID: "default", prompt: "Where should we go in spring?", answer: "Lisbon is warm in April."))
    let bread = try database.chats.add(Chat(title: "Хлеб"))
    try database.chats.append(ChatTurn(chatID: bread.id, agentID: "default", prompt: "Как испечь ржаной хлеб?", answer: "Возьмите закваску и ржаную муку."))

    let english = try database.history.search("lisbon")
    #expect(english.map(\.id) == [trip.id])
    #expect(english.first?.kind == .chat && english.first?.title == "Trip" && english.first?.projectID == nil)
    #expect(marked(english.first?.snippet ?? "").matches == ["Lisbon"])

    let russian = try database.history.search("Закваску")
    #expect(russian.map(\.id) == [bread.id])
    let passage = marked(russian.first?.snippet ?? "").text
    #expect(passage.contains("закваску"))
    // Every word must be there.
    #expect(try database.history.search("ржаной lisbon").isEmpty)
    #expect(try database.history.search("  ,. ").isEmpty)
}

@Test func partOfAWordFindsIt() throws {
    let database = try StudioDatabase()
    let chat = try database.chats.add(Chat(title: "Deploy"))
    try database.chats.append(ChatTurn(chatID: chat.id, agentID: "dev", prompt: "Разверни сервис в кластере", answer: "Deployment finished."))
    #expect(try database.history.search("клас").map(\.id) == [chat.id])
    #expect(try database.history.search("deplo").map(\.id) == [chat.id])
    #expect(try database.history.search("сер класт").map(\.id) == [chat.id])
    // Case is folded for Cyrillic as for Latin.
    let other = try database.chats.add(Chat(title: "ЁЛКА"))
    #expect(try database.history.search("ёлк").map(\.id) == [other.id])
}

@Test func aNewTurnIsSearchableAtOnceAndADeletedChatIsGone() throws {
    let database = try StudioDatabase()
    let chat = try database.chats.add(Chat(title: "Notes"))
    #expect(try database.history.search("quokka").isEmpty)
    try database.chats.append(ChatTurn(chatID: chat.id, agentID: "default", prompt: "Tell me about the quokka", answer: ""))
    let hits = try database.history.search("quokka")
    #expect(hits.map(\.id) == [chat.id])

    var renamed = chat
    renamed.title = "Marsupials"
    try database.chats.update(renamed)
    #expect(try database.history.search("marsupial").map(\.title) == ["Marsupials"])
    #expect(try database.history.search("notes").isEmpty)

    try database.chats.remove(chat.id)
    #expect(try database.history.search("quokka").isEmpty)
    #expect(try database.history.search("marsupials").isEmpty)
}

@Test func tasksAreFoundByTheirHistory() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let task = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Fix the cancel button", details: "It hangs on Sonoma"))
    try database.tasks.handOff(task.id, to: "dev", note: "Посмотри журнал ошибок")
    try database.tasks.append(TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "Why does it hang?", answer: "A deadlock in the dispatcher.", steps: [], error: nil)))
    try database.tasks.append(TaskEntry(taskID: task.id, kind: .trackerComment(id: "1", author: "Мария", text: "Воспроизводится на проде")))
    try database.tasks.setStatus(.running, of: task.id)

    for word in ["cancel", "sonoma", "журнал", "deadlock", "воспроизводится", "мария"] {
        let hits = try database.history.search(word)
        #expect(hits.map(\.id) == [task.id], "\(word)")
        #expect(hits.first?.kind == .task && hits.first?.projectID == owner.id && hits.first?.title == "Fix the cancel button")
    }
    // A status is no text.
    #expect(try database.history.search("running").isEmpty)

    var edited = task
    edited.title = "Fix the stop button"
    try database.tasks.update(edited)
    #expect(try database.history.search("cancel").isEmpty)
    #expect(try database.history.search("stop").first?.title == "Fix the stop button")

    try database.tasks.remove(task.id)
    #expect(try database.history.search("deadlock").isEmpty)
    #expect(try database.history.search("stop").isEmpty)
}

@Test func removingAProjectRemovesItsTasksFromSearch() throws {
    let database = try StudioDatabase()
    let owner = try project(in: database)
    let task = try database.tasks.add(ProjectTask(projectID: owner.id, title: "Migrate the billing"))
    try database.tasks.append(TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "Go", answer: "Migrated invoices", steps: [], error: nil)))
    #expect(try database.history.search("invoices").count == 1)
    try database.projects.remove(owner.id)
    #expect(try database.history.search("invoices").isEmpty)
    #expect(try database.history.search("billing").isEmpty)
}

@Test func theBestMatchComesFirstAndEachChatOnce() throws {
    let database = try StudioDatabase()
    let passing = try database.chats.add(Chat(title: "Passing"))
    try database.chats.append(ChatTurn(chatID: passing.id, agentID: "default", prompt: "What about the weather today, the traffic, the news and kafka?", answer: "Nothing much to tell you about any of these things today, I am afraid."))
    let focused = try database.chats.add(Chat(title: "Focused"))
    try database.chats.append(ChatTurn(chatID: focused.id, agentID: "default", prompt: "Kafka topics", answer: "Kafka partitions and Kafka consumers."))
    try database.chats.append(ChatTurn(chatID: focused.id, agentID: "default", prompt: "More kafka", answer: "Kafka again."))
    #expect(try database.history.search("kafka").map(\.id) == [focused.id, passing.id])
}

@Test func whatWasSaidBeforeTheIndexIsIndexedByTheMigration() throws {
    let folder = URL.temporaryDirectory.appending(path: "search-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "studio.sqlite")
    let chatID: Chat.ID
    let taskID: ProjectTask.ID
    do {
        let database = try StudioDatabase(url: url, vault: MemoryVault())
        let chat = try database.chats.add(Chat(title: "Old chat"))
        try database.chats.append(ChatTurn(chatID: chat.id, agentID: "default", prompt: "Старый вопрос про пингвинов", answer: "Penguins"))
        let task = try database.tasks.add(ProjectTask(projectID: try project(in: database).id, title: "Old task"))
        try database.tasks.handOff(task.id, to: "dev", note: "Check the walrus")
        chatID = chat.id
        taskID = task.id
    }
    // As a database written before the index: no index, no triggers, the migration not run.
    let queue = try DatabaseQueue(path: url.path)
    try queue.write { db in
        for trigger in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'historyText_%'") {
            try db.execute(sql: "DROP TRIGGER \(trigger.quotedDatabaseIdentifier)")
        }
        try db.execute(sql: "DROP TABLE historySearch; DROP TABLE historyText; DELETE FROM grdb_migrations WHERE identifier = 'v30: history search'")
    }
    try queue.close()

    let database = try StudioDatabase(url: url, vault: MemoryVault())
    #expect(try database.history.search("пингвин").map(\.id) == [chatID])
    #expect(try database.history.search("walrus").map(\.id) == [taskID])
    #expect(try database.history.search("old").count == 2)
}

@Test func verificationSummaryDoesNotStoreCommandArguments() {
    var journal = TaskJournal(id: UUID(), taskID: UUID(), agent: "dev")
    journal.steps.append(.init(tool: "shell", succeeded: false, files: [], subject: "swift test --filter PrivateCase"))
    journal.steps.append(.init(tool: "shell", succeeded: true, files: [], subject: "echo swift test"))
    #expect(journal.steps.compactMap(\.check) == ["swift test"])
    #expect(journal.summary.contains("Failed or denied calls: swift test"))
    #expect(!journal.summary.contains("PrivateCase"))
}
