import CodeEditing
import StudioArt
import SwiftUI

/// Markdown drawn natively, for what trackers and agents write — a task's description, a comment: headings, lists
/// with their markers, code in a box, tables in a grid, quotes, rules, and bold, code and links inside lines, the
/// links clickable. Long text stays selectable.
struct MarkdownText: View {
    let text: String
    var font: Font = .body

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(MarkdownBlock.parse(text).enumerated()), id: \.offset) { _, block in
                view(block)
            }
        }
        .font(font)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func view(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(Self.inline(text))
                .font(level <= 1 ? .title3.weight(.semibold) : level == 2 ? .headline : .subheadline.weight(.semibold))
                .padding(.top, 6)
        case .paragraph(let text):
            Text(Self.inline(text)).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        case .item(let marker, let level, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: level > 0 && marker == "•" ? "◦" : marker)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(minWidth: 14, alignment: .trailing)
                Text(Self.inline(text)).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(level) * 18)
        case .code(_, let text):
            ScrollView(.horizontal) {
                Text(verbatim: text)
                    .font(.system(.callout, design: .monospaced))
                    .fixedSize()
                    .padding(10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(StudioColor.hairline))
        case .table(let header, let rows):
            table(header, rows)
        case .quote(let text):
            Text(Self.inline(text))
                .foregroundStyle(.secondary)
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 3) }
        case .rule:
            Divider()
        }
    }

    private func table(_ header: [String], _ rows: [[String]]) -> some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(header.indices, id: \.self) { column in
                        cell(header[column]).fontWeight(.semibold)
                    }
                }
                .background(Color.primary.opacity(0.06))
                ForEach(rows.indices, id: \.self) { row in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        ForEach(rows[row].indices, id: \.self) { column in cell(rows[row][column]) }
                    }
                    .background(row % 2 == 1 ? Color.primary.opacity(0.025) : .clear)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(StudioColor.hairline))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cell(_ text: String) -> some View {
        Text(Self.inline(text))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .overlay(alignment: .trailing) { Rectangle().fill(StudioColor.hairline).frame(width: 1) }
    }

    /// Bold, italics, code and links inside a line; what isn't Markdown stays as written.
    static func inline(_ text: String) -> AttributedString {
        var result = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
        // Code a little apart from the text around it.
        for run in result.runs where run.inlinePresentationIntent?.contains(.code) == true {
            result[run.range].backgroundColor = Color.primary.opacity(0.08)
        }
        // Bare addresses, as trackers leave them, clickable too.
        let plain = String(result.characters)
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for match in detector.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
                guard let url = match.url, let range = Range(match.range, in: plain),
                      let lower = AttributedString.Index(range.lowerBound, within: result),
                      let upper = AttributedString.Index(range.upperBound, within: result),
                      result[lower..<upper].runs.allSatisfy({ $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true })
                else { continue }
                result[lower..<upper].link = url
            }
        }
        return result
    }
}
