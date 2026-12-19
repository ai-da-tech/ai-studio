import CodeEditing
import SwiftUI

struct TestDraftSheet: View {
    let draft: TestDraft
    @Environment(\.dismiss) private var dismiss
    @State private var framework: String
    @State private var output = ""
    @State private var error: String?
    @State private var running: Task<Void, Never>?
    private enum Method { case example, local, provider }
    @State private var method: Method
    @State private var expression: String
    @State private var expected = ""
    #if !EDITOR_ONLY
    private let provider = InlineSuggestions.provider
    private let model = InlineSuggestions.model
    #endif

    init(draft: TestDraft) {
        self.draft = draft
        _framework = State(initialValue: draft.framework)
        _expression = State(initialValue: draft.functionName.map { $0 + "()" } ?? "")
        #if EDITOR_ONLY
        _method = State(initialValue: draft.exampleAvailable ? .example : .local)
        #else
        _method = State(initialValue: draft.exampleAvailable ? .example : (TestDraft.localAvailable ? .local : .provider))
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Generate Tests").font(.title2.bold())
                Spacer()
                Text(verbatim: draft.file).foregroundStyle(.secondary).lineLimit(1)
            }
            if draft.source.isEmpty {
                Text("Select a function in the editor first.")
            } else {
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: draft.source).textSelection(.enabled).font(.body.monospaced()).padding(8)
                }.frame(maxWidth: .infinity, minHeight: 50, maxHeight: 95, alignment: .topLeading)
                    .background(.background, in: RoundedRectangle(cornerRadius: 6))
                Picker("Generate with", selection: $method) {
                    if draft.exampleAvailable { Text("Input and expected result").tag(Method.example) }
                    if TestDraft.localAvailable || !draft.exampleAvailable { Text("On this Mac").tag(Method.local) }
                    #if !EDITOR_ONLY
                    Text(verbatim: provider.title + " · " + model).tag(Method.provider)
                    #endif
                }.disabled(running != nil)
                if method == .example {
                    HStack {
                        TextField("Function call", text: $expression)
                        TextField("Expected result", text: $expected)
                    }
                    Text(verbatim: draft.framework).font(.caption).foregroundStyle(.secondary)
                } else {
                    TextField("Test framework", text: $framework).disabled(running != nil)
                    if method == .local && !TestDraft.localAvailable {
                        Text("On-device generation is unavailable. Check Apple Intelligence in System Settings.")
                    }
                    if method == .provider {
                        Text("Generate sends the selection, file name and framework to this provider. Usage charges may apply.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Button("Generate") { generate() }
                        .disabled(running != nil || !canGenerate)
                    if running != nil {
                        ProgressView().controlSize(.small)
                        Button("Stop") { running?.cancel(); running = nil }
                    }
                    if let error { Text(verbatim: error).foregroundStyle(.red).lineLimit(3).textSelection(.enabled) }
                }
                TextEditor(text: $output).font(.body.monospaced()).autocorrectionDisabled()
                    .scrollContentBackground(.hidden).padding(6)
                    .frame(minHeight: 170, idealHeight: 205).disabled(running != nil)
                    .background(.background, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                    .accessibilityLabel("Generated tests")
                Text("Review imports and assertions before running these tests.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if !draft.source.isEmpty {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(output, forType: .string)
                    }.disabled(output.isEmpty || running != nil)
                    Button("Save As…") { save() }.disabled(output.isEmpty || running != nil)
                }
            }
        }
        .padding(20).frame(minWidth: 570, idealWidth: 690)
        .onDisappear { running?.cancel() }
    }

    private var canGenerate: Bool {
        if method == .example { return draft.example(expression: expression, expected: expected) != nil }
        if method == .local { return TestDraft.localAvailable }
        #if EDITOR_ONLY
        return false
        #else
        return !model.isEmpty
        #endif
    }

    private func generate() {
        error = nil
        if method == .example {
            if let result = draft.example(expression: expression, expected: expected) { output = result + "\n" }
            return
        }
        running = Task {
            defer { if !Task.isCancelled { running = nil } }
            do {
                let answer: String
                #if !EDITOR_ONLY
                if method == .provider {
                    answer = try await InlineSuggestions.generate(provider: provider, model: model,
                        instructions: TestDraft.instructions, prompt: draft.prompt(framework: framework), limit: 3000)
                } else { answer = try await draft.generateLocally(framework: framework) }
                #else
                answer = try await draft.generateLocally(framework: framework)
                #endif
                try Task.checkCancellation()
                let code = TestDraft.code(answer)
                if code.isEmpty { self.error = String(localized: "The provider returned no code.") }
                else { output = code + "\n" }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = draft.suggestedName
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try output.write(to: url, atomically: true, encoding: .utf8)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
