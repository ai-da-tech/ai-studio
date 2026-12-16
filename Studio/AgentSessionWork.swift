import AgentClients
import AgentKit
import Store
import Foundation

/// The work an agent's program does beside its turns — subagents, workflows, commands left running — shown on the
/// agent map as it goes, the turns it takes by itself when that work comes back, and what the user writes while it
/// works, given to the turn at work (the user, 2026-12-16: nobody could see who worked after a Workflow started, and
/// a message waited in a queue until the turn was over).
extension AgentSession {
    /// Follows a program's background work and its turns of its own until another program takes its place.
    func listen(to session: any CodingAgentSession) {
        let (work, workSink) = AsyncStream.makeStream(of: AgentWorkEvent.self)
        let (turns, turnSink) = AsyncStream.makeStream(of: AsyncStream<AgentUpdate>.self)
        Task {
            await session.onWork { workSink.yield($0) }
            await session.onUnprompted { turnSink.yield($0) }
        }
        let following = Task { [weak self] in
            for await event in work { self?.applyWork(event) }
        }
        let taking = Task { [weak self] in
            for await turn in turns { self?.takeUnprompted(turn, from: session) }
        }
        stopListening = { [weak self] in
            workSink.finish()
            turnSink.finish()
            following.cancel()
            taking.cancel()
            // The program is gone, and what it ran in the background with it.
            guard let self else { return }
            for id in self.workHelpers.values {
                self.helpers.change(id) { helper in
                    guard helper.isRunning else { return }
                    helper.endedAt = .now
                    helper.stopped = true
                }
            }
        }
    }

    func applyWork(_ event: AgentWorkEvent) {
        switch event {
        case .started(let work):
            let kind: AgentHelper.Kind = switch work.kind {
            case .subagent: .subagent
            case .command: .command
            case .workflow: .workflow
            }
            let model = work.model ?? work.agentType ?? ""
            if let id = workHelpers[work.id] {
                helpers.change(id) { helper in
                    helper.kind = kind
                    if !work.title.isEmpty { helper.title = work.title }
                    if !work.prompt.isEmpty { helper.prompt = work.prompt }
                    if !model.isEmpty { helper.model = model }
                }
            } else {
                let id = UUID()
                workHelpers[work.id] = id
                helpers.append(AgentHelper(id: id, kind: kind, title: work.title, prompt: work.prompt, model: model, startedAt: .now))
            }
        case .activity(let workID, let text):
            guard let id = workHelpers[workID] else { return }
            helpers.change(id) { $0.activity = text }
        case .step(let workID, let step):
            guard let id = workHelpers[workID] else { return }
            helpers.change(id) { $0.steps.append(step) }
        case .spent(let workID, let tokens, _):
            guard let id = workHelpers[workID] else { return }
            helpers.change(id) { $0.usage = TokenUsage(input: tokens, output: 0) }
        case .ended(let workID, let outcome, let report):
            guard let id = workHelpers[workID] else { return }
            helpers.change(id) { helper in
                guard helper.isRunning else { return }
                helper.endedAt = .now
                helper.failed = outcome == .failed
                helper.stopped = outcome == .stopped
                helper.activity = nil
                if let report, !report.isEmpty { helper.report = report }
            }
        }
    }

    /// A turn the program took by itself — its subagent or workflow came back — shown as one, with what it says and
    /// does, and kept as the others are.
    func takeUnprompted(_ stream: AsyncStream<AgentUpdate>, from session: any CodingAgentSession) {
        guard (external as AnyObject?) === (session as AnyObject) else {
            Task { for await _ in stream {} }
            return
        }
        // After the user's turn that may still be closing — its last updates read, its end recorded — so the two
        // don't overlap: the stream keeps what comes meanwhile.
        let previous = task
        task = Task {
            await previous?.value
            guard !Task.isCancelled, (external as AnyObject?) === (session as AnyObject) else { return }
            turns.append(Turn(agentID: agent.id, question: "", engine: externalEngine, unprompted: true))
            let index = turns.count - 1
            isRunning = true
            await consumeExternal(stream, in: index, session: session)
            // A question asked meanwhile owns the running state now.
            guard turns.count - 1 == index else {
                onTurnFinished(turns[index])
                return
            }
            isRunning = false
            onTurnFinished(turns[index])
            // A hand-off it made through the bridge goes on, as after a turn the user asked for.
            passOn(finished: !Task.isCancelled)
        }
    }

    /// What AI Studio's own agent takes between its steps.
    func takeInterjections() -> [String] {
        defer { pendingInterjections = [] }
        let taken = pendingInterjections.map { MessageAttachments.prompt($0.text, files: $0.files.map(TaskAttachments.forAgent)) }
        takenInterjections += taken
        return taken
    }

    /// Gives the turn at work what the user wrote: AI Studio's own agent reads it before its next step, an agent's
    /// program — Claude Code, Codex, an ACP agent that queues prompts — in the same way. False when the turn can't
    /// take it (`codex exec`, an agent asking for approval in plan…): it then waits for the turn's end.
    func interject(_ text: String, files: [URL]) async -> Bool {
        guard isRunning, let index = turns.indices.last else { return false }
        let taken: Bool
        if runtimeTurnOpen {
            pendingInterjections.append(Queued(text: text, files: files))
            taken = true
        } else if let external, externalTurnOpen || turns[index].unprompted {
            let message = MessageAttachments.prompt(text, files: files.map(TaskAttachments.forAgent))
            taken = (try? await external.steer(Interjection.text(message))) ?? false
        } else {
            // A program still starting has no turn to take it into: it waits for the turn's end.
            return false
        }
        guard taken, turns.indices.contains(index) else { return false }
        turns[index].added.append(text)
        return true
    }
}

extension TaskWorkspace {
    /// What the user wrote while the task's agent worked, started as a subtask of its own with an agent of the same
    /// role, beside the work under way (the user, 2026-12-16).
    func startSubtask(_ text: String, files: [URL], of task: ProjectTask) {
        let line = text.split(separator: "\n").first.map { String($0.prefix(80)) } ?? ""
        guard let subtask = create(title: line.isEmpty ? String(localized: "Subtask") : line, details: text, parent: task.id) else { return }
        if !files.isEmpty { TaskAttachments.set(files, of: subtask.id) }
        let agent = sessions[task.id]?.agent ?? agents.first { $0.id == task.assignee } ?? agents[0]
        handOff(subtask, to: agent, note: text)
    }
}
