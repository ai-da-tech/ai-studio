import SwiftUI

@main
struct DeviceLayout {
    @MainActor static func main() {
        _ = NSApplication.shared
        for width: CGFloat in [280, 360, 380, 400, 640] {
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
                        DeviceScreen(selected: true, running: true, busy: false,
                                     problem: title) { Color.black }
                        DeviceInput(text: .constant(title), submitting: false, submit: {}, enter: {}, home: {}, flutter: {})
                    }
                    let host = NSHostingController(rootView: panel)
                    let size = host.sizeThatFits(in: CGSize(width: width, height: height))
                    precondition(size.width <= width && size.height <= height, "Overflow at \(width) × \(height): \(size)")
                }
            }
        }
        let long = String(repeating: "Длинное имя устройства ", count: 10)
        for width: CGFloat in [580, 800] {
            for target in [nil, long] {
                for android in [false, true] where target != nil || !android {
                    let header = DeviceInspectorHeader(target: target, android: android, phones: ["123456": long],
                                                       phone: .constant("123456"), canInstall: true,
                                                       refreshPhones: {}, install: {}, dismiss: {})
                    let size = NSHostingController(rootView: header).sizeThatFits(in: CGSize(width: width, height: 44))
                    precondition(size.width <= width && size.height <= 44, "Inspector overflow: \(size)")
                }
            }
        }
        print("20 device layout and 6 inspector checks passed")
    }
}
