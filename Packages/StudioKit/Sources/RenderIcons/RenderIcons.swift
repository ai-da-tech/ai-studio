import AppKit
import SwiftUI

/// Makes the app icon set from the ai-da brand book's icon, as it is:
///   swift run --package-path Packages/StudioKit studio-render-icons <brand icon.png> <AppIcon.appiconset>
/// The brand's tile fills its square; macOS wants it on the app icon grid — an 824-point body centred in
/// 1024 with a soft shadow — so it sits in the Dock as large as other apps' icons.
@main
struct RenderIcons {
    struct RenderError: Error {}

    @MainActor
    static func main() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count == 2, let brand = NSImage(contentsOfFile: arguments[0]) else {
            print("Usage: studio-render-icons <brand icon.png> <AppIcon.appiconset>")
            exit(64)
        }
        let folder = URL(fileURLWithPath: arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        var images: [[String: String]] = []
        for (size, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
            let pixels = size * scale
            let name = "icon_\(size)x\(size)@\(scale)x.png"
            try write(OnIconGrid(image: brand), side: pixels, to: folder.appending(path: name))
            images.append(["idiom": "mac", "size": "\(size)x\(size)", "scale": "\(scale)x", "filename": name])
        }
        let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
        try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
            .write(to: folder.appending(path: "Contents.json"))
        print("Icon set: \(folder.path)")
    }

    /// The brand's icon on Apple's grid.
    struct OnIconGrid: View {
        let image: NSImage

        var body: some View {
            GeometryReader { geometry in
                let side = geometry.size.width
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: side * 824 / 1024, height: side * 824 / 1024)
                    .shadow(color: .black.opacity(0.3), radius: side * 10 / 1024, y: side * 10 / 1024)
                    .frame(width: side, height: side)
            }
        }
    }

    @MainActor
    static func write(_ view: some View, side: Int, to url: URL) throws {
        let renderer = ImageRenderer(content: view.frame(width: CGFloat(side), height: CGFloat(side)))
        renderer.scale = 1
        guard let image = renderer.cgImage,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw RenderError() }
        try png.write(to: url)
    }
}
