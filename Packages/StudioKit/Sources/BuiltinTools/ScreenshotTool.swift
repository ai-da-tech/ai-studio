import AgentKit
import AppKit
import ScreenCaptureKit
import Vision

/// Takes a screenshot of the main display, leaving AI Studio's own windows out, and returns the text on it.
/// It sees everything on screen, so AI Studio asks before every call. The first call also needs
/// Screen Recording permission in System Settings.
public struct ScreenshotTool: Tool {
    public let spec = ToolSpec(
        name: "screenshot",
        description: "Read the text on the user's screen: takes a screenshot of the main display and recognizes its text, top to bottom. The user approves every screenshot.",
        inputSchema: schema([], required: []),
        risk: .read,
        alwaysAsks: true
    )

    public init() {}

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        let image = try await Self.capture()
        let text = try await Self.recognizeText(in: image)
        return ToolResult(text.isEmpty ? "No text on screen." : truncated(text))
    }

    static func capture() async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw ToolFailure("No display to capture.")
        }
        let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
        let configuration = SCStreamConfiguration()
        let scale = Int(filter.pointPixelScale)
        configuration.width = display.width * max(1, scale)
        configuration.height = display.height * max(1, scale)
        configuration.showsCursor = false
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    static func recognizeText(in image: CGImage) async throws -> String {
        var request = RecognizeTextRequest()
        request.recognitionLanguages = [Locale.Language(identifier: "en-US"), Locale.Language(identifier: "ru-RU")]
        request.usesLanguageCorrection = true
        let observations = try await request.perform(on: image)
        // Vision's origin is bottom-left: higher y is higher on screen.
        return observations
            .sorted { $0.boundingBox.origin.y > $1.boundingBox.origin.y }
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
    }
}
