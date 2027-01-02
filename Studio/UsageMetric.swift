import SwiftUI

struct UsageMetric: View {
    let title: LocalizedStringKey
    let value: Int

    init(_ title: LocalizedStringKey, _ value: Int) {
        self.title = title
        self.value = value
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Text(verbatim: value.formatted()).monospacedDigit().fixedSize().textSelection(.enabled)
        }
    }
}
