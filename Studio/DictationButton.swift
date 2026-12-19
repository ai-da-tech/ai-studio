import Dictation
import Observation
import StudioArt
import SwiftUI

/// Speaking instead of typing: the microphone transcribed on this Mac by Speech's analyzer, in the language and
/// with the glossary set in Settings → Dictation; what is said is added to the text as it is finalized. Nothing leaves the Mac.
@MainActor
@Observable
final class Dictation {
    enum State: Equatable { case idle, starting, listening, stopping }

    private(set) var state = State.idle
    /// What is being said, not final yet.
    private(set) var live = ""
    private(set) var errorMessage: String?
    private var session: DictationSession?
    private var listening: Task<Void, Never>?
    /// Stop was asked for while the microphone was still being got.
    private var stopWhenStarted = false

    var isOn: Bool { state == .starting || state == .listening }

    /// Where the language and the glossary are kept (the keys are older than dictation: calls set them once).
    static let languageKey = "calls.language"
    static let glossaryKey = "calls.glossary"
    /// The languages offered; the user's own is first when nothing is chosen.
    static let languages = ["ru_RU", "en_US", "uk_UA", "de_DE", "fr_FR", "es_ES", "it_IT", "pl_PL", "pt_BR", "zh_CN", "ja_JP"]

    /// The language chosen in Settings, else the user's first.
    static var locale: Locale {
        Locale(identifier: UserDefaults.standard.string(forKey: languageKey) ?? Locale.preferredLanguages.first ?? "en_US")
    }

    func toggle(appending: @escaping @MainActor (String) -> Void) {
        if isOn { stop() } else { start(appending: appending) }
    }

    func start(appending: @escaping @MainActor (String) -> Void) {
        guard state == .idle else { return }
        state = .starting
        errorMessage = nil
        let glossary = Glossary(UserDefaults.standard.string(forKey: Self.glossaryKey) ?? "")
        Task {
            do {
                let session = try await DictationSession.start(locale: Self.locale, glossary: glossary)
                self.session = session
                state = .listening
                if stopWhenStarted {
                    stopWhenStarted = false
                    stop()
                    return
                }
                listening = Task {
                    for await heard in session.heard {
                        let text = glossary.apply(to: heard.text)
                        if heard.isFinal {
                            live = ""
                            if !text.isEmpty { appending(text) }
                        } else {
                            live = text
                        }
                    }
                }
            } catch {
                errorMessage = error.localizedDescription
                state = .idle
            }
        }
    }

    func stop() {
        if state == .starting { stopWhenStarted = true }
        guard state == .listening, let session else { return }
        state = .stopping
        Task {
            await session.stop()
            await listening?.value
            self.session = nil
            live = ""
            state = .idle
        }
    }
}

/// A microphone button that dictates into `text`, and what is being heard under it while it listens.
struct DictationButton: View {
    @Binding var text: String
    @State private var dictation = Dictation()

    var body: some View {
        HStack(spacing: 6) {
            // What is heard now, or what went wrong.
            if let status = dictation.errorMessage ?? (dictation.live.isEmpty ? nil : dictation.live) {
                Text(verbatim: status)
                    .font(.caption)
                    .foregroundStyle(dictation.errorMessage == nil ? Color.secondary : StudioColor.failure)
                    .lineLimit(1)
                    .truncationMode(.head)
            } else if dictation.state == .starting {
                Text("Getting the microphone…").font(.caption).foregroundStyle(.secondary)
            } else if dictation.state == .listening {
                Text("Listening…").font(.caption).foregroundStyle(.secondary)
            }
            Button {
                dictation.toggle { said in
                    let separator = text.isEmpty || text.hasSuffix(" ") || text.hasSuffix("\n") ? "" : " "
                    text += separator + said
                }
            } label: {
                Image(systemName: dictation.isOn ? "mic.fill" : "mic")
                    .foregroundStyle(dictation.isOn ? StudioColor.failure : .secondary)
                    .symbolEffect(.pulse, isActive: dictation.state == .listening)
            }
            .buttonStyle(.borderless)
            .disabled(dictation.state == .starting || dictation.state == .stopping)
            .help(dictation.isOn ? Text("Stop Dictating") : Text("Dictate: transcribed on this Mac. The language and the glossary are in Settings → Dictation."))
            .accessibilityLabel(dictation.isOn ? Text("Stop Dictating") : Text("Dictate"))
        }
        .onDisappear { dictation.stop() }
    }
}
