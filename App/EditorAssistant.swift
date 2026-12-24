import CodeEditing
import SwiftUI

struct EditorInput: Identifiable {
    let id = UUID()
    let url: URL
    let source: String
    let range: NSRange
    let problem: String?
    let line: Int
    var selected: String { (source as NSString).substring(with: range) }
}

extension ProjectView {
    func editorInput(_ buffer: FileBuffer, line: Int, problem: String? = nil) -> EditorInput {
        let text = buffer.text as NSString
        let range = workspace.debugger.marks(for: buffer.url.path(percentEncoded: false)).selection
        let chosen = range.flatMap { $0.length > 0 && $0.upperBound <= text.length ? $0 : nil }
        return EditorInput(url: buffer.url, source: buffer.text, range: chosen ?? EditorProposal.scope(text, line: line),
                           problem: problem, line: line)
    }

    func startAssistant(_ url: URL, line: Int, problem: String? = nil) {
        if let buffer = files.buffer(url) { assistantInput = editorInput(buffer, line: line, problem: problem) }
    }
}

struct EditorAssistant: View {
    let project: ProjectView
    let buffer: FileBuffer
    let input: EditorInput
    @State private var prompt = ""
    @State private var local = true
    @State private var proposal: EditorProposal?
    @State private var accepted: Set<Int> = []
    @State private var message = ""
    @State private var running: Task<Void, Never>?
    @FocusState private var focused: Bool
    #if !EDITOR_ONLY
    private let provider = InlineSuggestions.provider
    private let model = InlineSuggestions.model
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                Image(systemName: "sparkles")
                TextField("Describe the change", text: $prompt).focused($focused)
                #if !EDITOR_ONLY
                Picker("", selection: $local) {
                    Text("On this Mac").tag(true)
                    Text(verbatim: provider.title + " · " + model).tag(false)
                }.fixedSize()
                #endif
                if running != nil { ProgressView().controlSize(.small) }
                Button("Generate") { generate() }
                    .disabled(running != nil || prompt.isEmpty || (local && !TestDraft.localAvailable))
                Button { project.assistantInput = nil } label: { Image(systemName: "xmark") }
                    .help("Close").buttonStyle(.borderless)
            }
            if local && !TestDraft.localAvailable { Text("The on-device model is unavailable.").font(.caption) }
            if !local { Text("Generate sends the instruction, file name, diagnostic and code below to the selected provider.").font(.caption) }
            if let problem = input.problem { Text(verbatim: problem).foregroundStyle(.secondary).lineLimit(3) }
            if let proposal {
                ScrollView {
                    ForEach(proposal.blocks) { block in
                        Toggle(isOn: Binding(get: { accepted.contains(block.id) }, set: {
                            if $0 { accepted.insert(block.id) } else { accepted.remove(block.id) }
                        })) {
                            VStack(alignment: .leading) {
                                Text(verbatim: "− " + block.original).foregroundStyle(.red)
                                Text(verbatim: "+ " + block.proposed).foregroundStyle(.green)
                            }.font(.code()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }.frame(maxHeight: 180)
                Button("Apply Selected Changes") {
                    let marks = project.workspace.debugger.marks(for: input.url.path(percentEncoded: false))
                    if marks.replace(input.range, with: proposal.applying(accepted), expected: input.source) {
                        project.assistantInput = nil
                    } else { message = String(localized: "The file changed. Select the code again.") }
                }.disabled(accepted.isEmpty || !buffer.text.utf8.elementsEqual(input.source.utf8))
            } else {
                ScrollView { Text(verbatim: input.selected).font(.code()).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 90)
            }
            if !message.isEmpty {
                ScrollView { Text(verbatim: message).textSelection(.enabled) }.frame(maxHeight: 110)
            }
            HStack {
                Button("Generate Tests") { project.editorTests = TestDraft(file: input.url.lastPathComponent, source: input.selected) }
                #if !EDITOR_ONLY
                Menu("Send Selection to Agent") {
                    ForEach(project.workspace.agents) { agent in
                        Button("@" + agent.id) {
                            let details = "\(prompt)\n\(input.url.path):\(input.line + 1)\n\(input.problem ?? "")\n\(input.selected)"
                            if let task = project.workspace.create(title: prompt, details: details) {
                                project.workspace.handOff(task, to: agent, note: "")
                                project.taskID = task.id
                                project.assistantInput = nil
                            }
                        }
                    }
                }.fixedSize().disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                #endif
            }
        }
        .padding(10).background(.regularMaterial)
        .onAppear { focused = true; if input.problem != nil { prompt = String(localized: "Explain Problem") } }
        .onDisappear { running?.cancel() }
    }

    private func generate() {
        let instructions = input.problem == nil
            ? "Return only the replacement code for this selection. Preserve indentation and the surrounding file structure."
            : "Explain the diagnostic and suggest a fix in the user's language."
        let request = "\(prompt)\n\(input.url.lastPathComponent)\n\(input.problem ?? "")\n\(input.selected)"
        message = ""
        proposal = nil
        running = Task {
            defer { running = nil }
            do {
                let answer: String
                #if !EDITOR_ONLY
                if !local {
                    answer = try await InlineSuggestions.generate(provider: provider, model: model, instructions: instructions,
                                                                  prompt: request, limit: 4000)
                } else { answer = try await EditorProposal.local(instructions: instructions, prompt: request) }
                #else
                answer = try await EditorProposal.local(instructions: instructions, prompt: request)
                #endif
                try Task.checkCancellation()
                if input.problem != nil { message = answer; return }
                var code = answer.hasPrefix("```") ? TestDraft.code(answer) : answer
                guard !code.isEmpty else { message = String(localized: "The provider returned no code."); return }
                if input.selected.hasSuffix("\n") && !code.hasSuffix("\n") { code += "\n" }
                let result = EditorProposal(original: input.selected, proposed: code)
                if result.blocks.isEmpty { message = String(localized: "No changes"); return }
                proposal = result
                accepted = Set(result.blocks.map(\.id))
            } catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }
}
