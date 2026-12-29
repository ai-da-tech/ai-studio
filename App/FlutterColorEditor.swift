import AppKit
import CodeEditing
import SwiftUI

struct FlutterColorEditor: View {
    let literal: FlutterColor
    let original: String
    let marks: DebugMarks
    let close: () -> Void
    @State private var color: Color
    @State private var stale = false

    init(literal: FlutterColor, original: String, marks: DebugMarks, close: @escaping () -> Void) {
        self.literal = literal
        self.original = original
        self.marks = marks
        self.close = close
        _color = State(initialValue: Color(nsColor: literal.swatch))
    }

    var body: some View {
        VStack {
            ColorPicker("Flutter color", selection: $color, supportsOpacity: true)
            if stale { Text("The file changed. Select the color again.") }
            HStack {
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Apply") {
                    guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
                    let hex = [rgb.alphaComponent, rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
                        .map { String(format: "%02X", Int((min(1, max(0, $0)) * 255).rounded())) }.joined()
                    if marks.replace(literal.digits, with: hex, expected: original) { close() }
                    else { stale = true }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding().frame(width: 300)
    }
}

extension FlutterColor {
    var swatch: NSColor {
        func component(_ shift: Int) -> CGFloat { CGFloat((argb >> shift) & 255) / 255 }
        return NSColor(srgbRed: component(16), green: component(8), blue: component(0), alpha: component(24))
    }
}
