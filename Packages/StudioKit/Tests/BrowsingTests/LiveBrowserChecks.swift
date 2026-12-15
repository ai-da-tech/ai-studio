import AgentKit
import Environments
import Foundation
import Testing
@testable import Browsing

/// Checks with a real WebKit page, run by hand:
/// `STUDIO_BROWSER_LIVE=1 swift test --filter LiveBrowserChecks` for this Mac, with
/// `STUDIO_BROWSER_SANDBOX=<sandbox>` for a Docker Sandbox serving a page on its own port 18766.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_BROWSER_LIVE"] != nil))
struct LiveBrowserChecks {
    @Test func aFormIsFilledAndSent() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "studio-browser-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("""
            <!doctype html><title>Login test</title><h1>Sign in</h1>
            <form onsubmit="event.preventDefault(); out.textContent = 'Hello, ' + nameField.value + ' (' + role.value + ')'; console.warn('signed in')">
            <label for="nameField">Name</label><input id="nameField">
            <select id="role" aria-label="Role"><option value="dev">Developer</option><option value="qa">Tester</option></select>
            <button>Sign in</button></form><p id="out"></p><a href="/second.html">Second page</a>
            <script>setTimeout(() => { throw new Error('boom later') }, 10)</script>
            """.utf8).write(to: folder.appending(path: "index.html"))
        try Data("<!doctype html><title>Second</title><h2>Second page</h2>".utf8).write(to: folder.appending(path: "second.html"))
        let server = Process()
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-m", "http.server", "18765", "--bind", "127.0.0.1", "--directory", folder.path]
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate() }
        try await Task.sleep(for: .seconds(1))

        let page = BrowserPage(name: "Live", host: nil)
        defer { page.close() }
        let call = Caller(page: page)
        #expect(try await call("browser_open", ["url": .string("localhost:18765")]).hasPrefix("Login test"))
        let snapshot = try await call("browser_snapshot")
        #expect(snapshot.contains(#"[1] textbox "Name""#) && snapshot.contains(#"[2] select "Role""#) && snapshot.contains("[4] link"))
        _ = try await call("browser_type", ["ref": .number(1), "text": .string("Анна")])
        _ = try await call("browser_select", ["ref": .number(2), "option": .string("Tester")])
        _ = try await call("browser_click", ["ref": .number(3)])
        _ = try await call("browser_wait_for", ["text": .string("Hello, Анна (qa)")])
        let console = try await call("browser_console")
        #expect(console.contains("signed in") && console.contains("boom later"))
        let shot = try await call("browser_screenshot")
        try? FileManager.default.removeItem(atPath: String(shot.dropFirst("Saved ".count)))
        #expect(try await call("browser_click", ["ref": .number(4)]).contains("second.html"))
        #expect(try await call("browser_back").hasPrefix("Login test"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_BROWSER_SANDBOX"] != nil))
    func aSandboxsServerAndItsRules() async throws {
        let page = BrowserPage(name: "Sandbox", host: SandboxHost(name: ProcessInfo.processInfo.environment["STUDIO_BROWSER_SANDBOX"]!))
        defer { page.close() }
        let call = Caller(page: page)
        #expect(try await call("browser_open", ["url": .string("localhost:18766")]).contains("project.localhost:18766"))
        #expect(try await call("browser_snapshot").contains("[1]"))
        #expect(try await call("browser_open", ["url": .string("https://example.com")]).contains("HTTP 403"))
        #expect(try await call("browser_open", ["url": .string("https://github.com")]).contains("GitHub"))
    }
}

@MainActor
private struct Caller {
    let tools: [any Tool]

    init(page: BrowserPage) { tools = BrowserTools.tools(page) }

    func callAsFunction(_ name: String, _ arguments: [String: JSONValue] = [:]) async throws -> String {
        let result = try await tools.first { $0.spec.name == name }!.call(.object(arguments))
        print("=== \(name)\(result.isError ? " (error)" : "")\n\(result.content)")
        return result.content
    }
}

/// The preview panel's page and its picker with a real WebKit page, run by hand:
/// `STUDIO_BROWSER_LIVE=1 swift test --filter LivePreviewChecks`.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_BROWSER_LIVE"] != nil))
struct LivePreviewChecks {
    @Test func thePickerNamesElementsAndHidesFromThePage() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "studio-preview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("""
            <!doctype html><title>Preview test</title>
            <main><ul class="list"><li class="item">One</li><li class="item">Two</li></ul>
            <form id="login"><button class="primary" type="button">Sign in</button></form>
            <div data-testid="card"><span>x</span></div><p><span>y</span><button class="primary">Other</button></p></main>
            """.utf8).write(to: folder.appending(path: "index.html"))
        let server = Process()
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-m", "http.server", "18767", "--bind", "127.0.0.1", "--directory", folder.path]
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate() }
        try await Task.sleep(for: .seconds(1))

        let page = PreviewPage(host: nil)
        defer { page.close() }
        await page.open("localhost:18767")
        let deadline = ContinuousClock.now + .seconds(10)
        while page.title != "Preview test", ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(100)) }
        #expect(page.url?.absoluteString == "http://localhost:18767/")
        let webView = try #require(page.webView)

        func selector(_ query: String) async throws -> String? {
            try await webView.callAsyncJavaScript("return window.__aiStudioPicker.selector(document.querySelector(q))",
                                                  arguments: ["q": query], in: nil, contentWorld: PickerScript.world) as? String
        }
        #expect(try await selector("li:nth-child(2)") == "li.item:nth-of-type(2)")
        #expect(try await selector("form button") == "#login > button.primary")
        #expect(try await selector("p button") == "p > button.primary")
        #expect(try await selector("[data-testid] span") == "div[data-testid=\"card\"] > span")

        // The page's own scripts see neither the picker nor its handler.
        let seen = try await webView.callAsyncJavaScript("return [typeof window.__aiStudioPicker, typeof (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.picker)].join(',')",
                                                         arguments: [:], in: nil, contentWorld: .page) as? String
        #expect(seen == "undefined,undefined")

        // Files stay shut.
        await page.open("file:///etc/hosts")
        #expect(page.failure != nil)
        #expect(page.url?.absoluteString == "http://localhost:18767/")
    }
}
