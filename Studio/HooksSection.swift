import Store
import SwiftUI

/// Edit Project → Hooks: commands around the agents' tool calls, run where the project is.
struct HooksSection: View {
    @Bindable var draft: ProjectDraft

    var body: some View {
        Section {
            ForEach($draft.hooks) { $hook in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Picker("When", selection: $hook.event) {
                            Text("Before a call").tag(ToolHook.Event.beforeTool)
                            Text("After a call").tag(ToolHook.Event.afterTool)
                        }
                        .fixedSize()
                        TextField("Tools", text: $hook.tools, prompt: Text(verbatim: "write_file|edit_file"))
                            .font(.body.monospaced())
                        Toggle("On", isOn: $hook.isEnabled).labelsHidden()
                        Button(role: .destructive) {
                            draft.hooks.removeAll { $0.id == hook.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove hook")
                    }
                    TextField("Command", text: $hook.command, prompt: Text(verbatim: "swiftlint lint --quiet"), axis: .vertical)
                        .font(.body.monospaced())
                        .labelsHidden()
                }
                .padding(.vertical, 4)
            }
            Menu("Add Hook") {
                Button("Lint after files change") {
                    draft.hooks.append(ToolHook(event: .afterTool, tools: "write_file|edit_file", command: ""))
                }
                Button("Check before shell commands") {
                    draft.hooks.append(ToolHook(event: .beforeTool, tools: "shell", command: ""))
                }
                Button("Any tool") {
                    draft.hooks.append(ToolHook(event: .afterTool, tools: "*", command: ""))
                }
            }
            .fixedSize()
        } header: {
            Text("Hooks")
        } footer: {
            Text("A command runs where the project is, in its main folder, with the call as JSON on its input ({\"event\", \"tool\", \"input\", \"result\"}). Before a call, ending with status 2 stops it and its output tells the agent why. After a call, what it prints is added to the result, as a linter’s warnings. Tools are names separated by |, or * for any.")
        }
    }
}
