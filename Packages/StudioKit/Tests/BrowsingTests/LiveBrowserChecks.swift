import AgentKit
import Environments
import AppKit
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
        let picture = try #require(NSImage(contentsOfFile: String(shot.dropFirst("Saved ".count))))
        // A JPEG no wider than agents are given, however wide the window's pixels.
        #expect(shot.hasSuffix(".jpg") && (picture.representations.first?.pixelsWide ?? 0) <= BrowserPage.screenshotWidth)
        try? FileManager.default.removeItem(atPath: String(shot.dropFirst("Saved ".count)))
        #expect(try await call("browser_click", ["ref": .number(4)]).contains("second.html"))
        #expect(try await call("browser_back").hasPrefix("Login test"))
    }

    /// An HTML file of the project opens by its path, relative or absolute, with the styles and scripts beside it;
    /// before anything is opened, reading the page says to open one.
    @Test func aProjectsHTMLFileOpensByItsPath() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "studio-page-\(UUID().uuidString)")
        let place = folder.appending(path: "Retail-WMS/Stock Operations")
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("""
            <!doctype html><title>Stock</title><link rel="stylesheet" href="style.css"><script src="app.js"></script>
            <h1>Сток</h1><button id="b">Проводки</button><p id="out"></p>
            """.utf8).write(to: place.appending(path: "L126.html"))
        try Data("h1 { color: rgb(0, 128, 0) }".utf8).write(to: place.appending(path: "style.css"))
        try Data("addEventListener('DOMContentLoaded', () => b.onclick = () => out.textContent = 'Акты и сверка')".utf8)
            .write(to: place.appending(path: "app.js"))

        let page = BrowserPage(name: "Files", host: nil, folders: [folder.path(percentEncoded: false)])
        defer { page.close() }
        let call = Caller(page: page)
        #expect(try await call("browser_snapshot").contains("Call browser_open first"))
        #expect(try await call("browser_open", ["url": .string("Retail-WMS/Stock Operations/L126.html")]).hasPrefix("Stock"))
        #expect(try await call("browser_evaluate", ["code": .string("return getComputedStyle(document.querySelector('h1')).color")]) == "rgb(0, 128, 0)")
        let snapshot = try await call("browser_snapshot")
        #expect(snapshot.contains("# Сток") && snapshot.contains(#"[1] button "Проводки""#))
        _ = try await call("browser_click", ["ref": .number(1)])
        #expect(try await call("browser_wait_for", ["text": .string("Акты и сверка")]).contains("is on the page"))
        // The same file by its absolute path.
        let absolute = place.appending(path: "L126.html").path(percentEncoded: false)
        #expect(try await call("browser_open", ["url": .string(absolute)]).hasPrefix("Stock"))
        #expect(try await call("browser_open", ["url": .string("Retail-WMS/missing.html")]).contains("No file"))
    }

    /// A Flutter web app draws on a canvas: its text is found through Flutter's semantics, turned on for it.
    /// `STUDIO_FLUTTER_WEB=<a flutter build web folder>` whose page shows "Login", an Email field and Sign in.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_FLUTTER_WEB"] != nil)) func aFlutterAppIsReadAndUsed() async throws {
        let folder = try #require(ProcessInfo.processInfo.environment["STUDIO_FLUTTER_WEB"])
        let server = Process()
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-m", "http.server", "18767", "--bind", "127.0.0.1", "--directory", folder]
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate() }
        try await Task.sleep(for: .seconds(1))

        let page = BrowserPage(name: "Flutter", host: nil)
        defer { page.close() }
        let call = Caller(page: page)
        _ = try await call("browser_open", ["url": .string("localhost:18767")])
        #expect(try await call("browser_wait_for", ["text": .string("Login"), "seconds": .number(20)]).contains("is on the page"))
        let snapshot = try await call("browser_snapshot")
        #expect(snapshot.contains("Login") && snapshot.contains("Sign in"))
        #expect(try await call("browser_find", ["text": .string("Sign")]) == "Email | Sign in")
        // Its controls are acted on: the field takes text, the button a click.
        let field = try #require(snapshot.split(separator: "\n").first { $0.contains(#"textbox "Email""#) })
        let ref = try #require(Int(field.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }))
        _ = try await call("browser_type", ["ref": .number(Double(ref)), "text": .string("me@acme.dev")])
        try await Task.sleep(for: .seconds(1))
        #expect(try await call("browser_evaluate", ["code": .string("return document.querySelector('input[aria-label=Email]').value")]) == "me@acme.dev")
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
