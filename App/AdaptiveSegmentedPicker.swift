import SwiftUI

extension View {
    /// Keep every choice reachable when the translated segments outgrow their row.
    func adaptiveSegmentedPicker() -> some View {
        ViewThatFits(in: .horizontal) {
            self.pickerStyle(.segmented).labelsHidden().fixedSize()
            self.pickerStyle(.menu).labelsHidden().lineLimit(1)
        }
    }
}
