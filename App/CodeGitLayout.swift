import SwiftUI
import StudioArt

/// Independent of the task board and the project navigation mode.
enum CodeGitLayout: String, CaseIterable, Identifiable {
    case ide, compact, studio
    static let key = "CodeGitLayout"
    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .ide: "IDE"
        case .compact: "Compact"
        case .studio: "Studio"
        }
    }
    var detail: LocalizedStringKey {
        switch self {
        case .ide: "Keep code above a resizable Git panel with changes, branches and history."
        case .compact: "Switch between files and changes in the sidebar. Open diffs beside the file tabs."
        case .studio: "Switch between code and a full Git workspace. Keep problems and terminal controls in the status bar."
        }
    }
}

struct CodeGitSettings: View {
    @AppStorage(CodeGitLayout.key) private var layout = CodeGitLayout.studio

    var body: some View {
        Section {
            HStack(spacing: 10) {
                ForEach(CodeGitLayout.allCases) { item in
                    let selected = item == layout
                    Button { layout = item } label: {
                        VStack(spacing: 7) {
                            LayoutDiagram(item: item)
                                .frame(height: 52)
                            HStack(spacing: 4) {
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected ? StudioColor.accent : Color.secondary)
                                Text(item.title).lineLimit(1)
                            }
                            .font(.callout.weight(.medium))
                        }
                        .padding(9)
                        .frame(maxWidth: .infinity)
                        .background(selected ? StudioColor.accent.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 9))
                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(selected ? StudioColor.accent : StudioColor.hairline))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(Text(item.detail))
                    .accessibilityLabel(Text(item.title))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        } header: {
            Text("Code and Git")
        } footer: {
            Text(layout.detail)
        }
    }
}

struct CodeGitCommands: Commands {
    @AppStorage(CodeGitLayout.key) private var layout = CodeGitLayout.studio
    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Menu("Code and Git") {
                Picker("Code and Git", selection: $layout) {
                    ForEach(CodeGitLayout.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.inline)
            }
        }
    }
}


private struct LayoutDiagram: View {
    let item: CodeGitLayout

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let neutral = Color.secondary.opacity(0.24)
            let accent = StudioColor.accent.opacity(0.48)
            VStack(spacing: 3) {
                if item == .studio { RoundedRectangle(cornerRadius: 2).fill(accent).frame(height: 8) }
                HStack(spacing: 3) {
                    if item != .studio { RoundedRectangle(cornerRadius: 2).fill(neutral).frame(width: 7) }
                    RoundedRectangle(cornerRadius: 2).fill(item == .compact ? accent : neutral).frame(width: width * 0.23)
                    RoundedRectangle(cornerRadius: 2).fill(neutral.opacity(0.55))
                        .overlay(alignment: .topLeading) {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach([0.3, 0.2, 0.36], id: \.self) { share in
                                    Capsule().fill(Color.secondary.opacity(0.5)).frame(width: share * width, height: 2)
                                }
                            }.padding(5)
                        }
                    if item == .studio { RoundedRectangle(cornerRadius: 2).fill(neutral).frame(width: width * 0.2) }
                }
                if item == .ide { RoundedRectangle(cornerRadius: 2).fill(accent).frame(height: 17) }
            }
        }
        .accessibilityHidden(true)
    }
}
