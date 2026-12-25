import AgentClients
import AgentKit
import Orchestration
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
            for await event in work {
                guard !Task.isCancelled else { return }
                self?.applyWork(event)
            }
        }
        let taking = Task { [weak self] in
            for await turn in turns {
                guard !Task.isCancelled else { return }
                self?.takeUnprompted(turn, from: session)
            }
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
        lastActivity = .now
        if let id = workHelpers[event.workID] { helpers.change(id) { $0.lastNewsAt = .now } }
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
        case .workflow(let workID, let progress):
            guard let id = workHelpers[workID] else { return }
            helpers.change(id) { helper in
                helper.workflow = progress
                // Its agents' tokens, where its program gives none of its own.
                let tokens = progress.agents.compactMap(\.tokens).reduce(0, +)
                if tokens > helper.usage.input + helper.usage.output { helper.usage = TokenUsage(input: tokens, output: 0) }
            }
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
        guard !suppressUnprompted, (external as AnyObject?) === (session as AnyObject) else {
            Task { for await _ in stream {} }
            return
        }
        // After the user's turn that may still be closing — its last updates read, its end recorded — so the two
        // don't overlap: the stream keeps what comes meanwhile.
        let previous = task
        let generation = stops
        task = Task {
            await previous?.value
            guard !Task.isCancelled, generation == stops, (external as AnyObject?) === (session as AnyObject) else { return }
            turns.append(Turn(agentID: agent.id, question: "", engine: externalEngine, unprompted: true))
            let index = turns.count - 1
            isRunning = true
            let turnID = turns[index].id
            await consumeExternal(stream, in: index, session: session)
            guard turns.indices.contains(index), turns[index].id == turnID else { return }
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

    /// What AI Studio's own agent takes between its steps: the messages it had waiting turn from pending to taken.
    func takeInterjections() -> [String] {
        defer { pendingInterjections = [] }
        let waiting = pendingInterjections
        let taken = waiting.map { MessageAttachments.prompt($0.text, files: $0.files.map(TaskAttachments.forAgent)) }
        takenInterjections += taken
        if let last = turns.indices.last { turns[last].added.markTaken(waiting.map(\.id)) }
        return taken
    }

    /// Gives the turn at work what the user wrote: AI Studio's own agent reads it before its next step, an agent's
    /// program — Claude Code, Codex, an ACP agent that queues prompts — in the same way. The message is in the
    /// conversation at once, pending until the agent has it; where the turn can't take it (`codex exec`, a program
    /// still starting, an agent asking for approval in plan…) it is queued at once, to go when the turn ends. Never
    /// waits on the agent: what the user sent shows before anything is awaited.
    func retainedAttachments(_ files: [URL]) -> [URL] {
        guard !files.isEmpty else { return [] }
        var seen = Set<URL>()
        let files = files.filter { seen.insert($0).inserted }
        let folder = UUID()
        guard TaskAttachments.set(files, of: folder) else { return files }
        return TaskAttachments.files(of: folder)
    }

    func interject(_ text: String, files: [URL]) {
        guard isRunning, let index = turns.indices.last else { return queue(text, files: files) }
        let files = retainedAttachments(files)
        let message = Queued(text: text, files: files)
        addedFiles[message.id] = files
        flushStream()
        var shown = AddedMessage(id: message.id, text: text, fileNames: files.map(\.lastPathComponent))
        shown.afterSteps = turns[index].transcript.steps.count
        shown.afterThoughts = turns[index].transcript.thoughts.count
        if runtimeTurnOpen {
            pendingInterjections.append(message)
            turns[index].added.append(shown)
            saveInterruptedDraft()
        } else if let external, externalTurnOpen || turns[index].unprompted {
            let turnID = turns[index].id
            let stopsBefore = stops
            turns[index].added.append(shown)
            saveInterruptedDraft()
            let prompt = MessageAttachments.prompt(text, files: files.map(TaskAttachments.forAgent))
            Task { @MainActor [weak self] in
                let taken = (try? await external.steer(Interjection.text(prompt))) ?? false
                guard let self else { return }
                let at = self.turns.firstIndex { $0.id == turnID }
                if taken, let at {
                    self.turns[at].added.markTaken([message.id])
                } else {
                    // The program wouldn't take it: it waits for the turn's end like any other, in the queue.
                    if let at {
                        self.turns[at].added.discard(message.id)
                        if self.isRunning && at == self.turns.indices.last { self.saveInterruptedDraft() }
                    }
                    if self.stops != stopsBefore { self.queuePaused = true }
                    self.queued.append(message)
                    // Not after a stop or a pause meanwhile: it waits for the user to go on.
                    if !self.isRunning, self.stops == stopsBefore { self.deliverQueued() }
                }
            }
        } else {
            // A program still starting has no turn to take it into: it waits for the turn's end.
            queued.append(message)
        }
    }
}

extension TaskWorkspace {
    /// What the user wrote while the task's agent worked, started as a subtask of its own with an agent of the same
    /// role, beside the work under way (the user, 2026-12-16).
    func startSubtask(_ text: String, files: [URL], of task: ProjectTask) -> Bool {
        let line = text.split(separator: "\n").first.map { String($0.prefix(80)) } ?? ""
        guard let subtask = create(title: line.isEmpty ? String(localized: "Subtask") : line, details: text, parent: task.id, files: files) else { return false }
        let agent = sessions[task.id]?.agent ?? agents.first { $0.id == task.assignee } ?? agents[0]
        handOff(subtask, to: agent, note: text)
        return true
    }
}
