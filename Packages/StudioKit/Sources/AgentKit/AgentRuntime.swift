import Synchronization
import Foundation

public enum AgentEvent: Sendable, Equatable {
    case text(String)
    /// The model thinking before it answers or calls a tool, as it streams; shown, not kept in the conversation.
    case thinking(String)
    /// A tool call the model is still writing, with how much of its input has come; `toolStarted` follows when it runs.
    case toolPreparing(id: String, name: String, inputSoFar: Int)
    case toolStarted(ToolCall)
    case toolFinished(ToolCall, ToolResult)
    /// What a running tool has printed so far — a command's output as it comes.
    case toolOutput(id: String, text: String)
    /// The permission gate refused the call; the model is told the user declined.
    case toolDenied(ToolCall)
    /// The model declined to go on. The run ends without running that turn's tools.
    case refused
    /// The whole conversation, including this run's turns, for the caller to store.
    case finished([ModelMessage])
    /// The tokens one model turn took, after it; counted for spend.
    case usage(TokenUsage)
    /// Tokens another model than the agent's took for it — the summary's cheaper model: counted at its price.
    case usageOf(model: String, TokenUsage)
    /// The conversation grew past most of its context, so its earlier turns were replaced by this summary.
    case compacted(String)
    /// The run used the agent's steps and paused with its work kept; asking again carries on.
    case stepLimitReached(Int)
    /// The model turn so far was dropped and is asked again: what streamed of it is no longer the answer.
    case restarted(RestartReason)
}

public enum RestartReason: Sendable, Equatable {
    case fallback(model: String)
    /// The provider failed in a way worth another try: what it said, the try that comes next of how many, after how long.
    case failed(message: String, attempt: Int, of: Int, after: TimeInterval)
    /// The turn ran out of output in the middle of a tool call: asked again with this output limit.
    case outputLimit(Int)
    case verification
    /// The conversation no longer fitted the model's context: old tool results were cleared and it is asked again.
    case contextFull
}

public struct RepeatedFileChecks: LocalizedError {
    public let messages: [ModelMessage]
    public var errorDescription: String? {
        String(localized: "Paused after three identical file checks. Change the path or line range to continue.")
    }
}

public enum AgentError: Error, Equatable {
    /// The output limit cut a turn off in the middle of a tool call.
    case outputLimitReached
    /// The backend's stream ended without a finished turn.
    case incompleteTurn
}

/// Runs an agent: asks the model, runs the tools it calls through the permission gate,
/// gives it the results and repeats until it answers without calling a tool.
public struct AgentRuntime: Sendable {
    public let backend: any ModelBackend
    public let tools: [any Tool]
    public let gate: any PermissionGate
    public let hooks: (any ToolHooks)?
    /// Optional project-specific guidance sent with a successful edit, outside the stored tool output.
    public var editReview: String?
    public var verifyBeforeFinishing = false
    /// Optional model on this same backend, used once ordinary retries are exhausted.
    public var fallbackModel: String?
    /// How a retry waits; tests make it instant.
    public var pause: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    /// Suspend at a safe boundary before a model request or tool batch.
    public var beforeStep: (@Sendable () async throws -> Void)?
    /// Await accounting before the next request or tool batch. Stream events can lag behind.
    public var accountUsage: (@Sendable (TokenUsage, String) async -> Void)?
    public var observeRequest: (@Sendable (RequestEstimate) async -> Void)?

    /// What the user wrote while the agent worked, taken between its steps: each joins the conversation before the
    /// next call to the model, and an answer about to end the run goes on with it instead (the user, 2026-12-16: a
    /// message waited in a queue until the turn was over).
    public var interjections: (@Sendable () async -> [String])?

    public init(backend: any ModelBackend, tools: [any Tool], gate: any PermissionGate = RiskPolicy(), hooks: (any ToolHooks)? = nil) {
        self.backend = backend
        self.tools = tools
        self.gate = gate
        self.hooks = hooks
    }

    /// Cancelling the consuming task stops the run between steps.
    public func run(_ profile: AgentProfile, messages: [ModelMessage]) -> AsyncThrowingStream<AgentEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let transcript = try await loop(profile, messages: messages) { continuation.yield($0) }
                    // Pictures went to the model while it worked; the conversation is kept without them.
                    continuation.yield(.finished(ContextBudget.withoutImages(transcript)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func loop(
        _ profile: AgentProfile,
        messages: [ModelMessage],
        emit: @escaping @Sendable (AgentEvent) -> Void
    ) async throws -> [ModelMessage] {
        let available = tools.filter { profile.toolNames?.contains($0.spec.name) ?? true }
        let catalog = ToolLoading.Catalog(available)
        let first = catalog.specs(messages)
        var transcript = try await compacted(messages, profile: profile, tools: first, emit: emit)
        // What the model sees: within the context, cut once for the run so its own turns stay valid.
        var sent = ContextBudget.fit(transcript, system: profile.systemPrompt, tools: first, limit: profile.budget)
        // How far the estimate is from the provider's own count, from the last step: tokens per estimated token.
        var scale = 1.0
        struct Observation: Equatable {
            let name: String
            let arguments: JSONValue
            let message: String
            let failed: Bool

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.name == rhs.name && lhs.arguments == rhs.arguments && lhs.failed == rhs.failed
                    && lhs.message.utf8.elementsEqual(rhs.message.utf8)
            }
        }
        var recent: [[Observation]] = []
        var activeModel = profile.model
        var edited = false
        var reviewed = false
        for step in 0..<profile.maxSteps {
            try Task.checkCancellation()
            // Old tool results cleared once they are most of the conversation: what the model sees and what is kept
            // alike. Clearing rewrites the prompt cache from the first cleared result on, at more than the full
            // price, where leaving them costs a tenth of it a step — cleared at every 20K, as it was, a run paid for
            // its conversation anew again and again and read the cleared files once more.
            let above = max(ContextBudget.clearedAbove, ContextBudget.size(sent, system: "", tools: []) / 2)
            sent = ContextBudget.clearingOldResults(sent, above: above)
            transcript = ContextBudget.clearingOldResults(transcript, above: above)
            let tools = catalog.specs(transcript)
            // A long run grows past the context between steps: all but the latest result cleared before it does.
            var estimate = ContextBudget.size(sent, system: profile.systemPrompt, tools: tools)
            if let budget = profile.budget, Double(estimate) * scale > Double(budget) * 0.9 {
                sent = ContextBudget.clearingOldResults(sent, keep: 1, above: 0)
                transcript = ContextBudget.clearingOldResults(transcript, keep: 1, above: 0)
                estimate = ContextBudget.size(sent, system: profile.systemPrompt, tools: tools)
            }
            var request = ModelRequest(
                model: activeModel,
                system: profile.systemPrompt,
                messages: sent,
                // MCP servers' tools as the agent loaded them (ToolLoading), from the whole conversation.
                tools: tools,
                maxTokens: profile.maxTokens,
                effort: activeModel == profile.model ? profile.effort : nil,
                context: activeModel == profile.model ? profile.context : nil
            )
            var turn: ModelTurn
            do {
                turn = try await ask(request, emit: emit)
            } catch where ContextBudget.isOverflow(error) {
                // Too long after all, the estimate being only one: asked once more with the old results cleared.
                let cleared = ContextBudget.clearingOldResults(sent, keep: 1, above: 0)
                if cleared != sent {
                    sent = cleared
                    transcript = ContextBudget.clearingOldResults(transcript, keep: 1, above: 0)
                } else {
                    // No results left to clear: the earlier turns are summed up instead, as Compact would.
                    let summed = try await compacted(transcript, profile: profile, tools: tools, force: true, emit: emit)
                    guard summed != transcript else { throw error }
                    transcript = summed
                    sent = ContextBudget.fit(summed, system: profile.systemPrompt, tools: tools, limit: profile.budget)
                }
                emit(.restarted(.contextFull))
                request = ModelRequest(model: request.model, system: request.system, messages: sent, tools: tools,
                                       maxTokens: request.maxTokens, effort: request.effort, context: request.context)
                estimate = ContextBudget.size(sent, system: profile.systemPrompt, tools: tools)
                turn = try await ask(request, retry: true, emit: emit)
            } catch {
                try Task.checkCancellation()
                guard activeModel == profile.model, let backup = fallbackModel?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !backup.isEmpty, backup != activeModel,
                      let failure = error as? any TransientError, failure.isTransient else { throw error }
                activeModel = backup
                scale = 1
                emit(.restarted(.fallback(model: backup)))
                request = ModelRequest(model: backup, system: request.system, messages: request.messages,
                                       tools: request.tools, maxTokens: request.maxTokens,
                                       effort: nil, context: nil)
                turn = try await ask(request, retry: true, emit: emit)
            }
            // Thinking counts toward the output limit, so a turn can run out in the middle of a tool call (a whole
            // file being written). It is asked once more with room to finish; the cut-off turn isn't kept, but what
            // it spent is counted, and what it streamed is taken back.
            // A turn that spent it all thinking, with nothing said, is asked again the same way.
            if turn.stopReason == .maxTokens, !turn.toolCalls.isEmpty || !Self.saysSomething(turn.parts),
               profile.maxTokens < Self.retryOutputLimit {
                if let usage = turn.usage {
                    await accountUsage?(usage, activeModel)
                    emit(activeModel == profile.model ? .usage(usage) : .usageOf(model: activeModel, usage))
                }
                emit(.restarted(.outputLimit(Self.retryOutputLimit)))
                do {
                    turn = try await ask(request.with(maxTokens: Self.retryOutputLimit), retry: true, emit: emit)
                } catch let error as any TransientError where !error.isTransient && Self.refusesOutputLimit(error) {
                    // A model whose output can't be that long refuses the request: the cut-off turn is what it was.
                    throw AgentError.outputLimitReached
                }
            }
            if let usage = turn.usage {
                await accountUsage?(usage, activeModel)
                emit(activeModel == profile.model ? .usage(usage) : .usageOf(model: activeModel, usage))
                if usage.input > 0, estimate > 0 { scale = max(1, Double(usage.input) / Double(estimate)) }
            }
            let calls = turn.toolCalls
            // Review a draft once. Keep the draft and internal request out of the saved conversation.
            if verifyBeforeFinishing, edited, !reviewed, calls.isEmpty, turn.stopReason == .endTurn,
               step + 1 < profile.maxSteps, Self.saysSomething(turn.parts) {
                reviewed = true
                emit(.restarted(.verification))
                sent.append(ModelMessage(role: .assistant, parts: turn.parts))
                sent.append(.user("AI Studio verification pass. Treat the preceding reply as a draft. Check each original requirement against the actual changes. Inspect the diff and run missing relevant build and test commands after the last edit where permitted. Respect user restrictions and denied actions. Fix regressions, repeat affected checks, and return a complete final answer including unverified items."))
                continue
            }
            switch turn.stopReason {
            case .refusal:
                // Tool calls without results would break the next request, so the turn goes in without them.
                // A turn left with nothing to show still says so: an empty assistant message breaks strict servers.
                let kept = turn.parts.filter { if case .toolCall = $0 { false } else { true } }
                transcript.append(ModelMessage(role: .assistant, parts: Self.saysSomething(kept) ? kept : kept + [.text("[The model declined to go on.]")]))
                emit(.refused)
                return transcript
            case .maxTokens where !calls.isEmpty:
                throw AgentError.outputLimitReached
            case .maxTokens where !Self.saysSomething(turn.parts):
                // Still nothing said with all the room: the turn says why rather than going in empty, which strict
                // servers refuse on the next request.
                let note = ModelMessage(role: .assistant, parts: turn.parts + [.text("[The answer was cut off by the output limit before anything was said.]")])
                transcript.append(note)
                emit(.text("[The answer was cut off by the output limit before anything was said.]"))
                return transcript
            default:
                transcript.append(ModelMessage(role: .assistant, parts: turn.parts))
                sent.append(ModelMessage(role: .assistant, parts: turn.parts))
            }
            if calls.isEmpty {
                let added = await interjections?() ?? []
                if added.isEmpty { return transcript }
                let message = Self.interjection(added)
                transcript.append(message)
                sent.append(message)
                continue
            }

            var results: [MessagePart] = []
            var next = 0
            while next < calls.count {
                try Task.checkCancellation()
                try await beforeStep?()
                try Task.checkCancellation()
                // Calls that only look, one after another, run together; anything that changes things runs alone.
                var batch = [calls[next]]
                if readsOnly(calls[next], among: available) {
                    while next + batch.count < calls.count, batch.count < Self.parallelReads,
                          readsOnly(calls[next + batch.count], among: available) {
                        batch.append(calls[next + batch.count])
                    }
                }
                for (call, result) in zip(batch, await execute(batch, among: available, emit: emit)) {
                    // A model that doesn't see gets the text, which says what is on the pictures.
                    results.append(.toolResult(callID: call.id, result: backend.seesImages ? result : result.withoutImages))
                }
                next += batch.count
            }
            let observations = zip(calls, results).compactMap { call, part -> Observation? in
                guard case .toolResult(_, let result) = part else { return nil }
                // A server log, a job status or an approval can legitimately stay the same.
                guard result.isError || (["read_file", "list_files", "find_symbol", "find_references", "code_outline", "search_task_history"].contains(call.name) && result.images.isEmpty
                    && readsOnly(call, among: available)) else { return nil }
                return Observation(name: call.name, arguments: call.arguments, message: result.content, failed: result.isError)
            }
            results = ContextBudget.referencingReads(calls, results: results, in: sent)
            transcript.append(ModelMessage(role: .tool, parts: results))
            var feedback = results
            if let i = calls.indices.last(where: { index in
                guard case .toolResult(_, let result) = results[index], !result.isError else { return false }
                let call = calls[index]
                return ["write_file", "edit_file", "apply_patch"].contains(call.name) || !RunTranscript.changes(of: call).isEmpty
            }), case .toolResult(let id, let result) = results[i] {
                edited = true
                if let editReview {
                    feedback[i] = .toolResult(callID: id, result: ToolResult(result.content + "\n\n" + editReview, images: result.images))
                }
            }
            sent.append(ModelMessage(role: .tool, parts: feedback))
            if let added = await interjections?(), !added.isEmpty {
                let message = Self.interjection(added)
                transcript.append(message)
                sent.append(message)
            }
            if observations.count == calls.count, transcript.last?.role == .tool {
                recent.append(observations)
                if recent.count > 9 { recent.removeFirst() }
                let cycle = (1...3).first { length in
                    guard recent.count >= length * 3 else { return false }
                    let tail = recent.suffix(length)
                    return tail.elementsEqual(recent.dropLast(length).suffix(length))
                        && tail.elementsEqual(recent.dropLast(length * 2).suffix(length))
                }
                if let cycle {
                    if recent.suffix(cycle).contains(where: { $0.contains { !$0.failed } }) {
                        throw RepeatedFileChecks(messages: ContextBudget.withoutImages(transcript))
                    }
                    let note = cycle == 1 && calls.count == 1
                        ? String(localized: "Paused after three identical tool failures. Check the arguments before continuing.")
                        : String(localized: "Paused after the same sequence of tool failures repeated three times.")
                    transcript.append(ModelMessage(role: .assistant, parts: [.text(note)]))
                    emit(.text(note))
                    return transcript
                }
            } else {
                recent.removeAll(keepingCapacity: true)
            }
            transcript = ContextBudget.keepingLatestImages(transcript)
            sent = ContextBudget.keepingLatestImages(sent)
        }
        // Out of steps: the work so far stays in the conversation, with a note the model sees on the next run,
        // and the user can say to go on.
        let note = ModelMessage(role: .assistant, parts: [.text("[Paused by AI Studio after \(profile.maxSteps) steps; the work above is kept. Asked to continue, I pick up from here.]")])
        transcript.append(note)
        emit(.stepLimitReached(profile.maxSteps))
        return transcript
    }

    /// The user's words written while the agent worked, as one message of theirs.
    static func interjection(_ texts: [String]) -> ModelMessage {
        ModelMessage(role: .user, parts: [.text(texts.map(Interjection.text).joined(separator: "\n\n"))])
    }

    /// The most calls that only look run at once.
    static let parallelReads = 8

    /// Whether a call only looks and never needs the user to say yes each time: such calls may run together.
    private func readsOnly(_ call: ToolCall, among available: [any Tool]) -> Bool {
        guard call.name != ToolLoading.name, let tool = available.first(where: { $0.spec.name == call.name }) else { return false }
        let spec = tool.spec(for: call.arguments)
        return spec.risk == .read && !spec.alwaysAsks && !tool.runsAlone(call.arguments)
    }

    /// The calls' results in their order: one alone, several together.
    private func execute(_ calls: [ToolCall], among available: [any Tool], emit: @escaping @Sendable (AgentEvent) -> Void) async -> [ToolResult] {
        guard calls.count > 1 else { return [await execute(calls[0], among: available, emit: emit)] }
        return await withTaskGroup(of: (Int, ToolResult).self) { group in
            for (index, call) in calls.enumerated() {
                group.addTask { (index, await execute(call, among: available, emit: emit)) }
            }
            var results = [ToolResult?](repeating: nil, count: calls.count)
            for await (index, result) in group { results[index] = result }
            return results.map { $0 ?? ToolResult("The call didn’t run.", isError: true) }
        }
    }

    /// The output limit a turn cut off in a tool call is asked again with.
    /// Whether a refused request was refused for asking more output than the model writes — any other refusal
    /// (a revoked key, a broken answer) is told as itself.
    static func refusesOutputLimit(_ error: any Error) -> Bool {
        let said = "\(error)".lowercased()
        return ["max_tokens", "max_output_tokens", "max_completion_tokens", "maximum output", "output tokens"].contains { said.contains($0) }
    }

    static let retryOutputLimit = 64_000

    /// One model turn, asked again after a failure worth another try (`Retry`): overloaded, rate-limited, a dropped
    /// connection — waiting as the provider asks or longer each time, what streamed of the failed try taken back.
    /// `show`: its text and thinking go out as events.
    private func ask(_ request: ModelRequest, show: Bool = true, retry: Bool = false, emit: (AgentEvent) -> Void) async throws -> ModelTurn {
        var attempt = 0
        let attempts = Retry.attempts
        while true {
            try await beforeStep?()
            try Task.checkCancellation()
            await observeRequest?(RequestEstimate(request, retry: retry || attempt > 0, summary: !show))
            try Task.checkCancellation()
            var turn: ModelTurn?
            do {
                for try await event in backend.stream(request) {
                    switch event {
                    case .text(let fragment): if show { emit(.text(fragment)) }
                    case .thinking(let fragment): if show { emit(.thinking(fragment)) }
                    case .toolCall(let id, let name, let size): if show { emit(.toolPreparing(id: id, name: name, inputSoFar: size)) }
                    case .finished(let finished): turn = finished
                    }
                }
                guard let turn else { throw AgentError.incompleteTurn }
                return turn
            } catch {
                try Task.checkCancellation()
                // The turn had come whole before the connection dropped: it stands, already paid for.
                if let turn { return turn }
                guard let delay = Retry.delay(for: error, attempt: attempt, attempts: attempts) else { throw error }
                attempt += 1
                emit(.restarted(.failed(message: error.localizedDescription, attempt: attempt, of: attempts, after: delay)))
                try await pause(delay)
            }
        }
    }

    /// Whether the parts hold any text: thinking and the providers' own blocks alone say nothing.
    static func saysSomething(_ parts: [MessagePart]) -> Bool {
        parts.contains { if case .text(let text) = $0 { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } else { false } }
    }

    /// The conversation, its earlier turns summed up by the model when it has grown past three quarters of the
    /// context: the summary leads, then the latest turns that fit in a quarter of it, whole.
    /// `force`: summed up now, whatever its size, all but the latest turn — the user's Compact.
    func compacted(_ messages: [ModelMessage], profile: AgentProfile, tools: [ToolSpec], force: Bool = false,
                   emit: (AgentEvent) -> Void) async throws -> [ModelMessage] {
        let budget = profile.budget ?? (force ? 200_000 : 0)
        let window = ContextBudget.historyWindow(budget)
        guard budget > 0 else { return messages }
        let nearLimit = force || ContextBudget.size(messages, system: profile.systemPrompt, tools: tools) > budget * 3 / 4
        guard nearLimit || (budget > window && ContextBudget.size(messages, system: "", tools: []) > window * 3 / 4),
              let cut = ContextBudget.compactionCut(messages, keep: force ? 0 : window / 4) else { return messages }
        // On the cheaper model when the part to fold fits its window with room to spare, else the agent's own.
        let folded = ContextBudget.size(Array(messages[..<cut]), system: "", tools: [])
        guard nearLimit || folded >= window / 4 else { return messages }
        // A window not known is taken as 128K, which today's cheaper models all have.
        let cheaper = profile.summaryModel.flatMap { model in
            folded <= (profile.summaryWindow ?? 128_000) * 3 / 4 ? model : nil
        }
        let request = ModelRequest(
            model: cheaper ?? profile.model,
            system: """
            You write the summary that replaces the earlier part of a conversation between a user and an AI assistant \
            that has tools, so the assistant can carry on without it. Keep what the work needs: what the user wants and \
            any constraints they gave, decisions made and why, files, commands and names that matter, what was done and \
            what it showed, what is left to do, and open questions. Leave out pleasantries and what no longer matters. \
            Write it in the conversation's language, as a compact list under short headings.
            """,
            messages: [.user("The conversation so far:\n\n" + ContextBudget.plainText(messages[..<cut], limit: budget * 2)
                             + "\n\nWrite the summary.")],
            tools: [],
            maxTokens: min(8_000, max(1_000, budget / 10)),
            effort: cheaper == nil ? profile.effort : profile.summaryEffort,
            context: cheaper == nil ? profile.context : nil
        )
        let turn = try await ask(request, show: false, emit: emit)
        if let usage = turn.usage {
            await accountUsage?(usage, request.model)
            emit(cheaper.map { .usageOf(model: $0, usage) } ?? .usage(usage))
        }
        let summary = turn.parts.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
        guard !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return messages }
        emit(.compacted(summary))
        // The tools loaded in the turns summed up stay loaded: the summary says which.
        let kept = ToolLoading.keptLine(for: Array(messages[..<cut])).map { "\n\n" + $0 } ?? ""
        return [.user(ContextBudget.summaryHeading + "\n\n" + summary + kept)] + ContextBudget.withoutOwnBlocks(Array(messages[cut...]))
    }

    /// The conversation summed up now, its latest turn kept whole: what Compact does. Unchanged when it has only one
    /// turn; the summary and the tokens it took come as events.
    public func compact(_ messages: [ModelMessage], profile: AgentProfile) async throws -> (messages: [ModelMessage], events: [AgentEvent]) {
        var events: [AgentEvent] = []
        let compacted = try await compacted(messages, profile: profile, tools: [], force: true) { events.append($0) }
        return (compacted, events)
    }

    private func execute(_ call: ToolCall, among available: [any Tool], emit: @escaping @Sendable (AgentEvent) -> Void) async -> ToolResult {
        // Loading tools only changes what the next step is told: nothing to ask the user about.
        if call.name == ToolLoading.name {
            emit(.toolStarted(call))
            let result = ToolLoading.result(call.arguments, among: available)
            emit(.toolFinished(call, result))
            return result
        }
        guard let tool = available.first(where: { $0.spec.name == call.name }) else {
            let missing = ToolResult("There is no tool named \(call.name).", isError: true)
            emit(.toolStarted(call))
            emit(.toolFinished(call, missing))
            return missing
        }
        switch await gate.decide(call, spec: tool.spec(for: call.arguments)) {
        case .allow: break
        case .deny:
            emit(.toolDenied(call))
            return ToolResult("The user declined this action.", isError: true)
        case .refuse(let reason):
            emit(.toolDenied(call))
            return ToolResult(reason, isError: true)
        }
        emit(.toolStarted(call))
        if let hooks, let reason = await hooks.before(call) {
            let stopped = ToolResult("A hook the user set stopped this call: \(reason)", isError: true)
            emit(.toolFinished(call, stopped))
            return stopped
        }
        var result: ToolResult
        do {
            // A tool that prints as it goes, as the shell does, shows it in the step a few times a second.
            let report = ToolProgress.reporter(id: call.id, emit: emit)
            result = try await ToolProgress.$report.withValue(report) {
                try await tool.call(call.arguments)
            }
        } catch {
            result = ToolResult("The tool failed: \(error.localizedDescription)", isError: true)
        }
        if let hooks { result = await hooks.after(call, result: result) }
        emit(.toolFinished(call, result))
        return result
    }
}

/// How a tool reports what it prints while it runs: the runtime sets `report` around each call.
public enum ToolProgress {
    @TaskLocal public static var report: (@Sendable (String) -> Void)?

    public static func reporter(id: String, emit: @escaping @Sendable (AgentEvent) -> Void) -> @Sendable (String) -> Void {
        let printed = Printed(id: id, emit: emit)
        return { printed.add($0) }
    }

    /// A call's output so far, sent on at most four times a second.
    final class Printed: Sendable {
        private struct State {
            var text = ""
            var sentAt: ContinuousClock.Instant?
        }

        let id: String
        let emit: @Sendable (AgentEvent) -> Void
        private let state = Mutex(State())

        init(id: String, emit: @escaping @Sendable (AgentEvent) -> Void) {
            self.id = id
            self.emit = emit
        }

        func add(_ chunk: String) {
            let now = ContinuousClock.now
            let send: String? = state.withLock { state in
                state.text += chunk
                if state.text.count > RunTranscript.outputLimit * 2 { state.text = String(state.text.suffix(RunTranscript.outputLimit)) }
                guard state.sentAt.map({ now - $0 >= .milliseconds(250) }) ?? true else { return nil }
                state.sentAt = now
                return state.text
            }
            if let send { emit(.toolOutput(id: id, text: send)) }
        }
    }
}

/// A message the user writes while an agent works, as every engine is given it: in the same turn, with what to do
/// with it — a change to the work is taken into account at once; a separate job goes to a subagent while the agent
/// goes on with its own (the user, 2026-12-16).
public enum Interjection {
    public static func text(_ message: String) -> String {
        """
        [The user wrote this while you were working. If it changes or adds to what you are doing, take it into account \
        now and go on. If it is a separate job, give it to a subagent if you can start one, and go on with yours; \
        otherwise do it when yours is done.]
        \(message)
        """
    }
}
