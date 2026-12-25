import AgentKit
import Environments
import Providers
import Store
import StudioArt
import SwiftUI

/// The chats outside projects: kept in the database, each with its conversation, which picks up where it
/// stopped after a relaunch.
@MainActor
@Observable
final class ChatList {
    private(set) var chats: [Chat] = []
    private(set) var turns: [Chat.ID: [ChatTurn]] = [:]
    private(set) var errorMessage: String?
    private let store: ChatStore?
    /// Where chats' spend goes.
    var usage: UsageStore?
    private var sessions: [Chat.ID: AgentSession] = [:]
    @ObservationIgnored private var historyReaders: [Chat.ID: Int] = [:]

    /// What a chat is called until its first question names it.
    static var untitled: String { String(localized: "New Chat") }

    init(store: ChatStore?) {
        self.store = store
        guard let store else { return }
        Task { [weak self] in
            do {
                var indexed = false
                for try await chats in store.changes() {
                    self?.chats = chats
                    // Chats kept before Spotlight knew them go in once a launch.
                    if !indexed {
                        indexed = true
                        for chat in chats { self?.reindex(chat.id) }
                    }
                }
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func chat(_ id: Chat.ID) -> Chat? {
        chats.first { $0.id == id }
    }

    /// A chat to write in: an untouched one if there is, else a new one.
    func newChat() -> Chat? {
        if let empty = chats.first(where: { $0.title == Self.untitled && (turns[$0.id] ?? (try? store?.turns(of: $0.id)))?.isEmpty == true && sessions[$0.id]?.turns.isEmpty != false }) {
            return empty
        }
        return perform { try $0.add(Chat(title: Self.untitled)) }
    }

    /// A new chat with `agentID` asked `question` at once, as an automation's run is.
    func startAutomation(title: String, agentID: String, question: String, report: URL?) -> Chat? {
        guard let chat = perform({ try $0.add(Chat(title: title, agentID: agentID)) }) else { return nil }
        let session = session(for: chat)
        session.automationReport = report
        session.ask(question, automation: true)
        return chat
    }

    /// The chat's first answer, for the feed.
    func automationAnswer(of id: Chat.ID) -> String? {
        guard let turn = (perform { try $0.turns(of: id) })?.first else { return sessions[id]?.turns.first?.transcript.text }
        return turn.error.map { "⚠︎ " + $0 } ?? turn.answer
    }

    /// Keeps a question asked outside the window, through Siri or Shortcuts, as a chat to carry on here.
    func record(question: String, reply: QuickAsk.Reply) {
        guard let chat = perform({ try $0.add(Chat(title: Chat.title(from: question))) }) else { return }
        perform { try $0.append(ChatTurn(chatID: chat.id, agentID: AgentProfile.general.id, prompt: question, answer: reply.answer, steps: reply.steps, error: reply.error)) }
        reindex(chat.id)
    }

    /// Puts the chat into Spotlight as it is now.
    private func reindex(_ id: Chat.ID) {
        guard let chat = perform({ try $0.chat(id) }) ?? nil, chat.title != Self.untitled else { return }
        ChatSpotlight.index(chat, turns: (perform { try $0.turns(of: id) }) ?? [])
    }

    func remove(_ chat: Chat) {
        ChatSpotlight.remove(chat.id)
        sessions[chat.id]?.discardConversation()
        sessions[chat.id] = nil
        perform { try $0.remove(chat.id) }
    }

    func rename(_ chat: Chat, to title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        var chat = chat
        chat.title = title
        perform { try $0.update(chat) }
        reindex(chat.id)
    }

    func watchTurns(of id: Chat.ID) async {
        guard let store else { return }
        historyReaders[id, default: 0] += 1
        defer {
            historyReaders[id, default: 1] -= 1
            if historyReaders[id] == 0 {
                historyReaders[id] = nil
                turns[id] = nil
            }
        }
        do {
            for try await value in store.turnChanges(of: id) {
                guard !Task.isCancelled else { return }
                turns[id] = value
            }
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    /// The chat's session, made the first time, with the kept conversation for the model to go on from.
    func session(for chat: Chat) -> AgentSession {
        if let session = sessions[chat.id] { return session }
        let agent = Self.agents.first { $0.id == chat.agentID } ?? .general
        let session = AgentSession(agent: agent)
        session.keptSessionsKey = "chat." + chat.id.uuidString
        session.consultants = { StudioAgents.own }
        // @claude, @codex and the agents added on the Agents page work on this Mac, in a folder of the chat's own:
        // they read and write there and ask before anything else.
        let folder = Self.folder(of: chat.id)
        session.place = {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return (LocalHost(), folder.path(percentEncoded: false))
        }
        session.cliPlace = { _, _ in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return (LocalHost(), folder.path(percentEncoded: false), false)
        }
        let kept = (try? store?.turns(of: chat.id)) ?? []
        session.resume(from: kept.flatMap { turn -> [ModelMessage] in
            let answer = turn.error.map { "[The answer stopped: \($0)]" } ?? turn.answer
            return [.user(turn.prompt), ModelMessage(role: .assistant, parts: [.text(answer.isEmpty ? "(no answer)" : answer)])]
        })
        let id = chat.id
        session.onUsage = { [weak self] agentID, provider, model, tokens, estimated in
            try? self?.usage?.record(UsageRecord(chatID: id, agentID: agentID, provider: provider, model: model,
                                                 inputTokens: tokens.input, outputTokens: tokens.output, cachedTokens: tokens.cached, cacheWriteTokens: tokens.cacheWrite,
                                                 estimated: estimated))
        }
        session.onTurnFinished = { [weak self] turn in self?.keep(turn, in: id) }
        sessions[chat.id] = session
        return session
    }

    /// Who may answer in a chat: the built-in agents, then Claude Code, Codex and the agents added on the Agents page.
    static var agents: [AgentProfile] { StudioAgents.available }

    /// Where an external agent works for a chat.
    static func folder(of chat: Chat.ID) -> URL {
        URL.applicationSupportDirectory.appending(path: "AI Studio/Chats/\(chat.uuidString)", directoryHint: .isDirectory)
    }

    func ask(_ question: String, files: [URL] = [], in chat: Chat) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty || !files.isEmpty else { return }
        if chat.title == Self.untitled {
            let first = Chat.title(from: question.isEmpty ? files[0].lastPathComponent : question)
            rename(chat, to: first)
        }
        session(for: chat).ask(question, files: files)
    }

    /// What tells a kept turn from the others: its prompt and its answer.
    struct KeptKey: Hashable {
        let prompt: String
        let answer: String
    }

    /// The question as kept, with the files given with it named after it.
    static func prompt(_ turn: AgentSession.Turn) -> String {
        let names = turn.files.map { "📎 " + $0.lastPathComponent }
        return ([turn.question].filter { !$0.isEmpty } + (names.isEmpty ? [] : [names.joined(separator: "\n")])).joined(separator: "\n\n")
    }

    private func keep(_ turn: AgentSession.Turn, in id: Chat.ID) {
        let steps = turn.transcript.steps.map { $0.subject.isEmpty ? $0.tool : "\($0.tool) \($0.subject)" }
        perform { try $0.append(ChatTurn(chatID: id, agentID: turn.agentID, prompt: Self.prompt(turn), answer: turn.transcript.text, steps: steps, error: turn.errorMessage)) }
        defer { reindex(id) }
        // The agent last asked answers next time too.
        if var chat = chat(id), chat.agentID != turn.agentID {
            chat.agentID = turn.agentID
            perform { try $0.update(chat) }
        }
    }

    @discardableResult
    private func perform<T>(_ action: (ChatStore) throws -> T) -> T? {
        guard let store else {
            errorMessage = String(localized: "AI Studio’s database isn’t open, so chats can’t be kept.")
            return nil
        }
        do {
            let result = try action(store)
            errorMessage = nil
            return result
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
}

/// A chat: its kept turns, then the live one and the composer.
struct ChatPage: View {
    let chat: Chat
    let list: ChatList
    /// Opens a new chat, for `/new`.
    var newChat: (() -> Void)?

    var body: some View {
        let session = list.session(for: chat)
        let id = chat.id
        ChatView(session: session, agents: ChatList.agents, send: { list.ask($0, files: $1, in: chat) },
                 commands: ChatCommandContext(newConversation: newChat, spend: { (try? list.usage?.spend(ofChat: id)) ?? [] }),
                 preview: PreviewPanels.chats) {
            // A turn answered in this session stays where it was drawn; its kept copy isn't shown again above it,
            // so nothing moves when it is kept.
            let live = session.completedKeys
            let saved = list.turns[chat.id] ?? []
            let turns = live.isEmpty ? saved : saved.filter { !live.contains(ChatList.KeptKey(prompt: $0.prompt, answer: $0.answer)) }
            VStack(alignment: .leading, spacing: 20) {
                if turns.isEmpty, session.turnCount == 0 {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Ask anything")
                            .font(.title2.weight(.semibold))
                        Text("A chat outside projects, on this Mac. Agents ask before they act; the chat is kept and picks up where it stopped.")
                            .foregroundStyle(.secondary)
                    }
                }
                KeptChatHistory(turns: turns).equatable()
            }
        }
        .id(chat.id)
        .task(id: chat.id) { await list.watchTurns(of: chat.id) }
        #if DEBUG
        // `-StudioAsk <text>` asks it in the chat opened, for watching an answer come in.
        .task {
            guard let text = UserDefaults.standard.string(forKey: "StudioAsk") else { return }
            try? await Task.sleep(for: .seconds(2))
            list.ask(text, files: [], in: chat)
        }
        #endif
    }
}

/// Keep the measured stack stable while new text streams below the saved conversation.
private struct KeptChatHistory: View, Equatable {
    let turns: [ChatTurn]
    @State private var limit = 0

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.turns == rhs.turns }

    var body: some View {
        let recent = ChatHistoryPage.count(turns) { turn in
            turn.prompt.utf8.count + turn.answer.utf8.count + turn.steps.count * 80
        }
        let visible = max(recent, limit)
        EarlierTurns(count: turns.count, limit: Binding(get: { visible }, set: { limit = $0 }),
                     pageSize: ChatHistoryPage.count(turns.dropLast(visible)) { turn in
                         turn.prompt.utf8.count + turn.answer.utf8.count + turn.steps.count * 80
                     })
        ForEach(turns.suffix(visible)) { turn in
            KeptTurn(agent: turn.agentID, prompt: turn.prompt, answer: turn.answer, steps: turn.steps, error: turn.error)
        }
    }
}
