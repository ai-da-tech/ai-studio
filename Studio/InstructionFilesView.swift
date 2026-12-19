import AppKit
import Store
import SwiftUI
import UniformTypeIdentifiers

struct InstructionFilesView: View {
    @Binding var files: [InstructionFile]
    @State private var problem: String?
    @State private var preview: InstructionFile?
    @State private var replacement: InstructionFile?

    init(files: Binding<[InstructionFile]>) { _files = files }

    init(handle: String, rules: Binding<ProjectRules>) {
        self.init(files: Binding(
            get: { rules.wrappedValue.instructionFiles[handle] ?? [] },
            set: { rules.wrappedValue.instructionFiles[handle] = $0.isEmpty ? nil : $0 }
        ))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(files) { file in
                HStack {
                    Button { preview = file } label: {
                        Label { Text(verbatim: file.name).lineLimit(1).truncationMode(.middle) } icon: {
                            Image(systemName: "doc.text")
                        }
                    }
                    Spacer()
                    Button { files.removeAll { $0.id == file.id } } label: {
                        Label("Remove attachment", systemImage: "xmark.circle").labelStyle(.iconOnly)
                    }
                    .help("Remove attachment")
                }
            }
            Button(action: choose) { Label("Attach Markdown…", systemImage: "paperclip") }
                .font(.callout)
                .foregroundStyle(.tint)
                .help("A copy is saved with the instructions. Attach the same filename again to update it.")
            if let problem { Text(verbatim: problem).font(.caption).foregroundStyle(.red) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .buttonStyle(.borderless)
        .popover(item: $preview) { file in
            ScrollView {
                Text(verbatim: file.text).font(.body.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            .frame(width: 440, height: 320)
        }
        .alert("Replace the attached Markdown file?", isPresented: Binding(
            get: { replacement != nil }, set: { if !$0 { replacement = nil } }
        ), presenting: replacement) { file in
            Button("Replace") {
                if let index = files.firstIndex(where: { $0.id == file.id }) { files[index] = file }
            }
            Button("Cancel", role: .cancel) {}
        } message: { file in Text(verbatim: file.name) }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["md", "markdown"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        problem = nil
        do {
            let file = try InstructionFile(contentsOf: url)
            if files.contains(where: { $0.id == file.id }) { replacement = file }
            else { files.append(file) }
        } catch InstructionFile.Problem.tooLarge {
            problem = String(localized: "Choose a Markdown file up to 128 KB.")
        } catch InstructionFile.Problem.invalid {
            problem = String(localized: "Choose a nonempty UTF-8 Markdown file (.md or .markdown).")
        } catch {
            problem = error.localizedDescription
        }
    }
}
