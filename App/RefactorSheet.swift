import CodeEditing
import SwiftUI

struct RefactorSheet: View {
    let action: EditorAction
    let buffer: FileBuffer
    let range: EditorRange
    let languages: ProjectLanguages
    let close: () -> Void
    @State private var choices: [EditorFix]?
    @State private var revision = -1
    var body: some View {
        VStack(alignment: .leading) {
            Text(verbatim: action == .fixes ? String(localized: "Widget actions") : action.title).font(.headline)
            if let choices {
                if choices.isEmpty { Text("No applicable actions from the language server.") }
                else {
                    List(choices.indices, id: \.self) { i in
                        let choice = choices[i]
                        Button {
                            close()
                            Task { if revision == buffer.revision { await choice.apply() } }
                        } label: {
                            HStack {
                                Image(systemName: choice.isPreferred ? "star.fill" : "wand.and.stars")
                                Text(verbatim: choice.title)
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }.disabled(revision != buffer.revision)
                }
            } else { ProgressView() }
            Spacer()
            HStack { Spacer(); Button("Cancel", action: close).keyboardShortcut(.cancelAction) }
        }.padding().frame(width: 520, height: 300)
        .task {
            revision = buffer.revision
            choices = await languages.refactorings(buffer.url, text: buffer.text, selection: range, action: action)
        }
    }
}
