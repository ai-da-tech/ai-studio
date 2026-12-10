import AgentKit
import StudioArt
import SwiftUI

/// A run as the chat shows it: the tool steps as a dense table, then the answer as it streams.
struct RunView: View {
    let transcript: RunTranscript

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !transcript.steps.isEmpty || transcript.isThinking {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(transcript.steps) { step in
                        StepRow(step: step)
                            .transition(.opacity.combined(with: .move(edge: .leading)))
                    }
                    if transcript.isThinking { ThinkingRow() }
                }
                .animation(.snappy, value: transcript.steps)
            }
            if !transcript.text.isEmpty {
                Text(answer)
                    .font(.body)
                    .lineSpacing(3)
                    .textSelection(.enabled)
            }
        }
    }
}

extension RunView {
    /// The answer with a caret in the accent while it still streams.
    private var answer: AttributedString {
        var answer = AttributedString(transcript.text)
        if !transcript.isFinished {
            var caret = AttributedString(" ▍")
            caret.foregroundColor = StudioColor.accent
            answer += caret
        }
        return answer
    }
}

private struct StepRow: View {
    let step: RunTranscript.Step

    var body: some View {
        HStack(spacing: 8) {
            mark
                .frame(width: 16)
            Text(verbatim: step.tool)
                .foregroundStyle(StudioColor.identifier)
                .frame(width: 104, alignment: .leading)
            Text(verbatim: step.subject)
                .foregroundStyle(.secondary)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if let duration = step.duration {
                Text(Duration.seconds(duration), format: .units(allowed: [.seconds], width: .narrow, fractionalPart: .show(length: 1)))
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.caption.monospaced())
        .lineLimit(1)
        .frame(height: 24)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var mark: some View {
        switch step.state {
        case .running: ProgressView().controlSize(.mini)
        case .done: Image(systemName: "checkmark").foregroundStyle(StudioColor.success)
        case .failed: Image(systemName: "xmark").foregroundStyle(StudioColor.failure)
        case .denied: Image(systemName: "hand.raised").foregroundStyle(StudioColor.waiting)
        case .stopped: Image(systemName: "stop.circle").foregroundStyle(.secondary)
        }
    }
}

private struct ThinkingRow: View {
    var body: some View {
        HStack(spacing: 8) {
            HaloMark(isThinking: true)
                .frame(width: 14, height: 14)
                .frame(width: 16)
            Text("thinking")
                .foregroundStyle(StudioColor.identifier)
                .frame(width: 104, alignment: .leading)
            Text("writing the answer…")
                .foregroundStyle(.secondary)
            Spacer()
        }
        .font(.caption.monospaced())
        .frame(height: 24)
    }
}

#if DEBUG
extension RunTranscript {
    /// A run caught mid-answer, for previews.
    static var preview: RunTranscript {
        var transcript = RunTranscript()
        let start = Date.now
        let calls = [
            (ToolCall(id: "1", name: "xcodebuild", arguments: .object(["command": .string("build -scheme AI Studio")])), 8.0, false),
            (ToolCall(id: "2", name: "read_file", arguments: .object(["path": .string("Sources/AgentKit/AgentRuntime.swift")])), 0.1, false),
            (ToolCall(id: "3", name: "git.log", arguments: .object(["command": .string("-n 5 --oneline")])), 0.2, false)
        ]
        var clock = start
        for (call, seconds, failed) in calls {
            transcript.apply(.toolStarted(call), at: clock)
            clock += seconds
            transcript.apply(.toolFinished(call, ToolResult("", isError: failed)), at: clock)
        }
        transcript.apply(.text("The build fails at AgentRuntime.swift:57: the closure captures self from another actor"))
        return transcript
    }
}

#Preview("Run") {
    RunView(transcript: .preview)
        .padding(18)
        .frame(width: 680)
}
#endif
