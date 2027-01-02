import SwiftUI

@main
struct DeviceLayout {
    @MainActor static func main() {
        _ = NSApplication.shared
        for width: CGFloat in [280, 360, 640] {
            for height: CGFloat in [240, 560] {
                for title in ["iPhone", String(repeating: "Длинное имя устройства ", count: 10)] {
                    let panel = VStack(spacing: 0) {
                        DeviceToolbar(selection: .constant("a"), ids: ["a"], titles: ["a": title],
                                      running: ["a"], details: title, operation: nil, refresh: {}) {
                            DeviceButton("Stop", "stop.fill") {}
                        } settings: { EmptyView() }
                        Picker("Device", selection: .constant(0)) {
                            Text(verbatim: title).tag(0)
                            Text("Android").tag(1)
                        }.adaptiveSegmentedPicker()
                        DeviceScreen(selected: true, refresh: {}, running: true, busy: false,
                                     problem: title) { Color.black }
                        DeviceInput(text: .constant(title), submit: {}, enter: {}, home: {}, flutter: {})
                    }
                    let host = NSHostingController(rootView: panel)
                    let size = host.sizeThatFits(in: CGSize(width: width, height: height))
                    precondition(size.width <= width && size.height <= height, "Overflow at \(width) × \(height): \(size)")
                }
            }
        }
        print("12 device layout checks passed")
    }
}
