import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
import Carbon.HIToolbox
import Testing
@testable import BuiltinTools

@Suite struct MacAppToolsTests {
    @Test func onlyOffscreenCaptureFailuresAreRetried() {
        for code in [SCStreamError.Code.internalError, .failedToStart] {
            let failure = NSError(domain: SCStreamErrorDomain, code: code.rawValue)
            #expect(ScreenshotTool.shouldRetry(failure, onScreen: false))
            #expect(!ScreenshotTool.shouldRetry(failure, onScreen: true))
            #expect(!ScreenshotTool.shouldRetry(NSError(domain: "other", code: code.rawValue), onScreen: false))
        }
        let denied = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)
        #expect(!ScreenshotTool.shouldRetry(denied, onScreen: false))
        #expect(!ScreenshotTool.shouldRetry(CancellationError(), onScreen: false))
    }

    @Test func invalidGeometryKeepsControls() {
        let child = UINode(role: "AXButton", title: "Save", ref: 2)
        var root = UINode(role: "AXWindow", title: "Files", children: [child], ref: 1)
        let baseline = AXTree.lines(root)
        for value in [CGFloat.nan, .infinity, -.infinity, .greatestFiniteMagnitude, CGFloat(Int.max)] {
            root.frame = CGRect(x: value, y: 1, width: 10, height: 20)
            #expect(AXTree.lines(root) == baseline)
            let rect = CGRect(x: 0, y: 1, width: 10, height: value)
            #expect(AXTree.geometry(rect, sizeOnly: true).isEmpty)
        }
        #expect(AXTree.geometry(.null).isEmpty)
        #expect(AXTree.geometry(.infinite).isEmpty)
        #expect(AXTree.geometry(CGRect(x: -3.7, y: 0, width: 12.9, height: 42)) == " -3,0 12×42")
    }

    @Test func keysAreReadAsAPersonWritesThem() throws {
        #expect(try Keys.parse("cmd+s") == Keys.Combo(code: CGKeyCode(kVK_ANSI_S), flags: .maskCommand))
        #expect(try Keys.parse("Cmd+Shift+K") == Keys.Combo(code: CGKeyCode(kVK_ANSI_K), flags: [.maskCommand, .maskShift]))
        #expect(try Keys.parse("return").code == CGKeyCode(kVK_Return))
        #expect(throws: (any Error).self) { try Keys.parse("hyper+s") }
        #expect(throws: (any Error).self) { try Keys.parse("cmd+launch") }
    }

    /// Controls with words or that a person acts on get a numbered line; plain groups give their place to their
    /// children.
    @Test func theTreeShowsWhatCanBeActedOn() {
        var window = UINode(role: "AXWindow", title: "ai-studio", frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        window.ref = 1
        var group = UINode(role: "AXGroup")
        var commit = UINode(role: "AXButton", title: "Commit", enabled: false, frame: CGRect(x: 10, y: 20, width: 80, height: 24))
        commit.ref = 2
        var field = UINode(role: "AXTextField", label: "Message", value: "Fix", identifier: "message", focused: true)
        field.ref = 3
        group.children = [commit, field]
        window.children = [group]
        #expect(AXTree.lines(window) == [
            "[1] Window “ai-studio” 0,0 800×600",
            "  [2] Button “Commit” {disabled} 10,20 80×24",
            "  [3] TextField (Message) = Fix #message {focused}",
        ])
        #expect(!AXTree.shows(UINode(role: "AXGroup")))
        #expect(AXTree.shows(UINode(role: "AXStaticText", value: "Hello")))
        #expect(AXTree.shows(UINode(role: "AXCheckBox")))
    }
}

/// `STUDIO_APP_LIVE` names a running app whose window to read, as `app_ui` and `screenshot` do: needs Accessibility
/// and Screen Recording for the process the tests run in.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_APP_LIVE"] != nil))
func appWindowsAreReadLive() async throws {
    let app = ProcessInfo.processInfo.environment["STUDIO_APP_LIVE"]!
    // A test process has no window server connection until AppKit starts one; the app has it.
    _ = await MainActor.run { NSApplication.shared }
    let windows = try await AppWindowsTool().call(.object([:]))
    print("APP_WINDOWS:\n" + windows.content.split(separator: "\n").prefix(40).joined(separator: "\n"))
    let ui = try await AppUITool().call(.object(["app": .string(app)]))
    print("APP_UI:\n" + ui.content.split(separator: "\n").prefix(80).joined(separator: "\n"))
    let shot = try await ScreenshotTool().call(.object(["app": .string(app)]))
    print("SHOT: " + shot.content.prefix(300) + " images: \(shot.images.map { "\($0.mediaType) \($0.data.count) bytes" })")
    if let path = ProcessInfo.processInfo.environment["STUDIO_APP_LIVE_SHOT"], let image = shot.images.first {
        try image.data.write(to: URL(filePath: path))
    }
    if let ref = ProcessInfo.processInfo.environment["STUDIO_APP_LIVE_PRESS"].flatMap(Int.init) {
        let pressed = try await AppPressTool().call(.object(["app": .string(app), "ref": .number(Double(ref))]))
        print("PRESS: " + pressed.content)
    }
}
