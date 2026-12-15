import AgentKit
import StudioArt
import SwiftUI

/// The context windows set by hand per model id, for the views that show and change them; the runs read them
/// straight from user defaults through `ModelWindows`.
@MainActor
@Observable
final class ManualModelWindows {
    static let shared = ManualModelWindows()

    private(set) var all: [String: Int] = ModelWindows().all

    func window(for model: String) -> Int? {
        _ = all
        return ModelWindows().window(for: model)
    }

    func set(_ tokens: Int?, for model: String) {
        ModelWindows().set(tokens, for: model)
        all = ModelWindows().all
    }
}

/// The chosen model's context window under its model on Providers: what its provider says, or AI Studio's guess,
/// with a field to set it by hand — kept for the model id and used wherever that model runs.
struct ModelWindowRow: View {
    let model: String
    /// What the provider's list says; nil when it doesn't.
    let reported: Int?
    /// What AI Studio takes when the provider doesn't say; nil when it takes none.
    var guess: Int?
    private var windows: ManualModelWindows { .shared }
    @State private var text = ""
    @State private var problem = false
    @FocusState private var focused: Bool

    var body: some View {
        let manual = windows.window(for: model)
        LabeledContent {
            HStack(spacing: 6) {
                if manual != nil {
                    Button("Reset") {
                        windows.set(nil, for: model)
                        text = ""
                    }
                    .buttonStyle(.link)
                    .help("Use what the provider says again")
                }
                TextField("Window", text: $text, prompt: Text(verbatim: placeholder))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(maxWidth: 140)
                    .focused($focused)
                    .onSubmit(save)
                    .foregroundStyle(problem ? StudioColor.failure : .primary)
            }
        } label: {
            Text("Context window")
            Text(note(manual: manual))
        }
        .help("How many tokens the model takes. Set it when the provider doesn’t say — the conversation is summed up before it outgrows it. Kept for this model id and used wherever it runs.")
        .onAppear(perform: load)
        .onChange(of: model) { load() }
        .onChange(of: focused) { if !focused { save() } }
        .onChange(of: text) { problem = false }
    }

    private var placeholder: String {
        if let known = reported ?? guess { return ModelOptionRows.tokens(known) }
        return String(localized: "Unknown")
    }

    private func note(manual: Int?) -> LocalizedStringKey {
        if manual != nil {
            if let reported { return "Set by hand; the provider says \(ModelOptionRows.tokens(reported))" }
            return "Set by hand"
        }
        if reported != nil { return "As the provider says" }
        if guess != nil { return "The provider doesn’t say: a guess" }
        return "The provider doesn’t say: set it so a long conversation is summed up in time"
    }

    private func load() {
        text = windows.window(for: model).map { "\($0)" } ?? ""
        problem = false
    }

    private func save() {
        let typed = text.trimmingCharacters(in: .whitespaces)
        if typed.isEmpty {
            if windows.window(for: model) != nil { windows.set(nil, for: model) }
            return
        }
        guard let tokens = ModelWindows.parse(typed), tokens >= ModelWindows.smallest else {
            problem = true
            return
        }
        windows.set(tokens, for: model)
        text = "\(tokens)"
    }
}

/// Every window set by hand, by model id, on Providers: changed and taken away here, and one added for a model
/// that isn't the default — an agent's own model.
struct ModelWindowsSection: View {
    private var windows: ManualModelWindows { .shared }
    @State private var newModel = ""
    @State private var newTokens = ""

    var body: some View {
        Section {
            ForEach(windows.all.keys.sorted(), id: \.self) { model in
                LabeledContent {
                    HStack(spacing: 8) {
                        Text(verbatim: ModelOptionRows.tokens(windows.all[model] ?? 0)).monospacedDigit()
                        Button {
                            windows.set(nil, for: model)
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Use what the provider says again")
                        .accessibilityLabel("Remove")
                    }
                } label: {
                    Text(verbatim: model).font(.code())
                }
            }
            HStack(spacing: 8) {
                TextField("Model id", text: $newModel, prompt: Text(verbatim: "qwen3-coder"))
                    .labelsHidden()
                    .font(.code())
                TextField("Tokens", text: $newTokens, prompt: Text(verbatim: "128K"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(!canAdd)
            }
        } header: {
            Text("Context windows")
        } footer: {
            Text("For models whose provider doesn’t say how many tokens they take, or says it wrong. Set once for a model id, used wherever that model runs. Type tokens as 128000, 128K or 1M.")
        }
    }

    private var canAdd: Bool {
        !newModel.trimmingCharacters(in: .whitespaces).isEmpty && (ModelWindows.parse(newTokens) ?? 0) >= ModelWindows.smallest
    }

    private func add() {
        guard canAdd, let tokens = ModelWindows.parse(newTokens) else { return }
        windows.set(tokens, for: newModel)
        newModel = ""
        newTokens = ""
    }
}
