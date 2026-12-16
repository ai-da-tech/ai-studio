import AgentKit
import Calls
import CoreSpotlight
import Dictation
import EventKit
import Foundation
import Observation
import Store

/// Listening to calls, as nimb's Call Assistant did, made AI Studio's: one call at a time, both sides transcribed on
/// this Mac line by line into its meeting; hints from the chosen agent — on what the others said last, or on words the
/// user selected — while it goes on; the summary when it ends, and the tasks that came of it for a project. Only what
/// is asked of the agent leaves the Mac.
@MainActor
@Observable
final class CallRecorder {
    enum State: Equatable {
        case idle, starting, recording, stopping
    }

    private(set) var state = State.idle {
        didSet { if state != oldValue { stateChanged?() } }
    }
    /// Told when recording starts or stops: the call's panel follows.
    var stateChanged: (() -> Void)?
    private(set) var meetings: [Meeting] = []
    /// The meeting being recorded.
    private(set) var current: Meeting?
    /// What each side is saying right now, not final yet.
    private(set) var live: [Speaker: String] = [:]
    /// The current call's finished lines.
    private(set) var currentLines: [MeetingLine] = []
    /// The current call's lines, as the agent reads them.
    var heard: [CallAssistant.Line] { Self.lines(currentLines) }
    var errorMessage: String?
    private(set) var summarizing: Set<Meeting.ID> = []
    /// The meeting the Calls page shows.
    var selected: Meeting.ID?

    // MARK: Options, kept between calls

    /// Where the others are heard: an app's sound, the whole Mac's, or no one but the microphone.
    var source: CallSource {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(source), forKey: "calls.source") }
    }
    /// The apps running now, for the source picker.
    private(set) var runningApps: [CallSource] = []
    /// What the next call is about, for better hints; the current call's while one is recorded.
    var topic: String {
        didSet {
            UserDefaults.standard.set(topic, forKey: "calls.topic")
            if var meeting = current, meeting.topic != topic {
                meeting.topic = topic
                current = meeting
                save(meeting)
            }
        }
    }
    /// Whether the agent hints by itself at the others' pauses; asked for, it always does.
    var hintsOn: Bool {
        didSet { UserDefaults.standard.set(hintsOn, forKey: "calls.hints") }
    }
    /// The agent whose engine gives hints, the summary and the tasks: one of AI Studio's own.
    var agentID: String {
        didSet { UserDefaults.standard.set(agentID, forKey: "calls.agent") }
    }
    /// The project calls belong to, where their tasks go; nil until one is picked.
    var projectID: UUID? {
        didSet {
            UserDefaults.standard.set(projectID?.uuidString, forKey: "calls.project")
            if var meeting = current, meeting.projectID != projectID {
                meeting.projectID = projectID
                current = meeting
                save(meeting)
            }
        }
    }
    /// Whether each side's sound is kept with the meeting, beside its transcript; off unless the user turns it on.
    var keepsAudio: Bool {
        didSet { UserDefaults.standard.set(keepsAudio, forKey: "calls.keepAudio") }
    }

    // MARK: Hints

    /// The hint being written now, as it comes.
    private(set) var hinting: MeetingHint?
    private var hintTask: Task<Void, Never>?
    private var hintPause: Task<Void, Never>?
    /// Lines the agent has already been shown for a hint of its own.
    private var hintedUpTo = 0

    // MARK: Tasks

    /// The tasks proposed for a meeting, while the user picks them.
    var proposals: [Meeting.ID: [ProposedTask]] = [:]
    private(set) var proposing: Set<Meeting.ID> = []

    /// Where a meeting's sound is kept: `me.m4a` and `others.m4a`, in AI Studio's own folder.
    static func recordings(of id: Meeting.ID) -> URL {
        URL.applicationSupportDirectory.appending(path: "AI Studio/Recordings/\(id.uuidString)", directoryHint: .isDirectory)
    }

    /// The meeting's kept sound, each side that has some.
    static func audio(of id: Meeting.ID) -> [(Speaker, URL)] {
        Speaker.allCases.compactMap { speaker in
            let file = recordings(of: id).appending(path: "\(speaker.rawValue).m4a")
            return FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) ? (speaker, file) : nil
        }
    }

    private let store: MeetingStore?
    private var session: CallSession?
    private var listening: Task<Void, Never>?

    init(store: MeetingStore?) {
        self.store = store
        let defaults = UserDefaults.standard
        source = defaults.data(forKey: "calls.source").flatMap { try? JSONDecoder().decode(CallSource.self, from: $0) } ?? .wholeMac
        topic = defaults.string(forKey: "calls.topic") ?? ""
        hintsOn = defaults.bool(forKey: "calls.hints")
        agentID = defaults.string(forKey: "calls.agent") ?? AgentProfile.general.id
        projectID = defaults.string(forKey: "calls.project").flatMap(UUID.init)
        keepsAudio = defaults.bool(forKey: "calls.keepAudio")
        guard let store else { return }
        _ = try? store.closeUnfinished()
        Task { [weak self] in
            do {
                for try await meetings in store.changes() { self?.meetings = meetings }
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    var isRecording: Bool { state == .recording || state == .starting }

    /// The agent hints, sums up and finds tasks with.
    var agent: AgentProfile { StudioAgents.own.first { $0.id == agentID } ?? .general }

    /// The meeting's lines now and after each one added, until the caller's task ends.
    func watchLines(of id: Meeting.ID, _ update: @escaping ([MeetingLine]) -> Void) async {
        guard let store else { return }
        do { for try await lines in store.lineChanges(of: id) { update(lines) } } catch {}
    }

    /// Looks for the apps that run, and picks the call's: a meeting app that runs unless another one chosen still does.
    func findApps() async {
        runningApps = await CallSession.runningApps()
        let picked = CallSession.pick(chosen: source, running: runningApps)
        if picked != source { source = picked }
    }

    // MARK: Recording

    func toggle() {
        if isRecording { stop() } else { start() }
    }

    func start() {
        guard let store, state == .idle else { return }
        state = .starting
        errorMessage = nil
        live = [:]
        currentLines = []
        hintedUpTo = 0
        hinting = nil
        let meeting = Meeting(title: Self.title(), locale: Dictation.locale.identifier, projectID: projectID, topic: topic)
        let glossary = Glossary(UserDefaults.standard.string(forKey: Dictation.glossaryKey) ?? "")
        Task {
            do {
                // The app chosen may have quit since; the call is then heard where it now is.
                await findApps()
                let session = try await CallSession.start(locale: Dictation.locale, source: source, glossary: glossary,
                                                         recordings: keepsAudio ? Self.recordings(of: meeting.id) : nil)
                do {
                    try store.add(meeting)
                } catch {
                    // Nowhere to keep what is heard: the microphone and the sound aren't left taken.
                    await session.stop()
                    throw error
                }
                self.session = session
                current = meeting
                selected = meeting.id
                state = .recording
                // Ends with the session's stream, when the call is stopped.
                listening = Task {
                    for await text in session.heard {
                        self.take(text, in: meeting.id, glossary: glossary)
                    }
                }
            } catch {
                errorMessage = error.localizedDescription
                state = .idle
            }
        }
    }

    private func take(_ text: HeardText, in meeting: Meeting.ID, glossary: Glossary) {
        if text.isFinal {
            live[text.speaker] = nil
            guard !text.text.isEmpty else { return }
            let said = glossary.apply(to: text.text)
            let line = MeetingLine(meetingID: meeting, speaker: text.speaker.rawValue, text: said, start: text.start, end: text.end)
            try? store?.append(line)
            currentLines.append(line)
            if text.speaker == .others { hintAtPause() }
        } else {
            live[text.speaker] = glossary.apply(to: text.text)
        }
    }

    func stop() {
        guard state == .recording, let session, let meeting = current else { return }
        state = .stopping
        hintPause?.cancel()
        Task {
            await session.stop()
            await listening?.value
            // A hint still being written is kept with the call.
            await hintTask?.value
            var ended = self.store.flatMap { try? $0.meeting(meeting.id) } ?? meeting
            ended.endedAt = .now
            save(ended)
            self.session = nil
            current = nil
            live = [:]
            state = .idle
            let lines = (try? store?.lines(of: meeting.id)) ?? []
            MeetingSpotlight.index(ended, lines: lines)
            if !lines.isEmpty { summarize(ended) }
        }
    }

    func rename(_ meeting: Meeting, to title: String) {
        var meeting = (try? store?.meeting(meeting.id)) ?? meeting
        meeting.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !meeting.title.isEmpty else { return }
        if meeting.id == current?.id { current?.title = meeting.title }
        save(meeting)
    }

    /// Moves a meeting to a project, or out of any; a call being recorded follows the choice for calls.
    func setProject(_ project: UUID?, of meeting: Meeting) {
        if meeting.id == current?.id { projectID = project; return }
        var meeting = (try? store?.meeting(meeting.id)) ?? meeting
        meeting.projectID = project
        save(meeting)
    }

    /// What a call over was about, kept for its summary and tasks.
    func setTopic(_ topic: String, of meeting: Meeting) {
        var meeting = (try? store?.meeting(meeting.id)) ?? meeting
        meeting.topic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        save(meeting)
    }

    func remove(_ meeting: Meeting) {
        guard meeting.id != current?.id else { return }
        try? store?.remove(meeting.id)
        try? FileManager.default.removeItem(at: Self.recordings(of: meeting.id))
        MeetingSpotlight.remove(meeting.id)
        proposals[meeting.id] = nil
        if selected == meeting.id { selected = nil }
    }

    private func save(_ meeting: Meeting) {
        do { try store?.update(meeting) } catch { errorMessage = error.localizedDescription }
    }

    // MARK: Hints

    /// Once the others have paused for a moment, the agent looks at what they said — when hints come by themselves.
    private func hintAtPause() {
        guard hintsOn else { return }
        hintPause?.cancel()
        hintPause = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.hintOnLastWords(asked: false)
        }
    }

    /// A hint on what the others said last; `asked` by the user, it comes even when the agent saw those lines.
    func hintOnLastWords(asked: Bool = true) {
        guard state == .recording, let meeting = current, hintTask == nil, !heard.isEmpty, asked || heard.count > hintedUpTo else { return }
        hintedUpTo = heard.count
        requestHint(about: nil, in: meeting, lines: heard)
    }

    /// A hint on words the user selected in a call's transcript — the one going on, or one over: asked for, so it
    /// takes the place of a hint the agent was writing by itself.
    func hint(about selection: String, in meeting: Meeting) {
        let quote = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        let isCurrent = meeting.id == current?.id
        guard !quote.isEmpty else { return isCurrent ? hintOnLastWords() : () }
        hintPause?.cancel()
        hintTask?.cancel()
        hintTask = nil
        hinting = nil
        let lines = isCurrent ? heard : Self.lines((try? store?.lines(of: meeting.id)) ?? [])
        if isCurrent { hintedUpTo = heard.count }
        requestHint(about: quote, in: meeting, lines: lines)
    }

    /// A meeting's hints, newest first, the one being written for it leading.
    func hints(of meeting: Meeting) -> [MeetingHint] {
        let kept = meeting.id == current?.id ? current?.hints ?? meeting.hints : meeting.hints
        let writing = hintingFor == meeting.id ? [hinting].compactMap { $0 } : []
        return writing + kept.reversed()
    }

    /// The meeting the hint being written is for.
    private(set) var hintingFor: Meeting.ID?

    private func requestHint(about quote: String?, in meeting: Meeting, lines: [CallAssistant.Line]) {
        let fresh = (try? store?.meeting(meeting.id)) ?? meeting
        let (system, user) = CallAssistant.hint(lines, quote: quote, topic: fresh.topic, earlier: fresh.hints.map(\.text))
        let agent = agent
        let id = meeting.id
        hinting = MeetingHint(text: "", quote: quote)
        hintingFor = id
        hintTask = Task {
            do {
                let answer = try await CallAgent.ask(agent, system: system, user: user) { text in
                    guard !Task.isCancelled, let shown = CallAssistant.cleaned(text) else { return }
                    self.hinting?.text = shown
                }
                guard !Task.isCancelled else { return }
                if let text = CallAssistant.cleaned(answer), var kept = (try? store?.meeting(id)) ?? nil {
                    kept.hints.append(MeetingHint(text: text, quote: quote))
                    save(kept)
                    if current?.id == id { current?.hints = kept.hints }
                }
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
            hinting = nil
            hintingFor = nil
            hintTask = nil
            // More was said while the agent thought.
            if state == .recording, current?.id == id, heard.count > hintedUpTo, heard.last?.speaker == .others { hintAtPause() }
        }
    }

    /// Whether a hint is being written for the meeting.
    func isHinting(_ meeting: Meeting) -> Bool { hintingFor == meeting.id }

    // MARK: After the call

    /// The agent reads the transcript and writes what came of the call; the transcript goes to its model.
    func summarize(_ meeting: Meeting) {
        guard let store, !summarizing.contains(meeting.id) else { return }
        summarizing.insert(meeting.id)
        let agent = agent
        Task {
            defer { summarizing.remove(meeting.id) }
            let lines = Self.lines((try? store.lines(of: meeting.id)) ?? [])
            guard !lines.isEmpty else { return }
            let fresh = (try? store.meeting(meeting.id)) ?? meeting
            let (system, user) = CallAssistant.summary(lines, topic: fresh.topic, hints: fresh.hints.map(\.text))
            do {
                let summary = try await CallAgent.ask(agent, system: system, user: user)
                var updated = (try? store.meeting(meeting.id)) ?? fresh
                updated.summary = summary
                save(updated)
                MeetingSpotlight.index(updated, lines: (try? store.lines(of: meeting.id)) ?? [])
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// The agent finds the tasks that came of the call, for the user to pick before they are made.
    func proposeTasks(for meeting: Meeting, project: Project?) {
        guard let store, !proposing.contains(meeting.id) else { return }
        proposing.insert(meeting.id)
        let agent = agent
        Task {
            defer { proposing.remove(meeting.id) }
            let lines = Self.lines((try? store.lines(of: meeting.id)) ?? [])
            guard !lines.isEmpty else { return }
            let fresh = (try? store.meeting(meeting.id)) ?? meeting
            let (system, user) = CallAssistant.tasks(lines, summary: fresh.summary, topic: fresh.topic, project: project?.name)
            do {
                let answer = try await CallAgent.ask(agent, system: system, user: user)
                let found = CallAssistant.tasks(from: answer)
                if found.isEmpty, !answer.contains("[") {
                    errorMessage = String(localized: "The agent found no tasks in the call.")
                }
                proposals[meeting.id] = found
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Makes the tasks picked in the project, each saying which call it came from; how many were made.
    @discardableResult
    func create(_ tasks: [ProposedTask], from meeting: Meeting, in workspace: TaskWorkspace) -> Int {
        let origin = String(localized: "From the call “\(meeting.title)” on \(meeting.startedAt.formatted(date: .abbreviated, time: .shortened)).")
        var made = 0
        for task in tasks {
            let owner = task.isMine ? "" : String(localized: "Whose: \(task.owner).") + "\n\n"
            let details = [task.details, owner + origin].filter { !$0.isEmpty }.joined(separator: "\n\n")
            if workspace.create(title: task.title, details: details) != nil { made += 1 }
        }
        if made > 0 {
            proposals[meeting.id] = nil
            if meeting.projectID != workspace.project.id { setProject(workspace.project.id, of: meeting) }
        }
        return made
    }

    static func lines(_ lines: [MeetingLine]) -> [CallAssistant.Line] {
        lines.map { CallAssistant.Line(speaker: Speaker(rawValue: $0.speaker) ?? .others, text: $0.text) }
    }

    /// The calendar's event happening now, when AI Studio may read the calendar; else the date and time.
    private static func title() -> String {
        if EKEventStore.authorizationStatus(for: .event) == .fullAccess {
            let store = EKEventStore()
            let now = Date.now
            let events = store.events(matching: store.predicateForEvents(withStart: now.addingTimeInterval(-3600), end: now.addingTimeInterval(900), calendars: nil))
            if let event = events.filter({ !$0.isAllDay && $0.startDate <= now.addingTimeInterval(600) && $0.endDate >= now })
                .min(by: { abs($0.startDate.timeIntervalSince(now)) < abs($1.startDate.timeIntervalSince(now)) }),
               let title = event.title, !title.isEmpty {
                return title
            }
        }
        return String(localized: "Call on \(Date.now.formatted(date: .abbreviated, time: .shortened))")
    }

    #if DEBUG
    /// A call in progress for screenshots: lines heard, a hint given, nothing listening.
    func showDemoCall() {
        guard let store, state == .idle else { return }
        var meeting = Meeting(title: "Interview: senior iOS engineer", startedAt: .now.addingTimeInterval(-420), locale: "en_US",
                              topic: "A senior iOS role; Swift concurrency and SwiftUI")
        meeting.hints = [MeetingHint(text: "Say: “An **actor** protects its state by running one call at a time; I use one for a cache that many tasks read and write, and keep UI state on the **MainActor**.”",
                                     quote: "how actors keep state safe", at: .now.addingTimeInterval(-60))]
        guard (try? store.add(meeting)) != nil else { return }
        var lines: [MeetingLine] = []
        for (speaker, text, at) in [("others", "Thanks for joining. Let's start with concurrency: how do actors keep state safe in Swift?", 12.0),
                                    ("me", "An actor runs one call at a time on its state, so two tasks can't change it at once.", 25.0),
                                    ("others", "And when would you reach for a global actor instead of an ordinary one?", 41.0)] {
            let line = MeetingLine(meetingID: meeting.id, speaker: speaker, text: text, start: at, end: at + 8)
            try? store.append(line)
            lines.append(line)
        }
        current = meeting
        selected = meeting.id
        topic = meeting.topic
        currentLines = lines
        live = [.others: "For example for everything the UI touches, would you"]
        state = .recording
    }

    /// Tasks proposed for a call, for screenshots of the sheet.
    func showDemoProposals(for meeting: Meeting) {
        proposals[meeting.id] = [
            ProposedTask(title: "Raise billing-worker's memory limit to 1 Gi", details: "It was OOMKilled 14 times during the nightly export at its 512 Mi limit. Add an alert at 80% of the limit.", owner: "me"),
            ProposedTask(title: "Review the sandbox network page", details: "Leave review comments by noon, before the 2.4 release on Friday.", owner: "me"),
            ProposedTask(title: "Write the 2.4 release notes", details: "For Friday's release.", owner: "Anna"),
        ]
    }
    #endif
}

/// One answer from an agent's engine, without tools, shown as it is written.
@MainActor
enum CallAgent {
    static func ask(_ agent: AgentProfile, system: String, user: String,
                    writing: (@MainActor (String) -> Void)? = nil) async throws -> String {
        let (provider, model) = ProviderSettings.choice(for: agent.id)
        let key = try? provider.keychain.read()
        if provider.needsKey, (key ?? "").isEmpty {
            throw QuickAskFailure(String(localized: "Add an API key for \(provider.title) on Agents → Providers, or pick another agent for calls."))
        }
        var profile = agent
        ProviderSettings.configure(&profile, provider: provider, model: model)
        profile.window = await ProviderSettings.window(for: provider, model: model)
        profile.systemPrompt = system
        let runtime = AgentRuntime(backend: provider.backend(apiKey: key), tools: [], gate: RiskPolicy())
        var written = ""
        var answer = ""
        for try await event in runtime.run(profile, messages: [.user(user)]) {
            switch event {
            case .text(let fragment):
                written += fragment
                writing?(written)
            case .finished(let all):
                answer = all.last(where: { $0.role == .assistant })?.text ?? written
            default:
                break
            }
        }
        return answer.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Calls in Spotlight, found by their title, summary and what was said; a click opens the call.
enum MeetingSpotlight {
    static let domain = "tech.ai-da.studio.meetings"
    private static let prefix = "meeting:"

    private static var isOn: Bool {
        #if DEBUG
        !UserDefaults.standard.bool(forKey: "StudioDemo")
        #else
        true
        #endif
    }

    static func index(_ meeting: Meeting, lines: [MeetingLine]) {
        guard isOn else { return }
        let attributes = CSSearchableItemAttributeSet(contentType: .text)
        attributes.title = meeting.title
        attributes.contentDescription = meeting.summary.isEmpty ? lines.first.map { String($0.text.prefix(300)) } : String(meeting.summary.prefix(300))
        attributes.textContent = String((meeting.summary + "\n\n" + lines.map(\.text).joined(separator: "\n")).prefix(50_000))
        attributes.contentCreationDate = meeting.startedAt
        let item = CSSearchableItem(uniqueIdentifier: prefix + meeting.id.uuidString, domainIdentifier: domain, attributeSet: attributes)
        CSSearchableIndex.default().indexSearchableItems([item])
    }

    static func remove(_ id: Meeting.ID) {
        guard isOn else { return }
        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: [prefix + id.uuidString])
    }

    static func meetingID(from activity: NSUserActivity) -> Meeting.ID? {
        guard let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String, identifier.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(identifier.dropFirst(prefix.count)))
    }
}
