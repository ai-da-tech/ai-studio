import CodeEditing
import Environments
import Observation
import StudioArt
import SwiftUI
import SourceControl

/// A file's diff against HEAD: removed lines red, added green, each with its old and new numbers.
struct DiffView: View {
    let shown: ProjectChanges.Shown
    /// The file at its first changed line, for the editor chosen in Settings.
    let editorTarget: EditorTarget?
    let open: (() -> Void)?
    var changes: ProjectChanges?
    /// Sends a note about the file to the task's agent; nil without a task to send it to, or while it works.
    var sendBack: ((String) -> Void)?
    /// A file in conflict: its Merge… window. Accept would `git add` it markers and all, so it isn't offered.
    var settle: (() -> Void)?
    @State private var editorProblem: String?
    @AppStorage("DiffSideBySide") private var sideBySide = false
    @State private var confirmsRevert = false
    @State private var writesNote = false
    @State private var note = ""
    /// The change the view scrolled to last, among the diff's hunks; and the row asked for, which the lines scroll to.
    @State private var hunk = 0
    @State private var target: Int?
    /// Where the diff's text scrolls: the row a change starts at, asked for anew each jump.
    @State private var scrollRequest: DiffScroll?
    /// Side by side's two columns scroll together.
    @State private var scrollLink = DiffScrollLink()

    /// The rows the changes start at, in the layout shown.
    private var hunkRows: [Int] {
        guard let diff = shown.diff, !diff.isBinary else { return [] }
        if sideBySide { return SideBySide.rows(diff).enumerated().filter { $0.element.hunk != nil }.map(\.offset) }
        return diff.lines.enumerated().filter { $0.element.kind == .hunk }.map(\.offset)
    }

    private func jump(_ by: Int) {
        let rows = hunkRows
        guard !rows.isEmpty else { return }
        hunk = min(max(hunk + by, 0), rows.count - 1)
        target = rows[hunk]
    }

    /// From file to file and from change to change, without going back to the list.
    @ViewBuilder private var navigation: some View {
        if let changes, let position = changes.position, position.count > 1 {
            ControlGroupBox {
                Button { changes.step(-1) } label: { Image(systemName: "chevron.up") }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                    .help("Previous file (⌥⌘↑)")
                    .accessibilityLabel("Previous file")
                Text(verbatim: "\(position.index + 1) / \(position.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 2)
                    .help("The file among the changed ones")
                Button { changes.step(1) } label: { Image(systemName: "chevron.down") }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    .help("Next file (⌥⌘↓)")
                    .accessibilityLabel("Next file")
            }
        }
        let count = hunkRows.count
        if count > 1 {
            ControlGroupBox {
                Button { jump(-1) } label: { Image(systemName: "arrow.up.to.line") }
                    .keyboardShortcut(.upArrow, modifiers: [.option])
                    .disabled(hunk == 0)
                    .help("Previous change in the file (⌥↑)")
                    .accessibilityLabel("Previous change")
                Button { jump(1) } label: { Image(systemName: "arrow.down.to.line") }
                    .keyboardShortcut(.downArrow, modifiers: [.option])
                    .disabled(hunk >= count - 1)
                    .help("Next change in the file (⌥↓)")
                    .accessibilityLabel("Next change")
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(verbatim: shown.file.letter)
                    .font(.code().weight(.bold))
                    .foregroundStyle(shown.file.kind.color)
                Text(verbatim: shown.file.path)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let diff = shown.diff, !diff.isBinary {
                    Text(verbatim: "+\(diff.added)").foregroundStyle(StudioColor.success)
                    Text(verbatim: "−\(diff.removed)").foregroundStyle(StudioColor.failure)
                }
                Spacer()
                navigation
                Picker("Layout", selection: $sideBySide) {
                    Image(systemName: "rectangle").tag(false).help("Unified")
                    Image(systemName: "rectangle.split.2x1").tag(true).help("Side by Side")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                if let editorProblem {
                    Text(verbatim: editorProblem)
                        .font(.caption)
                        .foregroundStyle(StudioColor.waiting)
                        .lineLimit(1)
                }
                // Yours, Theirs and Mark Resolved are in the bar over the page, by each file in conflict: not twice.
                if shown.file.kind == .conflicted, let settle {
                    if let open {
                        Button(action: open) { Image(systemName: "doc.text") }
                            .buttonStyle(.borderless)
                            .help("Open the file to settle it by hand, then Mark Resolved")
                            .accessibilityLabel("Open File")
                    }
                    Button("Merge…", action: settle)
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .help("Settle each conflict: Yours, Theirs or both")
                        .fixedSize()
                } else {
                diffActions
                }
            }
            .font(.callout.monospacedDigit())
            .padding(.horizontal, 16)
            .frame(height: 40)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            content
                .onChange(of: target) { _, row in
                    guard let row else { return }
                    scrollRequest = DiffScroll(line: row)
                    target = nil
                }
        }
        // Another file, or the other layout, starts from its first change.
        .onChange(of: shown.file.path) { hunk = 0 }
        .onChange(of: sideBySide) { hunk = 0 }
    }

    /// Open, the editor, Send Back, Reject and Accept: what a changed file's diff offers.
    @ViewBuilder private var diffActions: some View {
                ControlGroupBox {
                    if let open {
                        Button(action: open) { Image(systemName: "doc.text") }
                            .help("Open File")
                            .accessibilityLabel("Open File")
                    }
                    ExternalEditorButton(target: editorTarget, problem: $editorProblem)
                    if changes != nil, let sendBack {
                        Button { writesNote = true } label: { Image(systemName: "arrowshape.turn.up.left") }
                            .help("Send back: ask the task’s agent to change this file")
                            .accessibilityLabel("Send Back…")
                            .popover(isPresented: $writesNote, arrowEdge: .bottom) {
                                VStack(alignment: .trailing, spacing: 10) {
                                    TextField("What should change", text: $note, prompt: Text("What should change in this file"), axis: .vertical)
                                        .lineLimit(3...8)
                                        .frame(width: 320)
                                    Button("Send") {
                                        sendBack(note)
                                        note = ""
                                        writesNote = false
                                    }
                                    .keyboardShortcut(.defaultAction)
                                    .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }
                                .padding(14)
                            }
                    }
                    if changes != nil {
                        Button { confirmsRevert = true } label: { Image(systemName: "arrow.uturn.backward") }
                            .help("Reject: throw this change away")
                            .accessibilityLabel("Reject…")
                    }
                }
                if let changes {
                    Color.clear.frame(width: 0, height: 0)
                        .confirmationDialog("Throw away the changes to \((shown.file.path as NSString).lastPathComponent)?", isPresented: $confirmsRevert) {
                            Button("Reject Changes", role: .destructive) { changes.revert(shown.file, in: shown.root) }
                        } message: {
                            Text(shown.file.kind == .untracked || shown.file.kind == .added ? "The new file is deleted." : "The file goes back to the last commit.")
                        }
                    Button { changes.toggleStaged(shown.file, in: shown.root) } label: {
                        Label(shown.file.isStaged ? "Unaccept" : "Accept", systemImage: shown.file.isStaged ? "checkmark.circle.fill" : "checkmark")
                    }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(shown.file.isStaged ? .secondary : StudioColor.success)
                        .help(shown.file.isStaged ? "Unaccept: untick this file, so the next commit leaves it out" : "Accept: tick this file for the next commit (it goes into the index). Nothing is committed until you press Commit")
                }
    }

    @ViewBuilder private var content: some View {
        if let error = shown.error {
            Text(verbatim: error)
                .font(.code())
                .foregroundStyle(StudioColor.failure)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if let diff = shown.diff {
            if diff.isBinary {
                note("A binary file; there is no text to compare.")
            } else if diff.lines.isEmpty {
                note("No differences.")
            } else {
                // One text a column, so lines are selected across and copied as code (the user, 2026-12-14).
                if sideBySide {
                    let rows = SideBySide.rows(diff)
                    HStack(spacing: 0) {
                        DiffText(lines: rows.map { row in row.hunk.map { DiffTextLine($0, runs: nil) } ?? row.left.map { DiffTextLine($0, runs: runs(for: $0, in: shown)) } ?? DiffTextLine() },
                                 numbers: .old, scroll: scrollRequest, linked: scrollLink, version: changes.map { "\($0.diffRevision)" })
                        Rectangle().fill(StudioColor.hairline).frame(width: 1)
                        DiffText(lines: rows.map { row in row.hunk.map { DiffTextLine($0, runs: nil) } ?? row.right.map { DiffTextLine($0, runs: runs(for: $0, in: shown)) } ?? DiffTextLine() },
                                 numbers: .new, scroll: scrollRequest, linked: scrollLink, version: changes.map { "\($0.diffRevision)" })
                    }
                } else {
                    DiffText(lines: diff.lines.map { DiffTextLine($0, runs: runs(for: $0, in: shown)) }, scroll: scrollRequest, version: changes.map { "\($0.diffRevision)" })
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A line's text in the theme's colours where its file was coloured, plain where not.
struct CodeText: View {
    let text: String
    let runs: [SyntaxRun]?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Text(attributed)
    }

    private var attributed: AttributedString {
        let shown = text.isEmpty ? " " : text
        var string = AttributedString(shown)
        let dark = scheme == .dark
        string.foregroundColor = Color(nsColor: JetBrainsTheme.color(for: nil, dark: dark))
        guard let runs, !runs.isEmpty else { return string }
        let utf16 = shown.utf16
        for run in runs where run.range.upperBound <= utf16.count {
            guard let lower = utf16.index(utf16.startIndex, offsetBy: run.range.lowerBound, limitedBy: utf16.endIndex),
                  let upper = utf16.index(utf16.startIndex, offsetBy: run.range.upperBound, limitedBy: utf16.endIndex),
                  let from = AttributedString.Index(lower, within: string), let to = AttributedString.Index(upper, within: string) else { continue }
            string[from..<to].foregroundColor = Color(nsColor: JetBrainsTheme.color(for: run.kind, dark: dark))
            if run.kind == .comment { string[from..<to].font = .code().italic() }
        }
        return string
    }
}

/// A diff line's colours: its line in the old or the new file.
private func runs(for line: DiffLine, in shown: ProjectChanges.Shown) -> [SyntaxRun]? {
    if let number = line.newNumber, let colours = shown.newColours, number - 1 < colours.count { return colours[number - 1] }
    if let number = line.oldNumber, let colours = shown.oldColours, number - 1 < colours.count { return colours[number - 1] }
    return nil
}

struct DiffRow: View {
    let line: DiffLine
    let runs: [SyntaxRun]?
    /// Long lines wrap within the pane instead of running on.
    var wraps = false
    /// The width every row of the diff takes, so a line's colour runs as a band to the right edge however short
    /// the line is: the widest line's, at least the pane's. Nil leaves the row its own width.
    var width: CGFloat?

    /// The width of the widest of these lines as rows draw them, numbers and marker included. The font is
    /// monospaced, so the line with the most characters is the widest; tabs count as four.
    static func contentWidth(of lines: [DiffLine]) -> CGFloat {
        guard let longest = lines.max(by: { $0.text.utf16.count < $1.text.utf16.count }) else { return 0 }
        let text = longest.text.replacingOccurrences(of: "\t", with: "    ") as NSString
        return ceil(text.size(withAttributes: [.font: CodeFont.ns(0)]).width) + 2 * (44 + 6) + 18 + 12
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            DiffNumber(value: line.oldNumber)
            DiffNumber(value: line.newNumber)
            Text(verbatim: line.kind.marker)
                .foregroundStyle(line.kind.tint)
                .frame(width: 18)
            if line.kind == .hunk || line.kind == .note {
                Text(verbatim: line.text).foregroundStyle(.secondary)
                    .lineLimit(wraps ? nil : 1)
                    .fixedSize(horizontal: !wraps, vertical: wraps)
            } else {
                CodeText(text: line.text, runs: runs)
                    .fixedSize(horizontal: !wraps, vertical: wraps)
            }
            Spacer(minLength: 0)
        }
        .font(.code())
        .padding(.vertical, 1)
        .frame(minWidth: width, alignment: .leading)
        .background(line.kind.background)
    }
}

/// Two columns: the old file's line on the left, the new one's on the right.
private struct SideBySideRow: View {
    let row: SideBySide.Row
    let shown: ProjectChanges.Shown

    var body: some View {
        if let hunk = row.hunk {
            Text(verbatim: hunk.text)
                .font(.code())
                .foregroundStyle(.secondary)
                .padding(.leading, 56)
                .padding(.vertical, 1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(hunk.kind.background)
        } else {
            HStack(alignment: .top, spacing: 0) {
                half(row.left, number: row.left?.oldNumber)
                Rectangle().fill(StudioColor.hairline).frame(width: 1)
                half(row.right, number: row.right?.newNumber)
            }
            .font(.code())
        }
    }

    private func half(_ line: DiffLine?, number: Int?) -> some View {
        HStack(alignment: .top, spacing: 0) {
            DiffNumber(value: number)
            if let line {
                CodeText(text: line.text, runs: runs(for: line, in: shown))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer()
            }
        }
        .padding(.vertical, 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(line.map { $0.kind == .context ? Color.clear : $0.kind.background } ?? Color.secondary.opacity(0.05))
    }
}

struct DiffNumber: View {
    let value: Int?

    var body: some View {
        Text(verbatim: value.map(String.init) ?? "")
            .foregroundStyle(.tertiary)
            .frame(width: 44, alignment: .trailing)
            .padding(.trailing, 6)
    }
}

extension DiffLine.Kind {
    var marker: String {
        switch self {
        case .added: "+"
        case .removed: "−"
        default: ""
        }
    }

    var tint: Color {
        switch self {
        case .added: StudioColor.success
        case .removed: StudioColor.failure
        default: .secondary
        }
    }

    var background: Color {
        switch self {
        case .added: StudioColor.success.opacity(0.13)
        case .removed: StudioColor.failure.opacity(0.13)
        case .hunk: StudioColor.accent.opacity(0.08)
        default: .clear
        }
    }
}
