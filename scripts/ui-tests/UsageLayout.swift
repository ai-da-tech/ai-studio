import SwiftUI

@main
struct UsageLayout {
    @MainActor static func main() {
        _ = NSApplication.shared
        var failures = 0
        let groups = [
            ["Mark Resolved", "Accept Yours", "Accept Theirs", "Merge…"],
            ["Отметить решённым", "Принять наши", "Принять их", "Слить…"],
            ["Generate from Schema", "Check Documents", "Revert", "Save"],
            ["Обзор", "Изменения", "Комментарии", "CI", "Обсуждения в коде"],
            ["Apply", "Pop", "Branch…", "Drop…"],
            ["Approve", "Approve and Switch to Auto", "Keep Planning"],
            ["Разрешить один раз", "Разрешить для @architect", "Разрешить и включить авто", "Отклонить"],
            ["Save as Template…", "Import from File…", "Show in Finder"],
            ["Развернуть", "Копировать", "Открыть", "Запустить сейчас"],
            ["Network…", "Dismiss", "Allow"],
            ["Open on Hugging Face", "Download 13.5 GB"]
        ]
        let widths: [CGFloat] = [240, 320, 480, 680]
        let count = groups.count * widths.count
        for titles in groups {
            for width in widths {
                let bar = FlowLayout(spacing: 6, centerVertically: true) {
                    ForEach(titles, id: \.self) { title in
                        Button(title) {}.fixedSize()
                    }
                }.controlSize(.small)
                let size = NSHostingController(rootView: bar).sizeThatFits(in: CGSize(width: width, height: 300))
                if size.width > width || size.height > 300 { failures += 1 }
            }
        }
        precondition(failures == 0, "Toolbar overflows: \(failures) / \(count)")
        print("\(count) toolbar layout checks passed")
        for width in widths {
            let host = String(repeating: "long-subdomain.", count: 12) + "example.org"
            let request = FlowLayout(spacing: 8, centerVertically: true) {
                Image(systemName: "network.badge.shield.half.filled")
                Text("The sandbox wants to reach \(Text(verbatim: host).monospaced().fontWeight(.semibold))")
                    .fixedSize(horizontal: false, vertical: true)
                Button("Network…") {}
                Button("Dismiss") {}
                Button("Allow") {}.buttonStyle(.glassProminent)
            }.font(.callout).controlSize(.small)
            let size = NSHostingController(rootView: request).sizeThatFits(in: CGSize(width: width, height: 1000))
            precondition(size.width <= width && size.height > 50 && size.height < 1000, "Host layout: \(size)")
        }
        print("\(widths.count) sandbox layout checks passed")
        for width: CGFloat in [180, 240, 320, 356, 480] {
            for title in ["Cache reads", "Количество токенов, прочитанных из кеша"] {
                let panel = VStack(alignment: .leading, spacing: 4) {
                    FlowLayout(spacing: 6) {
                        Text("Answers: 134")
                        Text(verbatim: String(repeating: title + " ", count: 4))
                        Text("now")
                    }
                    UsageMetric(LocalizedStringKey(title), 180217566)
                    UsageMetric("Generated", 197)
                }.font(.callout)
                let size = NSHostingController(rootView: panel).sizeThatFits(in: CGSize(width: width, height: 1000))
                precondition(size.width <= width && size.height < 1000, "Overflow at \(width): \(size)")
            }
        }
        print("10 usage layout checks passed")
    }
}
