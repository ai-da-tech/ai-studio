import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Files the user gives with a message: a text file's text goes into the message, a picture goes in as a picture for
/// models that see — scaled down as the APIs want it — and as its description for those that don't. Every file is
/// named with its path, for agents that open files themselves.
public enum MessageAttachments {
    /// The longer side a picture is scaled to: what Claude reads without scaling it again.
    public static let longestSide = 1568

    public static func isImage(_ file: URL) -> Bool {
        UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) == true
    }

    /// The picture, at most `longestSide` on its longer side: PNG when that stays under 3.5 MB, JPEG otherwise.
    public static func image(_ file: URL, longestSide: Int = longestSide) -> ImagePart? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longestSide,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        if let png = encode(image, as: .png), png.count < 3_500_000 { return ImagePart(mediaType: "image/png", data: png) }
        return encode(image, as: .jpeg, quality: 0.85).map { ImagePart(mediaType: "image/jpeg", data: $0) }
    }

    /// A picture taken in memory, such as a screenshot, scaled and encoded as an attached one.
    public static func image(_ image: CGImage, longestSide: Int = longestSide) -> ImagePart? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: longestSide,
        ]
        guard let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        if let png = encode(scaled, as: .png), png.count < 3_500_000 { return ImagePart(mediaType: "image/png", data: png) }
        return encode(scaled, as: .jpeg, quality: 0.85).map { ImagePart(mediaType: "image/jpeg", data: $0) }
    }

    private static func encode(_ image: CGImage, as type: UTType, quality: Double? = nil) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        let properties = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary }
        CGImageDestinationAddImage(destination, image, properties)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// The user's message with its files. `sees`: the model takes pictures; otherwise each is given as
    /// `imageText` reads it (the text on it).
    public static func message(_ question: String, files: [URL], sees: Bool, imageText: (URL) -> String? = { _ in nil }) -> ModelMessage {
        guard !files.isEmpty else { return .user(question) }
        var images: [MessagePart] = []
        var text = question + "\n\nFiles the user attached:\n"
        var budget = 60_000
        var seen = Set<URL>()
        for file in files where seen.insert(file).inserted {
            text += "\n- \(file.lastPathComponent) — \(file.path(percentEncoded: false))\n"
            if isImage(file) {
                if sees, let image = image(file) {
                    images.append(.image(image))
                    text += "  A picture, given below.\n"
                } else if let read = imageText(file), !read.isEmpty {
                    let part = String(read.prefix(min(budget, 8_000)))
                    budget -= part.count
                    text += "  A picture; the text on it, read on this Mac:\n" + indented(part) + "\n"
                } else {
                    text += "  A picture, which this model can't see.\n"
                }
            } else if let content = readText(file), budget > 0 {
                let part = String(content.prefix(min(budget, 20_000)))
                budget -= part.count
                text += indented(part) + (part.count < content.count ? "\n  … cut here" : "") + "\n"
            } else {
                text += "  Not text; open it with your tools if you can.\n"
            }
        }
        return ModelMessage(role: .user, parts: [.text(text)] + images)
    }

    /// For agents that read files themselves (Claude Code, Codex): the question with the files' paths.
    public static func prompt(_ question: String, files: [URL]) -> String {
        guard !files.isEmpty else { return question }
        var seen = Set<URL>()
        return question + "\n\nFiles the user attached (open them with your tools):\n"
            + files.filter { seen.insert($0).inserted }.map { "- " + $0.path(percentEncoded: false) }.joined(separator: "\n")
    }

    private static func readText(_ file: URL) -> String? {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= 400_000, let data = try? Data(contentsOf: file), !data.contains(0) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func indented(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { "  | " + $0 }.joined(separator: "\n")
    }
}
