import AppKit
import StudioArt
import SwiftUI

/// Renders the app icon set from StudioArt:
///   swift run --package-path Packages/StudioKit studio-render-icons App/Assets.xcassets/AppIcon.appiconset [preview.png]
/// 16–32 px use the small icon; larger sizes use the standard one. A preview sheet of every icon is optional.
@main
struct RenderIcons {
    struct RenderError: Error {}

    @MainActor
    static func main() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let output = arguments.first else {
            print("Usage: studio-render-icons <AppIcon.appiconset> [preview.png]")
            exit(64)
        }
        let folder = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        var images: [[String: String]] = []
        for (size, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
            let pixels = size * scale
            let name = "icon_\(size)x\(size)@\(scale)x.png"
            let icon: HaloIcon = pixels <= 32 ? .small : .standard
            try write(AppIconCanvas(icon: icon), width: pixels, height: pixels, to: folder.appending(path: name))
            images.append(["idiom": "mac", "size": "\(size)x\(size)", "scale": "\(scale)x", "filename": name])
        }
        let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
        try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
            .write(to: folder.appending(path: "Contents.json"))
        print("Icon set: \(folder.path)")

        if arguments.count > 1 {
            let sheet = VStack(alignment: .leading, spacing: 24) {
                ForEach(Array(stride(from: 0, to: HaloIcon.allCases.count, by: 6)), id: \.self) { start in
                    HStack(spacing: 24) {
                        ForEach(HaloIcon.allCases[start..<min(start + 6, HaloIcon.allCases.count)]) { icon in
                            VStack(spacing: 10) {
                                HaloIconView(icon).frame(width: 200, height: 200)
                                Text(icon.title).font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                            }
                        }
                    }
                }
                HStack(alignment: .bottom, spacing: 24) {
                    ForEach([128, 64, 32, 16], id: \.self) { side in
                        AppIconCanvas(icon: side <= 32 ? .small : .standard).frame(width: CGFloat(side), height: CGFloat(side))
                    }
                }
            }
            .padding(32)
            .background(Color(white: 0.16))
            try write(sheet, width: 1440, height: 780, to: URL(fileURLWithPath: arguments[1]))
            print("Preview: \(arguments[1])")
        }
    }

    @MainActor
    static func write(_ view: some View, width: Int, height: Int, to url: URL) throws {
        let renderer = ImageRenderer(content: view.frame(width: CGFloat(width), height: CGFloat(height)))
        renderer.scale = 1
        guard let image = renderer.cgImage,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw RenderError() }
        try png.write(to: url)
    }
}
