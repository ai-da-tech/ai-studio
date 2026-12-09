import AgentKit
import BuiltinTools
import Calls
import CoreSpotlight
import EventKit
import Foundation
import Observation
import Store
import UniformTypeIdentifiers

/// Listening to calls: one recording at a time, transcribed on this Mac line by line into its meeting, then
/// summed up by the default agent when it ends — the only step that sends the words anywhere.
@MainActor
@Observable
final class CallRecorder {
    enum State: Equatable {
        case idle, starting, recording, stopping
    }

    private(set) var state = State.idle
    private(set) var meetings: [Meeting] = []
    /// The meeting being recorded.
    private(set) var current: Meeting?
    /// What each side is saying right now, not final yet.
    private(set) var live: [Speaker: String] = [:]
    private(set) var errorMessage: String?
    private(set) var summarizing: Set<Meeting.ID> = []
    /// The meeting the Calls page shows.
    var selected: Meeting.ID?

    /// The language calls are transcribed in, such as `ru_RU`.
    var language: String {
        didSet { UserDefaults.standard.set(language, forKey: "calls.language") }
    }
    /// Whether the Mac's sound — the others — is recorded, or only the microphone.
    var withSystemAudio: Bool {
        didSet { UserDefaults.standard.set(withSystemAudio, forKey: "calls.systemAudio") }
    }

    /// The words of the user's calls recognition doesn't know, one a line, with how they come out wrong.
    var glossaryText: String {
        didSet {
            UserDefaults.standard.set(glossaryText, forKey: "calls.glossary")
            glossary = Glossary(glossaryText)
        }
    }
    private(set) var glossary: Glossary
    /// Whether the default agent gives hints while a call is recorded — the recent lines go to its model.
    var hintsOn: Bool {
        didSet { UserDefaults.standard.set(hintsOn, forKey: "calls.hints") }
    }
    /// Hints for the call being recorded, newest first.
    private(set) var hints: [CallHint] = []
    private(set) var hinting = false
    private var lastHint = Date.distantPast
    /// The call's last lines, for the hints.
    private var recent: [String] = []

    /// Whether each side's sound is kept with the meeting, beside its transcript; off unless the user turns it on.
    var keepsAudio: Bool {
        didSet { UserDefaults.standard.set(keepsAudio, forKey: "calls.keepAudio") }
    }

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

    /// The languages offered first; Speech on this Mac knows many more.
    static let languages = ["ru_RU", "en_US", "uk_UA", "de_DE", "fr_FR", "es_ES", "it_IT", "pl_PL", "pt_BR", "zh_CN", "ja_JP"]

    private let store: MeetingStore?
    private var session: CallSession?
    private var listening: Task<Void, Never>?

    init(store: MeetingStore?) {
        self.store = store
        let preferred = Locale.preferredLanguages.first.map { Locale(identifier: $0) }
        let fallback = Self.languages.first { $0.hasPrefix(preferred?.language.languageCode?.identifier ?? "en") } ?? "en_US"
        language = UserDefaults.standard.string(forKey: "calls.language") ?? fallback
        withSystemAudio = UserDefaults.standard.object(forKey: "calls.systemAudio") as? Bool ?? true
        glossaryText = UserDefaults.standard.string(forKey: "calls.glossary") ?? ""
        glossary = Glossary(UserDefaults.standard.string(forKey: "calls.glossary") ?? "")
        keepsAudio = UserDefaults.standard.bool(forKey: "calls.keepAudio")
        hintsOn = UserDefaults.standard.bool(forKey: "calls.hints")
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

    /// The meeting's lines now and after each one added, until the caller's task ends.
    func watchLines(of id: Meeting.ID, _ update: @escaping ([MeetingLine]) -> Void) async {
        guard let store else { return }
        do { for try await lines in store.lineChanges(of: id) { update(lines) } } catch {}
    }

    func toggle() {
        if isRecording { stop() } else { start() }
    }

    func start() {
        guard let store, state == .idle else { return }
        state = .starting
        errorMessage = nil
        live = [:]
        hints = []
        recent = []
        lastHint = .distantPast
        let meeting = Meeting(title: Self.title(), locale: language)
        Task {
            do {
                let session = try await CallSession.start(locale: Locale(identifier: language), source: withSystemAudio ? .microphoneAndSystem : .microphone,
                                                         glossary: glossary, recordings: keepsAudio ? Self.recordings(of: meeting.id) : nil)
                try store.add(meeting)
                self.session = session
                current = meeting
                selected = meeting.id
                state = .recording
                // Ends with the session's stream, when the call is stopped.
                listening = Task {
                    for await heard in session.heard {
                        self.take(heard, in: meeting.id)
                    }
                }
            } catch {
                errorMessage = error.localizedDescription
                state = .idle
            }
        }
    }

    private func take(_ heard: HeardText, in meeting: Meeting.ID) {
        if heard.isFinal {
            live[heard.speaker] = nil
            guard !heard.text.isEmpty else { return }
            let text = glossary.apply(to: heard.text)
            try? store?.append(MeetingLine(meetingID: meeting, speaker: heard.speaker.rawValue, text: text, start: heard.start, end: heard.end))
            recent.append((heard.speaker == .me ? "Me: " : "Others: ") + text)
            if recent.count > 40 { recent.removeFirst(recent.count - 40) }
            if heard.speaker == .others { hint() }
        } else {
            live[heard.speaker] = glossary.apply(to: heard.text)
        }
    }

    func stop() {
        guard state == .recording, let session, var meeting = current else { return }
        state = .stopping
        Task {
            await session.stop()
            await listening?.value
            meeting.endedAt = .now
            try? store?.update(meeting)
            self.session = nil
            current = nil
            live = [:]
            state = .idle
            let lines = (try? store?.lines(of: meeting.id)) ?? []
            MeetingSpotlight.index(meeting, lines: lines)
            if !lines.isEmpty { summarize(meeting) }
        }
    }

    func rename(_ meeting: Meeting, to title: String) {
        var meeting = meeting
        meeting.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !meeting.title.isEmpty else { return }
        try? store?.update(meeting)
    }

    func remove(_ meeting: Meeting) {
        guard meeting.id != current?.id else { return }
        try? store?.remove(meeting.id)
        try? FileManager.default.removeItem(at: Self.recordings(of: meeting.id))
        MeetingSpotlight.remove(meeting.id)
        if selected == meeting.id { selected = nil }
    }

    /// Asks the default agent for what came of the meeting; the transcript goes to its model.
    func summarize(_ meeting: Meeting) {
        guard let store, !summarizing.contains(meeting.id) else { return }
        summarizing.insert(meeting.id)
        Task {
            defer { summarizing.remove(meeting.id) }
            let lines = (try? store.lines(of: meeting.id)) ?? []
            guard !lines.isEmpty else { return }
            do {
                var updated = meeting
                updated.summary = try await Self.summary(of: Meeting.transcript(lines, me: String(localized: "Me"), others: String(localized: "Others")))
                try store.update(updated)
                MeetingSpotlight.index(updated, lines: lines)
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// After the others said something, at most every 20 seconds: what might help the user answer.
    private func hint() {
        guard hintsOn, !hinting, Date.now.timeIntervalSince(lastHint) > 20 else { return }
        hinting = true
        lastHint = .now
        let transcript = recent.joined(separator: "\n")
        let terms = glossary.terms
        Task {
            defer { hinting = false }
            do {
                let answer = try await Self.ask(system: Self.hintPrompt + (terms.isEmpty ? "" : "\nThe user's glossary: " + terms.joined(separator: ", ")),
                                                user: "The call so far, last lines at the end:\n\n" + transcript)
                guard let hint = CallHint(answer: answer), state == .recording else { return }
                hints.insert(hint, at: 0)
                if hints.count > 6 { hints.removeLast(hints.count - 6) }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private static let hintPrompt = """
    You quietly help the user during a live call, shown in a small panel they glance at. "Me" is the user; \
    "Others" is everyone else. The transcript comes from speech recognition, so some words are wrong.
    Look at what the others said last. If they asked something or brought up something the user may need — a \
    fact, a number, a term, an answer, a question worth asking back — give at most two hints of one short line \
    each, as "- " lines, in the transcript's language. If nothing would help right now, answer exactly NONE. \
    Don't repeat what was said, don't sum up, don't invent facts about the user's work.
    """

    private static func summary(of transcript: String) async throws -> String {
        try await ask(system: """
        You sum up meetings from their transcript. "Me" is the user; "Others" is everyone else on the call, \
        not told apart. The transcript was made by speech recognition, so some words are wrong: read through them.
        Write in the transcript's language, in plain text with "- " lists and **bold** headings, without tables:
        **In short** — two to four sentences.
        **Decisions** — what was agreed.
        **Action items** — who does what, by when, as said.
        **Open questions** — what was left unanswered.
        Leave out a heading with nothing under it. Don't invent anything that wasn't said.
        """, user: "Transcript:\n\n" + transcript)
    }

    /// One answer from the default agent's model, without tools.
    private static func ask(system: String, user: String) async throws -> String {
        let agent = AgentProfile.general
        let (provider, model) = ProviderSettings.choice(for: agent.id)
        let key = try? provider.keychain.read()
        if provider.needsKey, (key ?? "").isEmpty {
            throw QuickAskFailure(String(localized: "Add an API key for \(provider.title) in Settings to sum up calls."))
        }
        var profile = agent
        ProviderSettings.configure(&profile, provider: provider, model: model)
        profile.window = await ProviderSettings.window(for: provider, model: model)
        profile.systemPrompt = system
        let runtime = AgentRuntime(backend: provider.backend(apiKey: key), tools: [], gate: RiskPolicy())
        var answer = ""
        for try await event in runtime.run(profile, messages: [.user(user)]) {
            if case .finished(let all) = event { answer = all.last(where: { $0.role == .assistant })?.text ?? "" }
        }
        return answer.trimmingCharacters(in: .whitespacesAndNewlines)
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
}

/// A hint for the call: a line or two from the default agent.
struct CallHint: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let at = Date.now

    /// Nil when the agent had nothing to say.
    init?(answer: String) {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.uppercased().trimmingCharacters(in: .punctuationCharacters) != "NONE" else { return nil }
        self.text = text
    }
}

/// Meetings in Spotlight, found by their title, summary and what was said.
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
