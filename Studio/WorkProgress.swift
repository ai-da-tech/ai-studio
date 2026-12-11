import AppKit
import BuiltinTools
import StudioArt
import SwiftUI

/// Work that takes a while — an engine or a sandbox starting — with what it prints, line by line: a line ending in a
/// carriage return is replaced by the next, as a terminal shows a progress bar, and colours are left out.
@MainActor @Observable
final class WorkLog {
    let title: String
    let started = Date.now
    private(set) var lines: [String] = []
    private(set) var ended: Date?
    private(set) var failure: String?
    /// The line being printed, not yet ended.
    private var partial = ""
    /// The last line ended with a carriage return: the next one takes its place.
    private var replacesLast = false

    static let kept = 500

    init(_ title: String) {
        self.title = title
    }

    var isRunning: Bool { ended == nil }

    /// Runs `work`, the output of the programs it starts going to this log; false when it failed.
    @discardableResult
    func run(_ work: @escaping @Sendable () async throws -> Void) async -> Bool {
        do {
            try await LiveOutput.watching({ [weak self] text in Task { @MainActor in self?.hear(text) } }) { try await work() }
            end(nil)
            return true
        } catch {
            end(error.localizedDescription)
            return false
        }
    }

    func hear(_ text: String) {
        for character in Self.plain(text) {
            switch character {
            case "\n", "\r\n":
                commit(partial)
                partial = ""
                replacesLast = false
            case "\r":
                commit(partial)
                partial = ""
                replacesLast = true
            default:
                partial.append(character)
            }
        }
    }

    func end(_ failure: String?) {
        if !partial.isEmpty { commit(partial); partial = "" }
        self.failure = failure
        ended = .now
    }

    private func commit(_ line: String) {
        let line = line.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return }
        if replacesLast, !lines.isEmpty { lines[lines.count - 1] = line } else { lines.append(line) }
        if lines.count > Self.kept { lines.removeFirst(lines.count - Self.kept) }
    }

    /// Text without terminal colours and cursor moves.
    static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
    }
}

/// A `WorkLog` shown: a spinner, what is being done and for how long, the last line printed, and every line on
/// asking — opened by itself when the work fails.
struct WorkProgressView: View {
    let log: WorkLog
    @State private var showsDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if log.isRunning {
                    ProgressView().controlSize(.small)
                } else if log.failure != nil {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(StudioColor.failure)
                } else {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.success)
                }
                Text(verbatim: log.title).fontWeight(.medium)
                TimelineView(.periodic(from: log.started, by: 1)) { context in
                    Text(verbatim: Self.duration((log.ended ?? context.date).timeIntervalSince(log.started)))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !log.lines.isEmpty {
                    Button(showsDetails ? "Hide Details" : "Details") { withAnimation(.snappy) { showsDetails.toggle() } }
                        .buttonStyle(.link)
                }
            }
            if let failure = log.failure {
                Text(verbatim: failure)
                    .font(.callout)
                    .foregroundStyle(StudioColor.failure)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !showsDetails, log.isRunning, let last = log.lines.last {
                Text(verbatim: last)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .contentTransition(.opacity)
                    .animation(.easeOut(duration: 0.15), value: last)
            }
            if showsDetails {
                WorkLogLines(lines: log.lines)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(12)
        .frame(maxWidth: 640, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onChange(of: log.failure) { _, failure in if failure != nil { withAnimation(.snappy) { showsDetails = true } } }
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let whole = max(0, Int(seconds))
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}

/// Every line printed, following the end as lines come, with Copy.
private struct WorkLogLines: View {
    let lines: [String]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(verbatim: lines.joined(separator: "\n"))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                Color.clear.frame(height: 1).id("end")
            }
            .frame(height: 180)
            .background(Color.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(alignment: .topTrailing) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy")
                .padding(6)
            }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: lines.count) { proxy.scrollTo("end", anchor: .bottom) }
        }
    }
}
