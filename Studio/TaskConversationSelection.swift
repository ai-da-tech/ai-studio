import AppKit
import SwiftUI

extension EnvironmentValues {
    @Entry var selectTaskConversation: Binding<Bool>? = nil
}

/// A snapshot so streaming and history updates cannot move a selection across messages.
struct TaskConversationSelection: View {
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 12) {
            ConversationText(text: text)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Copy") {
                    NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom])
        }
        .frame(minWidth: 480, idealWidth: 680, minHeight: 320, idealHeight: 520)
    }
}

private struct ConversationText: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.textContainerInset = NSSize(width: 14, height: 14)
        view.font = .systemFont(ofSize: NSFont.systemFontSize)
        view.string = text
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(view)
            view.selectAll(nil)
            view.scrollRangeToVisible(NSRange(location: 0, length: 0))
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}
}
