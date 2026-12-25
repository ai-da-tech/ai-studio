import Orchestration
import SwiftUI

struct QueueEdit: View {
    let session: AgentSession
    @State var message: TaskQueue.Message
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit queued message…").font(.headline)
            TextEditor(text: $message.text).frame(height: 130)
            ForEach(Array(message.files.enumerated()), id: \.offset) { _, url in
                Label(url.lastPathComponent, systemImage: "paperclip")
            }
            Text("The queue stays paused until you resume it.").foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    if let i = session.queued.firstIndex(where: { $0.id == message.id }) {
                        session.queued[i].text = message.text
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!session.queued.contains { $0.id == message.id } ||
                          (message.files.isEmpty && message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }.frame(width: 440).padding()
    }
}
