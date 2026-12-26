import AgentKit
import AppKit
import ScreenCaptureKit
import Vision

/// Takes a screenshot — of the main display, leaving AI Studio's own windows out, or of one app's window — and
/// returns it as a picture for models that see, with the text on it for those that don't. It sees what is on
/// screen, so AI Studio asks before every call. The first call also needs Screen Recording permission in System
/// Settings.
public struct ScreenshotTool: Tool {
    public let spec = ToolSpec(
        name: "screenshot",
        description: """
            A screenshot, as a picture and the text on it, top to bottom: of one app's window when app is given (it \
            needn't be in front), or of the main display. The user approves screenshots, every one or all of yours. To find what to press \
            in an app, app_ui is cheaper and exact; a screenshot shows how it looks.
            """,
        inputSchema: schema([
            (name: "app", type: "string", description: "The app whose window to take: its name as in the Dock, its bundle ID or its process ID."),
            (name: "window", type: "string", description: "Part of that window's title; the app's front window when not given."),
        ], required: []),
        risk: .read,
        alwaysAsks: true,
        grantable: true
    )

    public init() {}

    public func call(_ arguments: JSONValue) async throws -> ToolResult {
        let shot: (image: CGImage, what: String)
        if arguments["app"]?.stringValue?.isEmpty == false {
            shot = try await Self.capture(app: try AppWindows.app(arguments), window: arguments["window"]?.stringValue)
        } else {
            shot = (try await Self.capture(), "The main display")
        }
        let text = try await Self.recognizeText(in: shot.image)
        let picture = MessageAttachments.image(shot.image)
        return ToolResult("\(shot.what) (\(shot.image.width)×\(shot.image.height) pixels)\(picture == nil ? "" : ", the picture below")."
                          + "\n\nThe text on it:\n" + (text.isEmpty ? "none" : truncated(text)),
                          images: picture.map { [$0] } ?? [])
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

    /// One window of the app, as it is even when covered or in the background: the one titled like `window`, else
    /// its largest on screen.
    static func capture(app: NSRunningApplication, window part: String?) async throws -> (image: CGImage, what: String) {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        let name = app.localizedName ?? "The app"
        let windows = content.windows.filter { $0.owningApplication?.processID == app.processIdentifier && $0.windowLayer == 0 && $0.frame.width > 40 && $0.frame.height > 40 }
        let chosen: SCWindow?
        if let part = part?.trimmingCharacters(in: .whitespacesAndNewlines), !part.isEmpty {
            chosen = windows.first { $0.title?.localizedCaseInsensitiveContains(part) == true }
            if chosen == nil {
                let titles = windows.compactMap(\.title).filter { !$0.isEmpty }.map { "“\($0)”" }
                throw ToolFailure("\(name) has no window titled like “\(part)”. Its windows: \(titles.isEmpty ? "none with a title" : titles.joined(separator: ", ")).")
            }
        } else {
            chosen = windows.filter(\.isOnScreen).max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
                ?? windows.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        }
        guard let window = chosen else { throw ToolFailure("\(name) has no window to take.") }
        do {
            return try await capture(window, name: name)
        } catch {
            guard shouldRetry(error, onScreen: window.isOnScreen) else { throw error }
            try Task.checkCancellation()
            // A Space transition can temporarily remove a window from the display.
            // Never substitute another window, even one with the same title.
            for attempt in 1...10 {
                try await Task.sleep(for: .milliseconds(150))
                let refreshed = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                if let target = refreshed.windows.first(where: {
                    $0.windowID == window.windowID && $0.owningApplication?.processID == app.processIdentifier && $0.isOnScreen
                }) {
                    // The window can be listed before the Space animation finishes.
                    do {
                        return try await capture(target, name: name)
                    } catch {
                        guard attempt < 10, isCaptureStartFailure(error) else { throw error }
                    }
                }
            }
            throw ToolFailure("The selected window of \(name) is off screen. Show it on the current desktop and retry.")
        }
    }

    static func shouldRetry(_ error: Error, onScreen: Bool) -> Bool {
        !onScreen && isCaptureStartFailure(error)
    }

    private static func isCaptureStartFailure(_ error: Error) -> Bool {
        let failure = error as NSError
        return failure.domain == SCStreamErrorDomain &&
            (failure.code == SCStreamError.Code.internalError.rawValue || failure.code == SCStreamError.Code.failedToStart.rawValue)
    }

    private static func capture(_ window: SCWindow, name: String) async throws -> (image: CGImage, what: String) {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        let scale = max(1, CGFloat(filter.pointPixelScale))
        configuration.width = Int(window.frame.width * scale)
        configuration.height = Int(window.frame.height * scale)
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        let title = window.title.flatMap { $0.isEmpty ? nil : " “\($0)”" } ?? ""
        return (image, "\(name)’s window\(title)")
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
