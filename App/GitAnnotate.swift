import Environments
import StudioArt
import SwiftUI

/// JetBrains' Annotate: the file with who last changed each line and when, newer changes in a stronger colour;
/// a line's commit shows below with what it changed in the file.
struct AnnotateSheet: View {
    let file: String
    let host: any ProjectHost
    let finish: () -> Void

    @State private var place: GitHistory.Place?
    @State private var lines: [BlameLine] = []
    @State private var chosen: String?
    @State private var diff: FileDiff?
    @State private var loading = true
    @State private var error: String?

    private var chosenLine: BlameLine? { lines.first { $0.hash == chosen } }

    /// How old each commit is among the file's, 0 the oldest and 1 the newest, for the colour beside its lines.
    private var ages: [String: Double] {
        let dates = Dictionary(lines.filter { !$0.isUncommitted }.map { ($0.hash, $0.date) }, uniquingKeysWith: { first, _ in first })
        let sorted = dates.sorted { $0.value < $1.value }
        guard sorted.count > 1 else { return Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, 1.0) }) }
        return Dictionary(uniqueKeysWithValues: sorted.enumerated().map { ($0.element.key, Double($0.offset) / Double(sorted.count - 1)) })
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: "Annotate", subtitle: "\((file as NSString).lastPathComponent) — who last changed each line")
            Divider()
            // The file takes the sheet; the chosen line's commit a strip below it.
            annotated.frame(maxHeight: .infinity)
            Divider()
            details.frame(height: 170)
            Divider()
            HStack {
                if let error {
                    Text(verbatim: error).font(.caption).foregroundStyle(StudioColor.failure).lineLimit(3).textSelection(.enabled)
                }
                Spacer()
                Button("Close", action: finish).keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(minWidth: 960, idealWidth: 1100, minHeight: 640, idealHeight: 760)
        .task { await load() }
        .task(id: chosen) { await loadDiff() }
    }

    private var annotated: some View {
        let ages = ages
        return ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(lines) { line in
                    let first = line.number == 1 || lines[line.number - 2].hash != line.hash
                    row(line, first: first, age: ages[line.hash])
                }
            }
            .padding(.vertical, 6)
        }
        .overlay {
            if loading { ProgressView() } else if lines.isEmpty && error == nil {
                Text("The file has no lines.").foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ line: BlameLine, first: Bool, age: Double?) -> some View {
        let isChosen = chosen == line.hash
        return HStack(spacing: 0) {
            Rectangle()
                .fill(line.isUncommitted ? StudioColor.waiting : StudioColor.accent.opacity(0.15 + 0.75 * (age ?? 0)))
                .frame(width: 3)
            HStack(spacing: 8) {
                if first {
                    if line.isUncommitted {
                        Text("Not committed yet").foregroundStyle(StudioColor.waiting)
                    } else {
                        Text(verbatim: line.short).font(.code(-2)).foregroundStyle(.tertiary)
                        Text(line.date, format: .dateTime.day().month(.abbreviated).year()).monospacedDigit()
                        Text(verbatim: line.author).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(width: 270, alignment: .leading)
            .background(isChosen ? StudioColor.accent.opacity(0.16) : Color.primary.opacity(0.03))
            .help(Text(verbatim: line.isUncommitted ? "" : "\(line.summary)\n\(line.author) · \(line.short)"))
            DiffNumber(value: line.number)
            Text(verbatim: line.text.isEmpty ? " " : line.text)
                .font(.code())
                .fixedSize(horizontal: true, vertical: false)
                .padding(.trailing, 12)
            Spacer(minLength: 0)
        }
        .frame(height: 19)
        .background(isChosen ? StudioColor.accent.opacity(0.07) : .clear)
        .contentShape(Rectangle())
        .onTapGesture { chosen = line.isUncommitted ? nil : line.hash }
    }

    @ViewBuilder private var details: some View {
        if let line = chosenLine {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(verbatim: line.summary).font(.callout.weight(.semibold)).lineLimit(1)
                    Spacer()
                    Text(verbatim: line.author).foregroundStyle(.secondary)
                    Text(line.date, format: .dateTime.day().month(.abbreviated).year().hour().minute()).foregroundStyle(.secondary)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(line.hash, forType: .string)
                    } label: {
                        Label { Text(verbatim: line.short).font(.code(-2)) } icon: { Image(systemName: "doc.on.doc") }
                    }
                    .buttonStyle(.borderless)
                    .help("Copy Revision Number")
                }
                .font(.caption)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .studioGlassBar()
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                // Lines wrap, so each row's colour reaches across the strip, not only as far as its text.
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array((diff?.lines ?? []).enumerated()), id: \.offset) { _, line in
                            DiffRow(line: line, runs: nil, wraps: true)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        } else {
            Text("Click a line to see the commit that changed it.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func load() async {
        defer { loading = false }
        do {
            let place = try await GitHistory.place(of: file, on: host)
            self.place = place
            lines = try await GitRepository(root: place.repository, host: host).blame(place.path)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func loadDiff() async {
        diff = nil
        guard let place, let line = chosenLine else { return }
        do { diff = try await GitHistory.diff(of: line.commit, in: place, on: host) } catch { self.error = error.localizedDescription }
    }
}
