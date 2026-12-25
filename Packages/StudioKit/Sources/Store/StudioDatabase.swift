import Foundation
import GRDB
import Secrets

/// AI Studio's SQLite database: opened once per launch, migrated on open.
public final class StudioDatabase: Sendable {
    let writer: any DatabaseWriter
    /// Where MCP servers' secrets go instead of the database.
    public let vault: any SecretVault

    /// Opens (or creates) the database at `url`, creating its folder; secrets go to `vault`.
    public init(url: URL, vault: any SecretVault = KeychainVault()) throws {
        self.vault = vault
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        writer = try DatabasePool(path: url.path)
        try Self.migrator.migrate(writer)
    }

    /// A database that lives only in memory, for tests and previews, with its secrets in `vault`.
    public init(vault: any SecretVault = MemoryVault()) throws {
        self.vault = vault
        writer = try DatabaseQueue()
        try Self.migrator.migrate(writer)
    }

    /// `~/Library/Application Support/AI Studio/studio.sqlite`.
    public static var defaultURL: URL {
        URL.applicationSupportDirectory.appending(path: "AI Studio", directoryHint: .isDirectory).appending(path: "studio.sqlite")
    }

    public var projects: ProjectStore { ProjectStore(writer: writer, vault: vault) }
    public var tasks: TaskStore { TaskStore(writer: writer) }
    public var chats: ChatStore { ChatStore(writer: writer) }
    public var automations: AutomationStore { AutomationStore(writer: writer) }
    public var serverJobs: ServerJobStore { ServerJobStore(writer: writer) }
    public var usage: UsageStore { UsageStore(writer: writer) }
    public var meetings: MeetingStore { MeetingStore(writer: writer) }
    public var memory: MemoryStore { MemoryStore(writer: writer) }
    /// Full-text search over past chats and tasks' histories.
    public var history: HistorySearch { HistorySearch(writer: writer) }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1: projects") { db in
            try db.create(table: Project.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("name", .text).notNull()
                table.column("environment", .jsonText).notNull()
                table.column("createdAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("v2: project source, agents and MCP servers") { db in
            try db.alter(table: Project.databaseTableName) { table in
                table.add(column: "source", .jsonText).notNull().defaults(to: "{}")
                table.add(column: "agentIDs", .jsonText).notNull().defaults(to: #"["default"]"#)
                table.add(column: "mcpServers", .jsonText).notNull().defaults(to: "[]")
            }
            // Every project so far was a local folder: that folder is also its source.
            try db.execute(sql: """
                UPDATE project
                SET source = json_object('folder', json_object('path', json_extract(environment, '$.local.path')))
                """)
        }
        migrator.registerMigration("v3: MCP server configs") { db in
            // Servers were names picked from other apps' configs; they become stdio servers without a command,
            // which the project editor shows as incomplete.
            try db.execute(sql: """
                UPDATE project
                SET mcpServers = (
                    SELECT json_group_array(json_object(
                        'name', value,
                        'transport', json_object('stdio', json_object('command', '', 'args', json('[]'), 'env', json('{}')))
                    ))
                    FROM json_each(project.mcpServers)
                )
                WHERE json_array_length(mcpServers) > 0 AND json_type(mcpServers, '$[0]') = 'text'
                """)
        }
        migrator.registerMigration("v4: sandboxes are Docker Sandboxes kits") { db in
            try db.execute(sql: """
                UPDATE project
                SET environment = json_object('sandbox', json_object('kit', json_extract(environment, '$.sandbox.image')))
                WHERE json_extract(environment, '$.sandbox') IS NOT NULL
                """)
        }
        migrator.registerMigration("v5: tasks") { db in
            try db.create(table: ProjectTask.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("projectID", .blob).notNull().indexed().references(Project.databaseTableName, onDelete: .cascade)
                table.column("title", .text).notNull()
                table.column("details", .text).notNull().defaults(to: "")
                table.column("status", .text).notNull()
                table.column("source", .jsonText).notNull()
                table.column("assignee", .text)
                table.column("createdAt", .datetime).notNull()
                table.column("updatedAt", .datetime).notNull()
            }
            try db.create(table: TaskEntry.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("taskID", .blob).notNull().indexed().references(ProjectTask.databaseTableName, onDelete: .cascade)
                table.column("kind", .jsonText).notNull()
                table.column("at", .datetime).notNull()
            }
        }
        migrator.registerMigration("v6: projects span repositories") { db in
            try db.alter(table: Project.databaseTableName) { table in
                table.add(column: "repositories", .jsonText).notNull().defaults(to: "[]")
            }
            // The project's one source becomes its one repository, at the path its environment held.
            try db.execute(sql: """
                UPDATE project SET repositories = json_array(json_object(
                    'id', (SELECT upper(substr(h, 1, 8) || '-' || substr(h, 9, 4) || '-' || substr(h, 13, 4) || '-' || substr(h, 17, 4) || '-' || substr(h, 21, 12))
                           FROM (SELECT hex(randomblob(16)) AS h)),
                    'name', name,
                    'source', json(source),
                    'path', coalesce(json_extract(environment, '$.local.path'), json_extract(environment, '$.ssh.path'), json_extract(source, '$.folder.path'), '')
                ));
                UPDATE project SET environment = json_object('local', json_object()) WHERE json_extract(environment, '$.local') IS NOT NULL;
                UPDATE project SET environment = json_object('ssh', json_object('host', json_extract(environment, '$.ssh.host')))
                    WHERE json_extract(environment, '$.ssh') IS NOT NULL;
                """)
        }
        migrator.registerMigration("v7: tasks belong to goals") { db in
            try db.alter(table: ProjectTask.databaseTableName) { table in
                table.add(column: "parentID", .blob).indexed().references(ProjectTask.databaseTableName, onDelete: .setNull)
            }
        }
        migrator.registerMigration("v8: task sources") { db in
            try db.alter(table: Project.databaseTableName) { table in
                table.add(column: "taskSources", .jsonText).notNull().defaults(to: "[]")
            }
        }
        migrator.registerMigration("v9: chats") { db in
            try db.create(table: Chat.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("title", .text).notNull()
                table.column("agentID", .text).notNull()
                table.column("createdAt", .datetime).notNull()
                table.column("updatedAt", .datetime).notNull().indexed()
            }
            try db.create(table: ChatTurn.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("chatID", .blob).notNull().indexed().references(Chat.databaseTableName, onDelete: .cascade)
                table.column("agentID", .text).notNull()
                table.column("prompt", .text).notNull()
                table.column("answer", .text).notNull()
                table.column("steps", .jsonText).notNull()
                table.column("error", .text)
                table.column("at", .datetime).notNull()
            }
        }
        migrator.registerMigration("v10: automations") { db in
            try db.create(table: Automation.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("name", .text).notNull()
                table.column("trigger", .jsonText).notNull()
                table.column("projectID", .blob).references(Project.databaseTableName, onDelete: .cascade)
                table.column("agentID", .text).notNull()
                table.column("prompt", .text).notNull()
                table.column("isEnabled", .boolean).notNull()
                table.column("dailyLimit", .integer).notNull()
                table.column("createdAt", .datetime).notNull()
                table.column("lastRunAt", .datetime)
                table.column("lastCommit", .text)
            }
            try db.create(table: AutomationRun.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("automationID", .blob).notNull().indexed().references(Automation.databaseTableName, onDelete: .cascade)
                table.column("startedAt", .datetime).notNull().indexed()
                table.column("outcome", .text).notNull()
                table.column("reason", .text).notNull()
                table.column("taskID", .blob)
                table.column("chatID", .blob)
                table.column("error", .text)
            }
        }
        migrator.registerMigration("v11: project teams") { db in
            try db.alter(table: Project.databaseTableName) { table in
                table.add(column: "team", .jsonText).notNull().defaults(to: "[]")
            }
        }
        migrator.registerMigration("v12: usage") { db in
            try db.create(table: UsageRecord.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("projectID", .blob).indexed()
                table.column("taskID", .blob).indexed()
                table.column("chatID", .blob).indexed()
                table.column("agentID", .text).notNull()
                table.column("provider", .text).notNull()
                table.column("model", .text).notNull()
                table.column("inputTokens", .integer).notNull()
                table.column("outputTokens", .integer).notNull()
                table.column("at", .datetime).notNull().indexed()
            }
        }
        migrator.registerMigration("v13: meetings") { db in
            try db.create(table: Meeting.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("title", .text).notNull()
                table.column("startedAt", .datetime).notNull().indexed()
                table.column("endedAt", .datetime)
                table.column("locale", .text).notNull()
                table.column("summary", .text).notNull()
                table.column("projectID", .blob).references(Project.databaseTableName, onDelete: .setNull)
            }
            try db.create(table: MeetingLine.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("meetingID", .blob).notNull().indexed().references(Meeting.databaseTableName, onDelete: .cascade)
                table.column("speaker", .text).notNull()
                table.column("text", .text).notNull()
                table.column("start", .double).notNull()
                table.column("end", .double).notNull()
            }
        }
        migrator.registerMigration("v14: memory") { db in
            try db.create(table: MemoryNote.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("projectID", .blob).indexed().references(Project.databaseTableName, onDelete: .cascade)
                table.column("text", .text).notNull()
                table.column("author", .text).notNull()
                table.column("createdAt", .datetime).notNull()
                table.column("updatedAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("v15: project hooks") { db in
            try db.alter(table: Project.databaseTableName) { table in
                table.add(column: "hooks", .jsonText).notNull().defaults(to: "[]")
            }
        }
        migrator.registerMigration("v16: tracker state") { db in
            try db.alter(table: ProjectTask.databaseTableName) { table in
                table.add(column: "trackerState", .text)
            }
        }
        migrator.registerMigration("v17: project engines") { db in
            try db.alter(table: Project.databaseTableName) { table in
                table.add(column: "engines", .jsonText).notNull().defaults(to: "{}")
            }
        }
        migrator.registerMigration("v18: project rules") { db in
            try db.alter(table: Project.databaseTableName) { table in
                table.add(column: "rules", .jsonText).notNull().defaults(to: "{}")
            }
        }
        migrator.registerMigration("v19: cached tokens") { db in
            try db.alter(table: UsageRecord.databaseTableName) { table in
                table.add(column: "cachedTokens", .integer).notNull().defaults(to: 0)
            }
        }
        // Items whose task was deleted in AI Studio: the next sync would bring them back while they stay open.
        migrator.registerMigration("v20: dismissed items") { db in
            try db.create(table: "dismissedItem") { table in
                table.column("sourceID", .text).notNull()
                table.column("reference", .text).notNull()
                table.column("at", .datetime).notNull()
                table.primaryKey(["sourceID", "reference"])
            }
        }
        migrator.registerMigration("v21: automations on a schedule") { db in
            // Automations are scenarios on a schedule or from Shortcuts now (the user, 2026-12-11): commit and
            // calendar triggers, the interval and the daily limit are gone.
            try db.execute(sql: "DELETE FROM automation WHERE json_type(\"trigger\", '$.daily') IS NULL AND json_type(\"trigger\", '$.shortcut') IS NULL")
            try db.alter(table: Automation.databaseTableName) { table in
                table.drop(column: "dailyLimit")
                table.drop(column: "lastCommit")
            }
        }
        migrator.registerMigration("v22: role skills") { db in
            try db.alter(table: Project.databaseTableName) { table in
                table.add(column: "roleSkills", .jsonText).notNull().defaults(to: "{}")
            }
        }
        migrator.registerMigration("v23: tasks in worktrees") { db in
            try db.alter(table: Project.databaseTableName) { table in
                table.add(column: "worktrees", .boolean).notNull().defaults(to: false)
            }
        }
        migrator.registerMigration("v24: server jobs") { db in
            try db.create(table: ServerJob.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("name", .text).notNull()
                table.column("projectID", .blob)
                table.column("server", .text).notNull()
                table.column("login", .jsonText)
                table.column("folder", .text).notNull()
                table.column("runAt", .datetime).notNull()
                table.column("deploy", .text).notNull()
                table.column("check", .text).notNull()
                table.column("rollback", .text).notNull()
                table.column("checkTries", .integer).notNull()
                table.column("checkWait", .integer).notNull()
                table.column("limitMinutes", .integer).notNull()
                table.column("scheduler", .text)
                table.column("state", .text).notNull()
                table.column("startedAt", .datetime)
                table.column("finishedAt", .datetime)
                table.column("log", .text).notNull()
                table.column("checkedAt", .datetime)
                table.column("problem", .text)
                table.column("createdAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("v25: cache writes") { db in
            try db.alter(table: UsageRecord.databaseTableName) { table in
                table.add(column: "cacheWriteTokens", .integer).notNull().defaults(to: 0)
            }
        }
        migrator.registerMigration("v26: teams of people") { db in
            try db.alter(table: Project.databaseTableName) { table in
                table.add(column: "peopleTeams", .jsonText).notNull().defaults(to: "[]")
            }
        }
        migrator.registerMigration("v27: guessed spend") { db in
            try db.alter(table: UsageRecord.databaseTableName) { table in
                table.add(column: "estimated", .boolean).notNull().defaults(to: false)
            }
        }
        migrator.registerMigration("v28: tracker items of my own") { db in
            try db.alter(table: ProjectTask.databaseTableName) { table in
                table.add(column: "trackerMine", .boolean)
            }
        }
        migrator.registerMigration("v29: titles of our own") { db in
            try db.alter(table: ProjectTask.databaseTableName) { table in
                table.add(column: "trackerTitle", .text)
                table.add(column: "trackerDetails", .text)
            }
        }
        migrator.registerMigration("v30: history search") { db in
            try HistorySearch.migrate(db)
        }
        migrator.registerMigration("v31: automations' files") { db in
            try db.alter(table: Automation.databaseTableName) { table in
                table.add(column: "files", .jsonText).notNull().defaults(to: "[]")
            }
        }
        migrator.registerMigration("v32: project packs") { db in
            try db.alter(table: Project.databaseTableName) { table in
                table.add(column: "packs", .jsonText).notNull().defaults(to: "[]")
            }
        }
        migrator.registerMigration("v33: calls' topics and hints") { db in
            try db.alter(table: Meeting.databaseTableName) { table in
                table.add(column: "topic", .text).notNull().defaults(to: "")
                table.add(column: "hints", .jsonText).notNull().defaults(to: "[]")
            }
        }
        migrator.registerMigration("v34: explicit answer feedback") { db in
            try db.execute(sql: """
                CREATE TABLE answerFeedback (
                    entryID BLOB PRIMARY KEY NOT NULL REFERENCES taskEntry(id) ON DELETE CASCADE,
                    outcome TEXT NOT NULL CHECK(outcome IN ('accepted', 'rework'))
                )
                """)
        }
        migrator.registerMigration("v35: track history edits") { db in
            try db.execute(sql: """
                ALTER TABLE taskEntry ADD COLUMN revision INTEGER NOT NULL DEFAULT 0;
                CREATE TRIGGER taskEntryEdited AFTER UPDATE OF kind, at ON taskEntry
                WHEN NEW.kind IS NOT OLD.kind OR NEW.at IS NOT OLD.at
                BEGIN
                    UPDATE taskEntry SET revision = revision + 1 WHERE id = NEW.id;
                END;
                """)
        }
        migrator.registerMigration("v36: project task dependencies") { db in
            try db.execute(sql: """
                CREATE TABLE taskDependency (
                    taskID BLOB NOT NULL REFERENCES task(id) ON DELETE CASCADE,
                    prerequisite BLOB NOT NULL REFERENCES task(id) ON DELETE CASCADE,
                    PRIMARY KEY (taskID, prerequisite),
                    CHECK (taskID != prerequisite)
                );
                CREATE INDEX taskDependencyReverse ON taskDependency(prerequisite);
                """)
        }
        migrator.registerMigration("v37: lead-created subtasks") { db in
            try db.execute(sql: "ALTER TABLE task ADD COLUMN createdByLead TEXT")
        }
        migrator.registerMigration("v38: interrupted task prompts") { db in
            try db.execute(sql: """
                CREATE TABLE pendingPrompt (
                    taskID BLOB PRIMARY KEY NOT NULL REFERENCES task(id) ON DELETE CASCADE,
                    prompt TEXT NOT NULL
                )
                """)
        }
        migrator.registerMigration("v39: interrupted messages and attachments") { db in
            try db.execute(sql: "ALTER TABLE pendingPrompt ADD COLUMN draft BLOB")
        }
        migrator.registerMigration("v40: server job preflight") { db in
            try db.execute(sql: "ALTER TABLE serverJob ADD COLUMN preflight TEXT NOT NULL DEFAULT ''")
        }
        migrator.registerMigration("v41: GitLab release snapshots") { db in
            try db.execute(sql: "ALTER TABLE serverJob ADD COLUMN release BLOB")
        }
        migrator.registerMigration("v42: server job timing") { db in
            try db.execute(sql: "ALTER TABLE serverJob ADD COLUMN timing BLOB")
        }
        migrator.registerMigration("v43: server credential references") { db in
            try db.execute(sql: "ALTER TABLE serverJob ADD COLUMN credentialFile TEXT")
        }
        migrator.registerMigration("v44: task queues") { db in
            try db.execute(sql: """
                CREATE TABLE taskQueue (
                    taskID BLOB PRIMARY KEY NOT NULL REFERENCES task(id) ON DELETE CASCADE,
                    payload BLOB NOT NULL
                )
                """)
        }
        migrator.registerMigration("v45: task progress") { db in
            try db.execute(sql: """
                CREATE TABLE taskJournal (
                    id BLOB PRIMARY KEY NOT NULL,
                    taskID BLOB NOT NULL REFERENCES task(id) ON DELETE CASCADE,
                    started DATETIME NOT NULL,
                    payload BLOB NOT NULL
                );
                CREATE INDEX taskJournalTask ON taskJournal(taskID, started DESC);
                """)
        }
        migrator.registerMigration("v46: task cascades") { db in
            try db.execute(sql: """
                CREATE TABLE taskCascade (
                    id BLOB PRIMARY KEY NOT NULL,
                    root BLOB NOT NULL REFERENCES task(id) ON DELETE CASCADE,
                    revision INTEGER NOT NULL,
                    active INTEGER NOT NULL,
                    payload BLOB NOT NULL
                );
                CREATE UNIQUE INDEX activeCascade ON taskCascade(root) WHERE active = 1;
                CREATE TABLE cascadeTemplate (
                    project BLOB NOT NULL REFERENCES project(id) ON DELETE CASCADE,
                    name TEXT NOT NULL, payload BLOB NOT NULL,
                    PRIMARY KEY(project, name)
                );
                """)
        }
        return migrator
    }
}
