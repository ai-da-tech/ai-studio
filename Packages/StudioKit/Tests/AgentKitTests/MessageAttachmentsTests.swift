import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import AgentKit

@Suite struct MessageAttachmentsTests {
    @Test func duplicateAttachmentsAreIncludedOnce() throws {
        let (folder, text, _) = try Self.files()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(MessageAttachments.prompt("Read", files: [text, text]) == MessageAttachments.prompt("Read", files: [text]))
        #expect(MessageAttachments.message("Read", files: [text, text], sees: false)
                == MessageAttachments.message("Read", files: [text], sees: false))
    }

    /// A folder with a text file and a 3000×1000 picture.
    static func files() throws -> (folder: URL, text: URL, picture: URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "MessageAttachments-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let text = folder.appending(path: "notes.md")
        try "# Notes\nline two".write(to: text, atomically: true, encoding: .utf8)
        let picture = folder.appending(path: "shot.png")
        let context = try #require(CGContext(data: nil, width: 3000, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 3000, height: 1000))
        let destination = try #require(CGImageDestinationCreateWithURL(picture as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return (folder, text, picture)
    }

    @Test func givesTextAndPicturesToModelsThatSee() throws {
        let (folder, text, picture) = try Self.files()
        defer { try? FileManager.default.removeItem(at: folder) }
        let message = MessageAttachments.message("What is this?", files: [text, picture], sees: true)
        #expect(message.role == .user)
        #expect(message.text.hasPrefix("What is this?"))
        #expect(message.text.contains("  | # Notes\n  | line two"))
        #expect(message.text.contains(picture.path(percentEncoded: false)))
        guard case .image(let image) = message.parts.last else { Issue.record("no picture"); return }
        #expect(image.mediaType == "image/png")
        let scaled = try #require(CGImageSourceCreateWithData(image.data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(scaled.width == MessageAttachments.longestSide && scaled.height == 523)
        #expect(image.dataURL.hasPrefix("data:image/png;base64,iVBOR"))
    }

    @Test func describesPicturesToModelsThatDont() throws {
        let (folder, _, picture) = try Self.files()
        defer { try? FileManager.default.removeItem(at: folder) }
        let message = MessageAttachments.message("Read it", files: [picture], sees: false) { _ in "TOTAL 42" }
        #expect(message.parts.count == 1 && message.text.contains("  | TOTAL 42"))
        #expect(MessageAttachments.message("Hi", files: [], sees: true) == .user("Hi"))
        #expect(MessageAttachments.prompt("Look", files: [picture]) == "Look\n\nFiles the user attached (open them with your tools):\n- " + picture.path(percentEncoded: false))
    }

    @Test func countsAPictureInTheBudget() {
        let message = ModelMessage(role: .user, parts: [.text("hi"), .image(ImagePart(mediaType: "image/png", data: Data([1, 2])))])
        #expect(ContextBudget.tokens(message) > 1_600)
    }
}
