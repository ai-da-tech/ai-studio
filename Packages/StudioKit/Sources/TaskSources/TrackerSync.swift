import AgentKit
import Foundation
import Secrets
import Store

/// A comment on a tracker's item.
public struct TrackerComment: Sendable, Equatable {
    public let id: String
    public let author: String
    public let body: String
    /// When it was written, as the tracker says; the task's history shows that time, not when AI Studio read it.
    public var created: Date?
    /// The author's id in the tracker, to tell the user's own comments by (`TrackerAccount.wrote`).
    public var authorID: String?

    public init(id: String, author: String, body: String, created: Date? = nil, authorID: String? = nil) {
        self.id = id
        self.author = author
        self.body = body
        self.created = created
        self.authorID = authorID
    }

    /// A day as trackers write a due date: `2026-12-20`, or a full time.
    static func day(_ value: Any?) -> Date? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        if text.count == 10 {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter.date(from: text)
        }
        return date(text)
    }

    /// A tracker's time: ISO 8601 with or without fractions, with `Z`, `+03:00` or Jira's `+0300`.
    static func date(_ value: Any?) -> Date? {
        guard var text = (value as? String)?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        // "2026-12-11 10:15:30" as some servers write it.
        if text.count > 10, text[text.index(text.startIndex, offsetBy: 10)] == " " { text.replaceSubrange(text.index(text.startIndex, offsetBy: 10)...text.index(text.startIndex, offsetBy: 10), with: "T") }
        // Jira writes the zone without a colon: +0300 → +03:00.
        if let match = text.firstMatch(of: /([+-]\d{2})(\d{2})$/) { text = String(text[..<match.range.lowerBound]) + "\(match.1):\(match.2)" }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    /// AI Studio's own reports end so; they aren't brought back as the tracker's comments.
    static let signature = "— AI Studio"
    var isOurs: Bool { body.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(Self.signature) }
}

/// The account a source reads its tracker with — the user's own, as a rule: a comment it wrote is the user's, not
/// news for them.
struct TrackerAccount: Sendable, Equatable {
    var id: String?
    var name: String?

    init?(id: Any?, name: Any?) {
        self.id = (id as? String) ?? (id as? Int).map(String.init)
        self.name = (name as? String).flatMap { $0.isEmpty ? nil : $0 }
        if self.id == nil, self.name == nil { return nil }
    }

    /// By the ids where the tracker gives both, else by the name.
    func wrote(_ comment: TrackerComment) -> Bool {
        if let id, let author = comment.authorID { return id == author }
        guard let name, !comment.author.isEmpty else { return false }
        return name.caseInsensitiveCompare(comment.author) == .orderedSame
    }
}

/// A file attached to a tracker's item.
public struct TrackerAttachment: Sendable, Equatable {
    static func names(_ value: Any?) -> [String] {
        let files = value as? [[String: Any]] ?? []
        return files.prefix(30).compactMap { file in
            guard (file["file_size"] as? Int ?? file["size"] as? Int ?? 0) <= 20_000_000 else { return nil }
            return file["filename"] as? String
        }
    }

    static func safeName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\\")
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    public let name: String
    public let data: Data

    public init(name: String, data: Data) {
        self.name = name
        self.data = data
    }

    /// The files a text shows by name, as Jira writes a picture in a comment or a description: `[media: name.png]`,
    /// `!name.png!` or `!name.png|width=…!`.
    public static func shown(in text: String) -> [String] {
        var names: [String] = []
        for match in text.matches(of: /\[media: ([^\]\n]+)\]/) { names.append(String(match.1).trimmingCharacters(in: .whitespaces)) }
        for match in text.matches(of: /\[\^([^\]\n]+)\]/) { names.append(String(match.1)) }
        for match in text.matches(of: /!([^!|\n\s][^!|\n]*\.[A-Za-z0-9]{2,5})(?:\|[^!\n]*)?!/) { names.append(String(match.1)) }
        var seen = Set<String>()
        return names.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

/// Two-way sync of one source, off unless turned on: a task's status moves its item along in the tracker. The
/// item's comments come into the task's history either way, as they are only read. Kept per source in user defaults.
public struct TrackerSyncSettings: Equatable, Sendable {
    public var isOn: Bool
    /// The tracker's state or transition a status moves the item to, by name; empty picks one by its name.
    public var states: [TaskStatus: String]
    /// How long, in seconds, a task's status must hold before its item moves: an agent's turn goes running → review
    /// and back each time, and only a status that holds is sent, so the tracker's history and watchers aren't flooded.
    public var settle: Int

    public static let defaultSettle = 90
    public static let settleChoices = [10, 30, 60, 90, 180, 300, 600]

    public init(isOn: Bool = false, states: [TaskStatus: String] = [:], settle: Int = defaultSettle) {
        self.isOn = isOn
        self.states = states
        self.settle = settle
    }

    /// The statuses that move the item; waiting for the user stays in AI Studio.
    public static let statuses: [TaskStatus] = [.queued, .running, .review, .done]

    private static func key(_ source: UUID) -> String { "TrackerSync.\(source.uuidString)" }

    public static func load(for source: UUID, from defaults: UserDefaults = .standard) -> TrackerSyncSettings {
        guard let stored = defaults.dictionary(forKey: key(source)) else { return TrackerSyncSettings() }
        var states: [TaskStatus: String] = [:]
        for status in statuses { if let name = stored[status.rawValue] as? String, !name.isEmpty { states[status] = name } }
        let settle = (stored["settle"] as? Int).map { max($0, 0) } ?? defaultSettle
        return TrackerSyncSettings(isOn: stored["on"] as? Bool ?? false, states: states, settle: settle)
    }

    public func save(for source: UUID, to defaults: UserDefaults = .standard) {
        var stored: [String: Any] = ["on": isOn, "settle": settle]
        for (status, name) in states { stored[status.rawValue] = name }
        defaults.set(stored, forKey: Self.key(source))
    }
}

extension TaskSourceReport {
    /// The status an open item's state in its tracker stands for: the one the source's settings name it for, else
    /// the one its name's words say, else its phase — to do is queued, in progress running. Nil leaves it be.
    public static func status(of item: SourceItem, settings: TrackerSyncSettings = TrackerSyncSettings()) -> TaskStatus? {
        guard item.isOpen else { return nil }
        if let name = item.state?.lowercased(), !name.isEmpty {
            if let named = settings.states.first(where: { $0.value.lowercased() == name })?.key { return named }
            for status in [TaskStatus.review, .running, .queued] where (stateWords[status] ?? []).contains(where: { name.contains($0) }) {
                return status
            }
        }
        switch item.phase {
        case .toDo?: return .queued
        case .inProgress?: return .running
        default: return nil
        }
    }

    /// Whether an item in the tracker's `state` already stands for `status`: then there is nothing to move.
    public static func isAlready(_ status: TaskStatus, state: String?, settings: TrackerSyncSettings = TrackerSyncSettings()) -> Bool {
        guard let state, !state.isEmpty else { return false }
        return Self.status(of: SourceItem(reference: "", title: "", details: "", url: "", isOpen: true, state: state), settings: settings) == status
    }

    /// Words a tracker's state for each status is usually named with, English and Russian.
    static let stateWords: [TaskStatus: [String]] = [
        .queued: ["to do", "todo", "open", "backlog", "reopen", "к выполнению", "открыт", "бэклог"],
        .running: ["in progress", "progress", "doing", "started", "in work", "в работе", "в разработке", "разработк", "выполняется"],
        .review: ["review", "ревью", "провер", "testing", "qa", "тест"],
    ]

    /// The outcome a status moves the item to: the one named in the settings, else the first whose name fits the
    /// status — done picks a finishing one — or nil when none does.
    public static func outcome(for status: TaskStatus, among outcomes: [TrackerOutcome], named: String? = nil) -> TrackerOutcome? {
        if let named, !named.isEmpty {
            return outcomes.first { $0.name.caseInsensitiveCompare(named) == .orderedSame || $0.name.localizedCaseInsensitiveContains(named) }
        }
        if status == .done { return outcomes.first(where: \.isDone) }
        // GitHub and GitLab: back from done is a reopen, whatever status it goes to.
        if let reopen = outcomes.first(where: { $0.id == "reopen" }) { return reopen }
        let words = stateWords[status] ?? []
        return outcomes.first { outcome in !outcome.isDone && words.contains { outcome.name.lowercased().contains($0) } }
    }

    /// Automatic Jira changes must resolve to one exact step or destination.
    static func jiraOutcome(for status: TaskStatus, named name: String?, among outcomes: [TrackerOutcome]) -> TrackerOutcome? {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            let candidates = outcomes.filter { outcome in
                if status == .done { return outcome.isDone }
                let destination = outcome.name.components(separatedBy: " → ").last ?? outcome.name
                return !outcome.isDone && (stateWords[status] ?? []).contains(destination.lowercased())
            }
            return candidates.count == 1 ? candidates[0] : nil
        }
        let exact = outcomes.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        if !exact.isEmpty { return exact.count == 1 ? exact[0] : nil }
        let candidates = outcomes.filter { outcome in
            outcome.name.components(separatedBy: " → ").contains { $0.caseInsensitiveCompare(name) == .orderedSame }
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// Moves the item along for the task's new status; returns the outcome taken, nil when none fits.
    public static func push(_ status: TaskStatus, reference: String, source: TaskSourceConfig, settings: TrackerSyncSettings,
                            expectedState: String? = nil, stillCurrent: @Sendable () async -> Bool = { true },
                            vault: any SecretVault = KeychainVault(), transport: @escaping HTTPTransport = urlSessionTransport,
                            atlassianMCP: URL? = nil, mcpServers: [MCPServerConfig] = []) async throws -> (tracker: String, outcome: TrackerOutcome)? {
        guard settings.isOn, TrackerSyncSettings.statuses.contains(status),
              let writer = try writer(for: source, vault: vault, transport: transport, atlassianMCP: atlassianMCP, mcpServers: mcpServers) else { return nil }
        do {
            let outcomes = try await writer.outcomes(of: reference)
            if case .jira = source.kind {
                // A background refresh can lag behind a change made directly in Jira.
                let reader = try TaskSourceSync.reader(for: source, vault: vault, transport: transport,
                                                       atlassianMCP: atlassianMCP, mcpServers: mcpServers)
                let latest: SourceItem?
                do { latest = try await reader.current(reference) }
                catch { await reader.close(); throw error }
                await reader.close()
                guard let latest, latest.reference == reference, let state = latest.state, !state.isEmpty else {
                    throw TaskSourceError(String(localized: "Could not verify the Jira status. Refresh the issue before syncing."))
                }
                if (status == .done && !latest.isOpen) || (latest.isOpen && isAlready(status, state: state, settings: settings)) {
                    await writer.close()
                    return nil
                }
                guard let expectedState, state == expectedState else {
                    throw TaskSourceError(String(localized: "The tracker status changed while waiting. Review it before syncing again."))
                }
            }
            guard !Task.isCancelled, await stillCurrent() else {
                await writer.close()
                return nil
            }
            let selected: TrackerOutcome?
            if case .jira = source.kind {
                selected = jiraOutcome(for: status, named: settings.states[status], among: outcomes)
            } else {
                selected = outcome(for: status, among: outcomes, named: settings.states[status])
            }
            guard let outcome = selected else {
                // Said, not passed over: the item stays where it is, and the source's settings can name the step.
                let offered = outcomes.map(\.name).joined(separator: ", ")
                throw TaskSourceError("\(writer.trackerName) has no step for “\(status.rawValue)” from \(reference)’s state\(offered.isEmpty ? "" : " — it offers: \(offered)"). Name the step for this status in the source’s settings.")
            }
            try await writer.report(reference, comment: "", outcome: outcome)
            await writer.close()
            return (writer.trackerName, outcome)
        } catch {
            await writer.close()
            throw error
        }
    }
}

extension TaskSourceSync {
    /// Include files listed only on the issue, as well as media in its description and comments.
    @discardableResult
    static func syncAttachments(with reader: any ItemReader, source: TaskSourceConfig, project: Project.ID, tasks: TaskStore,
                                listed: [String: [String]], folder: @Sendable (UUID) -> URL) async -> String? {
        let open: [String: ProjectTask]
        do { open = try tasks.tasks(from: source.id, in: project) }
        catch { return error.localizedDescription }
        var failure: String?
        let manager = FileManager.default
        for (reference, task) in open where task.status != .done {
            var text = task.details
            for entry in (try? tasks.entries(of: task.id)) ?? [] {
                if case .trackerComment(_, _, let body) = entry.kind { text += "\n" + body }
            }
            let shown = Set((TrackerAttachment.shown(in: text) + (listed[reference] ?? [])).filter(TrackerAttachment.safeName))
            let place = folder(task.id)
            let missing = shown.filter { !manager.fileExists(atPath: place.appending(path: $0).path(percentEncoded: false)) }
            guard !missing.isEmpty else { continue }
            do {
                let files = try await reader.attachments(of: reference, matching: missing)
                guard !files.isEmpty else { continue }
                try manager.createDirectory(at: place, withIntermediateDirectories: true)
                for file in files where missing.contains(file.name) && file.data.count <= 20_000_000 {
                    do { try file.data.write(to: place.appending(path: file.name), options: .withoutOverwriting) }
                    catch CocoaError.fileWriteFileExists { continue }
                    catch { failure = "\(reference) — \(file.name) — \(error.localizedDescription)" }
                }
            } catch { failure = "\(reference) — \(error.localizedDescription)" }
        }
        return failure
    }

    /// Brings new comments of the source's open items into their tasks' histories, each once; AI Studio's own
    /// reports are left out.
    static func syncComments(with reader: any ItemReader, source: TaskSourceConfig, project: Project.ID, tasks: TaskStore) async throws -> Int {
        try await newComments(with: reader, source: source, project: project, tasks: tasks).values.reduce(0, +)
    }

    /// The same, saying which tasks got new comments and how many. The user's own comments, written in the tracker
    /// with the account the source reads with, go into the history too but are no news (the user, 2026-12-16).
    /// A done task still on the Kanban is read too (the user, 2026-12-15: a comment on it must not go unseen): its
    /// comments mark it, and only the tracker's status or the item given back to the user reopen it.
    static func newComments(with reader: any ItemReader, source: TaskSourceConfig, project: Project.ID, tasks: TaskStore,
                            watchesDone: TimeInterval = KanbanSettings.watchesDone(), now: Date = .now) async throws -> [UUID: Int] {
        var added: [UUID: Int] = [:]
        // Who the account is, asked once, at the first comment not seen before.
        var account: TrackerAccount??
        for (reference, task) in try tasks.tasks(from: source.id, in: project)
        where task.status != .done || now.timeIntervalSince(task.updatedAt) < watchesDone {
            var known: [String: TaskEntry] = [:]
            for entry in try tasks.entries(of: task.id) {
                if case .trackerComment(let id, _, _) = entry.kind { known[id] = entry }
            }
            let comments: [TrackerComment]
            do { comments = try await reader.comments(of: reference) }
            catch {
                try Task.checkCancellation()
                continue
            }
            for comment in comments where !comment.isOurs {
                if let entry = known[comment.id] {
                    // Read before its time was taken: put at the tracker's time.
                    if let created = comment.created, abs(entry.at.timeIntervalSince(created)) > 1 { try tasks.retime(entry.id, at: created) }
                    // Edited in the tracker, or read better since (Jira's bold around code): the text as it is now.
                    let now = TaskEntry.Kind.trackerComment(id: comment.id, author: comment.author, text: comment.body)
                    if entry.kind != now { try tasks.rewrite(entry.id, as: now) }
                    continue
                }
                try tasks.append(TaskEntry(taskID: task.id, kind: .trackerComment(id: comment.id, author: comment.author, text: comment.body),
                                           at: comment.created ?? .now))
                if account == nil { account = .some(await reader.account()) }
                if account??.wrote(comment) == true { continue }
                added[task.id, default: 0] += 1
            }
        }
        return added
    }
}

// MARK: Each tracker's comments

extension GitHubIssues {
    func comments(of reference: String) async throws -> [TrackerComment] {
        try await api.comments(of: reference)
    }

    func account() async -> TrackerAccount? { await api.account() }
}

extension GitHubPullRequests {
    func comments(of reference: String) async throws -> [TrackerComment] {
        try await api.comments(of: reference)
    }

    func account() async -> TrackerAccount? { await api.account() }
}

extension GitHubAPI {
    /// The token's user; nil without a token.
    func account() async -> TrackerAccount? {
        guard let user = try? await get("user") as? [String: Any] else { return nil }
        return TrackerAccount(id: user["id"], name: user["login"])
    }

    /// An issue's or pull request's conversation comments.
    func comments(of reference: String) async throws -> [TrackerComment] {
        guard let number = number(in: reference) else { return [] }
        let list = try await get("repos/\(repository)/issues/\(number)/comments", query: [URLQueryItem(name: "per_page", value: "100")]) as? [[String: Any]] ?? []
        return list.compactMap { comment in
            guard let id = comment["id"] as? Int, let body = comment["body"] as? String else { return nil }
            let user = comment["user"] as? [String: Any]
            return TrackerComment(id: String(id), author: user?["login"] as? String ?? "", body: body,
                                  created: TrackerComment.date(comment["created_at"]), authorID: (user?["id"] as? Int).map(String.init))
        }
    }
}

extension GitLabIssues {
    func comments(of reference: String) async throws -> [TrackerComment] { try await api.notes(of: reference, kind: "issues") }
    func account() async -> TrackerAccount? { await api.account() }
}

extension GitLabMergeRequests {
    func comments(of reference: String) async throws -> [TrackerComment] { try await api.notes(of: reference, kind: "merge_requests") }
    func account() async -> TrackerAccount? { await api.account() }
}

extension GitLabAPI {
    /// The token's user; nil without a token.
    func account() async -> TrackerAccount? {
        guard let user = try? await client.get("user") as? [String: Any] else { return nil }
        return TrackerAccount(id: user["id"], name: user["username"])
    }

    /// People's notes, oldest first; GitLab's own system notes ("changed the description") left out.
    func notes(of reference: String, kind: String) async throws -> [TrackerComment] {
        guard let iid = Self.iid(in: reference) else { return [] }
        let list = try await client.get(path("\(kind)/\(iid)/notes"), query: [URLQueryItem(name: "sort", value: "asc"), URLQueryItem(name: "per_page", value: "100")]) as? [[String: Any]] ?? []
        return list.compactMap { note in
            guard note["system"] as? Bool != true, let id = note["id"] as? Int, let body = note["body"] as? String else { return nil }
            let author = note["author"] as? [String: Any]
            return TrackerComment(id: String(id), author: author?["username"] as? String ?? "", body: body,
                                  created: TrackerComment.date(note["created_at"]), authorID: (author?["id"] as? Int).map(String.init))
        }
    }
}

extension LinearIssues {
    func comments(of reference: String) async throws -> [TrackerComment] {
        let data = try await query("query($id: String!) { issue(id: $id) { comments(first: 100) { nodes { id body createdAt user { id name } } } } }", ["id": reference])
        let nodes = (((data["issue"] as? [String: Any])?["comments"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
        return nodes.compactMap { node in
            guard let id = node["id"] as? String, let body = node["body"] as? String else { return nil }
            let user = node["user"] as? [String: Any]
            return TrackerComment(id: id, author: user?["name"] as? String ?? "", body: body,
                                  created: TrackerComment.date(node["createdAt"]), authorID: user?["id"] as? String)
        }
    }

    /// The API key's user.
    func account() async -> TrackerAccount? {
        guard let viewer = try? await query("query { viewer { id name } }", [:])["viewer"] as? [String: Any] else { return nil }
        return TrackerAccount(id: viewer["id"], name: viewer["name"])
    }
}

extension JiraIssues {
    func comments(of reference: String) async throws -> [TrackerComment] {
        let found = try await client.get("rest/api/3/issue/\(reference)/comment", query: [URLQueryItem(name: "maxResults", value: "100")]) as? [String: Any]
        return (found?["comments"] as? [[String: Any]] ?? []).compactMap { comment in
            guard let id = comment["id"] as? String else { return nil }
            let author = comment["author"] as? [String: Any]
            return TrackerComment(id: id, author: author?["displayName"] as? String ?? "",
                                  body: Self.plainText(comment["body"]).trimmingCharacters(in: .whitespacesAndNewlines),
                                  created: TrackerComment.date(comment["created"]), authorID: author.flatMap(JiraPerson.init)?.id)
        }
    }

    func account() async -> TrackerAccount? {
        await myself().flatMap { TrackerAccount(id: $0.id, name: $0.name) }
    }
}

extension JiraIssues {
    /// The issue's attachments, each downloaded from Jira with the source's account.
    func attachments(of reference: String, matching names: Set<String>?) async throws -> [TrackerAttachment] {
        let issue = try await client.get("rest/api/3/issue/\(reference)", query: [URLQueryItem(name: "fields", value: "attachment")]) as? [String: Any]
        let listed = (issue?["fields"] as? [String: Any])?["attachment"] as? [[String: Any]] ?? []
        var files: [TrackerAttachment] = []
        for attachment in listed.prefix(30) {
            guard let name = attachment["filename"] as? String, names?.contains(name) != false,
                  let content = attachment["content"] as? String, let url = URL(string: content),
                  url.scheme == site.scheme, url.host() == site.host(), url.port == site.port,
                  (attachment["size"] as? Int ?? 0) <= 20_000_000 else { continue }
            files.append(TrackerAttachment(name: name, data: try await client.download(url)))
        }
        return files
    }
}

extension JiraMCPIssues {
    /// The issue's attachments through atlassian-mcp's `jira_download_attachments`.
    func attachments(of reference: String, matching names: Set<String>?) async throws -> [TrackerAttachment] {
        guard let files else { return [] }
        return try await files("jira_download_attachments", .object(["issue_key": .string(reference)])).map {
            TrackerAttachment(name: $0.name, data: $0.data)
        }
    }

    func comments(of reference: String) async throws -> [TrackerComment] {
        let result = try await call("jira_get_issue", .object([
            "issue_key": .string(reference), "fields": .string("comment"), "comment_limit": .number(100),
        ]))
        guard !result.isError else { throw TaskSourceError("atlassian-mcp: " + result.content) }
        let issue = try JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [String: Any]
        let comments: [TrackerComment] = (issue?["comments"] as? [[String: Any]] ?? []).compactMap { comment in
            guard let id = comment["id"] as? String, !id.isEmpty else { return nil }
            let author = comment["author"] as? [String: Any]
            return TrackerComment(id: id, author: author?["display_name"] as? String ?? "",
                                  body: (comment["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                                  created: TrackerComment.date(comment["created"]), authorID: author.flatMap(JiraPerson.init)?.id)
        }
        // MCP can double the mention prefix and restart numbering at every list item.
        // Keep its issue filter, order and author IDs. Only replace bodies for the same IDs.
        guard let originalComments, comments.contains(where: {
            $0.body.contains("@@") || $0.body.contains("\n\n") || $0.body.hasPrefix("1. ")
        }) else { return comments }
        try Task.checkCancellation()
        let originals: [TrackerComment]
        do { originals = try await originalComments(reference) }
        catch {
            try Task.checkCancellation()
            return comments
        }
        let bodies = Dictionary(originals.map { ($0.id, $0.body) }, uniquingKeysWith: { _, latest in latest })
        return comments.map { comment in
            guard let body = bodies[comment.id], !body.isEmpty else { return comment }
            return TrackerComment(id: comment.id, author: comment.author, body: body,
                                  created: comment.created, authorID: comment.authorID)
        }
    }

    func account() async -> TrackerAccount? {
        await myself().flatMap { TrackerAccount(id: $0.id, name: $0.name) }
    }
}

// MARK: Creating items

/// A reader whose tracker can take a new item: GitHub and GitLab issues, Linear, Jira.
protocol ItemCreator: ItemReader {
    /// Creates the item, under `parent`'s item where the tracker has sub-items, with the choices it takes; returns
    /// its reference.
    func create(title: String, details: String, parent: String?, choices: CreateChoices) async throws -> String
}

extension TaskSourceConfig {
    /// The tracker's name, as a comment from it is said to come: Jira, GitHub, Linear.
    public var trackerName: String {
        switch kind {
        case .githubIssues, .githubPullRequests, .githubFailingCI, .githubProject: "GitHub"
        case .gitlabIssues, .gitlabMergeRequests: "GitLab"
        case .linear: "Linear"
        case .jira: "Jira"
        case .youTrack: "YouTrack"
        case .openProject: "OpenProject"
        case .redmine: "Redmine"
        }
    }

    /// Where its items live, for a menu: `owner/repo`, a Linear team, a Jira site.
    public var place: String {
        switch kind {
        case .githubIssues(let repository): "GitHub · \(repository)"
        case .githubPullRequests(let repository, _), .githubFailingCI(let repository, _): "GitHub · \(repository)"
        case .linear(let team): "Linear · \(team)"
        case .jira(let site, _, let jql): "Jira · " + (JiraIssues.project(in: jql) ?? URL(string: site)?.host() ?? site)
        case .gitlabIssues(_, let project), .gitlabMergeRequests(_, let project): "GitLab · \(project)"
        case .githubProject(let owner, let number): "GitHub · \(owner) #\(number)"
        case .youTrack(let server, _): "YouTrack · " + Self.host(server)
        case .openProject(let server, let project): "OpenProject · " + (project.isEmpty ? Self.host(server) : project)
        case .redmine(let server, let project): "Redmine · " + (project.isEmpty ? Self.host(server) : project)
        }
    }

    /// The Jira project its JQL names, suggested first for an issue made from AI Studio.
    public var jiraProject: String? {
        if case .jira(_, _, let jql) = kind { JiraIssues.project(in: jql) } else { nil }
    }

    /// Whether AI Studio can create the source's items: issues, not pull requests, merge requests or CI runs.
    public var createsItems: Bool {
        switch kind {
        case .githubIssues, .gitlabIssues, .linear, .jira: true
        case .githubPullRequests, .githubFailingCI, .gitlabMergeRequests: false
        case .githubProject, .youTrack, .openProject, .redmine: false
        }
    }
}

extension TaskSourceSync {
    /// Creates an item for a task of AI Studio's own in the source's tracker — under its parent's item, where the
    /// parent has one there — and ties the task to it, so it syncs from then on; its history says where it went.
    /// `choices` are Jira's project, issue type and assignee; other trackers take none.
    @discardableResult
    public static func create(
        _ task: ProjectTask, in source: TaskSourceConfig, tasks: TaskStore,
        vault: any SecretVault = KeychainVault(), transport: @escaping HTTPTransport = urlSessionTransport,
        mcpServers: [MCPServerConfig] = [], choices: CreateChoices = CreateChoices()
    ) async throws -> ProjectTask {
        // Jira's through its REST API: atlassian-mcp has no tool that creates issues.
        let reader = try reader(for: source, vault: vault, transport: transport, atlassianMCP: nil, mcpServers: mcpServers)
        guard let creator = reader as? any ItemCreator else {
            throw TaskSourceError("This source can’t create items; pick a source of issues.")
        }
        var parent: String?
        if let parentID = task.parentID, let parentTask = try tasks.task(parentID),
           case .item(let parentSource, let reference, _) = parentTask.source, parentSource == source.id {
            parent = reference
        }
        let reference = try await creator.create(title: task.title, details: task.details, parent: parent, choices: choices)
        let item = try await creator.current(reference)
        // The details as the tracker gives them back, so the next sync has nothing to change.
        try tasks.link(task.id, to: source.id, reference: reference, url: item?.url ?? "", details: item?.details ?? task.details,
                       tracker: source.tracker, assignee: choices.assignee?.name)
        return try tasks.task(task.id) ?? task
    }
}

extension GitHubIssues: ItemCreator {
    func create(title: String, details: String, parent: String?, choices: CreateChoices) async throws -> String {
        let issue = try await api.client.post("repos/\(api.repository)/issues", body: ["title": title, "body": details]) as? [String: Any]
        guard let created = issue?["number"] as? Int, let id = issue?["id"] as? Int else {
            throw TaskSourceError("GitHub didn’t say which issue it created.")
        }
        // Sub-issues take the new issue's id, not its number.
        if let parent, let parentNumber = number(in: parent) {
            _ = try await api.client.post("repos/\(api.repository)/issues/\(parentNumber)/sub_issues", body: ["sub_issue_id": id])
        }
        return "\(api.repository)#\(created)"
    }
}

extension GitLabIssues: ItemCreator {
    /// GitLab's issues have no sub-issues over this API; a child says whose part it is.
    func create(title: String, details: String, parent: String?, choices: CreateChoices) async throws -> String {
        var description = details
        if let parent, let iid = GitLabAPI.iid(in: parent) { description += (description.isEmpty ? "" : "\n\n") + "Part of #\(iid)" }
        let issue = try await api.client.post(api.path("issues"), body: ["title": title, "description": description]) as? [String: Any]
        guard let iid = issue?["iid"] as? Int else { throw TaskSourceError("GitLab didn’t say which issue it created.") }
        return "\(api.project)#\(iid)"
    }
}

extension LinearIssues: ItemCreator {
    func create(title: String, details: String, parent: String?, choices: CreateChoices) async throws -> String {
        let teams = try await query("query($key: String!) { teams(filter: { key: { eq: $key } }) { nodes { id } } }", ["key": team])
        guard let teamID = ((teams["teams"] as? [String: Any])?["nodes"] as? [[String: Any]])?.first?["id"] as? String else {
            throw TaskSourceError("Linear has no team “\(team)”.")
        }
        var input: [String: Any] = ["teamId": teamID, "title": title, "description": details]
        if let parent {
            let found = try await query("query($id: String!) { issue(id: $id) { id } }", ["id": parent])
            if let id = (found["issue"] as? [String: Any])?["id"] as? String { input["parentId"] = id }
        }
        let created = try await query("mutation($input: IssueCreateInput!) { issueCreate(input: $input) { issue { identifier } } }", ["input": input])
        guard let identifier = ((created["issueCreate"] as? [String: Any])?["issue"] as? [String: Any])?["identifier"] as? String else {
            throw TaskSourceError("Linear didn’t say which issue it created.")
        }
        return identifier
    }
}

extension JiraIssues: ItemCreator {
    /// In the project chosen, else the one the source's JQL names, else the parent's; a child is a sub-task of its
    /// parent; of the type chosen, else a Task; given to the person chosen, else to nobody.
    func create(title: String, details: String, parent: String?, choices: CreateChoices) async throws -> String {
        guard let project = choices.project ?? Self.project(in: jql) ?? parent.flatMap({ $0.split(separator: "-").first.map(String.init) }) else {
            throw TaskSourceError("Name the Jira project in the source’s JQL, as “project = KEY”, to create issues there.")
        }
        let types = try await client.get("rest/api/3/issue/createmeta/\(project)/issuetypes") as? [String: Any]
        let list = (types?["issueTypes"] as? [[String: Any]]) ?? (types?["values"] as? [[String: Any]]) ?? []
        let type: [String: Any]? = parent != nil
            ? list.first { $0["subtask"] as? Bool == true }
            : choices.type.flatMap { chosen in list.first { $0["id"] as? String == chosen.id } }
                ?? JiraChoices.plainType(in: list)
        var fields: [String: Any] = [
            "project": ["key": project], "summary": title,
            "issuetype": (type?["id"] as? String).map { ["id": $0] } ?? ["name": "Task"],
        ]
        if !details.isEmpty { fields["description"] = JiraRESTWriter.document(details) }
        if let parent, type != nil { fields["parent"] = ["key": parent] }
        if let assignee = choices.assignee { fields["assignee"] = ["accountId": assignee.id] }
        let created = try await client.post("rest/api/3/issue", body: ["fields": fields]) as? [String: Any]
        guard let key = created?["key"] as? String else { throw TaskSourceError("Jira didn’t say which issue it created.") }
        return key
    }

    /// The project key in `project = KEY`, `project = "KEY"` or `project in (KEY, …)`.
    static func project(in jql: String) -> String? {
        let pattern = /(?i)project\s*(?:=|in\s*\()\s*"?([A-Za-z][A-Za-z0-9_]*)/
        return (try? pattern.firstMatch(in: jql)).map { String($0.output.1).uppercased() }
    }
}
