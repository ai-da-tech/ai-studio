import AgentKit
import Foundation

/// The tools that let an agent check its work in a browser: open the app it runs, read the page as numbered
/// controls, click, type, choose, scroll, wait, read the console and take screenshots.
///
/// Every agent may use the browser on the project's own pages — its files and its servers (localhost on its machine):
/// opening, clicking and typing there are `read`, as looking is, so agents that only read or plan check their work
/// too. Opening or acting on anything else is `external`, since a page there can send something to other people's
/// systems.
public enum BrowserTools {
    public static func tools(_ page: BrowserPage) -> [any Tool] {
        [
            BrowserTool(page: page, name: "browser_open", risk: .acting, description: """
                Opens an address or an HTML file in the project's browser and waits for it to load. `localhost:3000` \
                is the server running where the project lives — this Mac, its SSH host or its sandbox. A file opens by \
                its path (absolute as you see it, or relative to the project's folder) with the styles, scripts and \
                pictures it loads beside it. Nothing shows until something is opened. Then call browser_snapshot to \
                see the page.
                """, schema: schema([("url", "string", "The address, e.g. localhost:5173/login or https://example.com, or a file's path, e.g. /work/app/docs/index.html.")], required: ["url"])
            ) { page, arguments in
                let url = try arguments.text("url")
                return try await page.open(url)
            } target: { arguments in
                guard let address = arguments["url"]?.stringValue else { return nil }
                if let path = BrowserPage.filePath(address) { return URL(filePath: path.hasPrefix("/") ? path : "/" + path) }
                return BrowserPage.url(address)
            },
            BrowserTool(page: page, name: "browser_snapshot", risk: .looking, description: """
                The open page as text: headings, text and every control numbered as [n] with its role, name and \
                value. The numbers are what browser_click, browser_type and browser_select take; they change \
                with each snapshot.
                """, schema: schema([("limit", "integer", "The most characters to return; 20000 by default.")], required: [])
            ) { page, arguments in
                try await page.snapshot(limit: arguments["limit"]?.intValue.map { max(1000, $0) } ?? 20_000)
            },
            BrowserTool(page: page, name: "browser_click", risk: .acting, description: """
                Clicks the control numbered [ref] in the last snapshot and waits for what it starts to load.
                """, schema: schema([("ref", "integer", "The control's number from browser_snapshot.")], required: ["ref"])
            ) { page, arguments in
                try await page.act(PageScripts.click(try arguments.number("ref")))
            },
            BrowserTool(page: page, name: "browser_type", risk: .acting, description: """
                Puts text into the field numbered [ref], replacing what it held; with submit, then presses Enter \
                or submits its form.
                """, schema: schema([
                    ("ref", "integer", "The field's number from browser_snapshot."),
                    ("text", "string", "The text."),
                    ("submit", "boolean", "Press Enter after it.")
                ], required: ["ref", "text"])
            ) { page, arguments in
                let ref = try arguments.number("ref")
                let text = arguments["text"]?.stringValue ?? ""
                try await page.focusFlutterField(ref)
                return try await page.act(PageScripts.type(ref, text: text, submit: arguments["submit"] == .bool(true)))
            },
            BrowserTool(page: page, name: "browser_select", risk: .acting, description: """
                Chooses an option, by its text or value, in the list numbered [ref].
                """, schema: schema([
                    ("ref", "integer", "The list's number from browser_snapshot."),
                    ("option", "string", "The option's text or value.")
                ], required: ["ref", "option"])
            ) { page, arguments in
                try await page.act(PageScripts.select(try arguments.number("ref"), option: try arguments.text("option")))
            },
            BrowserTool(page: page, name: "browser_scroll", risk: .looking, description: """
                Scrolls the page by screens (negative goes up), or to the control numbered [ref].
                """, schema: schema([
                    ("screens", "number", "How many screens to scroll; 1 by default."),
                    ("ref", "integer", "A control to scroll to instead.")
                ], required: [])
            ) { page, arguments in
                try await page.act(PageScripts.scroll(screens: arguments["screens"]?.numberValue ?? 1, ref: arguments["ref"]?.intValue))
            },
            BrowserTool(page: page, name: "browser_back", risk: .looking, description: "Goes back to the previous page.",
                        schema: schema([], required: [])) { page, _ in
                try await page.back()
            },
            BrowserTool(page: page, name: "browser_reload", risk: .looking, description: "Reloads the page, e.g. after changing the code.",
                        schema: schema([], required: [])) { page, _ in
                try await page.reload()
            },
            BrowserTool(page: page, name: "browser_wait_for", risk: .looking, description: """
                Waits for text to show on the page, up to `seconds` (10 by default).
                """, schema: schema([
                    ("text", "string", "The text to wait for."),
                    ("seconds", "number", "How long to wait at most.")
                ], required: ["text"])
            ) { page, arguments in
                try await page.wait(for: try arguments.text("text"), seconds: min(max(arguments["seconds"]?.numberValue ?? 10, 0.5), 120))
            },
            BrowserTool(page: page, name: "browser_find", risk: .looking, description: """
                The page's lines that have the text, with their neighbours — quicker than a whole snapshot to check \
                a message or a value.
                """, schema: schema([("text", "string", "The text to look for, case ignored.")], required: ["text"])
            ) { page, arguments in
                try await page.find(try arguments.text("text"))
            },
            BrowserTool(page: page, name: "browser_console", risk: .looking, description: """
                The page's console since the last call: its logs, warnings, errors and uncaught exceptions.
                """, schema: schema([], required: [])
            ) { page, _ in
                try await page.console()
            },
            BrowserTool(page: page, name: "browser_screenshot", risk: .looking, description: """
                Saves a JPEG of the page (at most 1280 pixels wide) on this Mac and gives its path and the picture, \
                for a model that sees; full_page takes the whole length. A picture costs far more to read \
                than text: check content and structure with browser_snapshot, and take one only when the look itself \
                matters — colours, spacing, an animation's frame.
                """, schema: schema([("full_page", "boolean", "The whole page, not only what fits the window.")], required: [])
            ) { page, arguments in
                let file = try await page.screenshot(fullPage: arguments["full_page"] == .bool(true))
                return "Saved \(file.path)"
            },
            BrowserTool(page: page, name: "browser_resize", risk: .looking, description: """
                Sets the page's size in points — 390×844 for a phone, 1440×900 for a laptop — to check the layout.
                """, schema: schema([
                    ("width", "integer", "Width, 200–4000."),
                    ("height", "integer", "Height, 200–4000.")
                ], required: ["width", "height"])
            ) { page, arguments in
                try await page.resize(width: try arguments.number("width"), height: try arguments.number("height"))
            },
            BrowserTool(page: page, name: "browser_evaluate", risk: .acting, description: """
                Runs JavaScript in the page as the body of an async function and gives what it returns, e.g. \
                `return localStorage.getItem('token') !== null`.
                """, schema: schema([("code", "string", "The function's body.")], required: ["code"])
            ) { page, arguments in
                try await page.evaluate(try arguments.text("code"))
            }
        ]
    }

    private static func schema(_ properties: [(String, String, String)], required: [String]) -> JSONValue {
        var fields: [String: JSONValue] = [:]
        for (name, type, description) in properties {
            fields[name] = .object(["type": .string(type), "description": .string(description)])
        }
        return .object(["type": .string("object"), "properties": .object(fields), "required": .array(required.map { .string($0) })])
    }
}

/// How much a browser tool can change.
enum BrowserRisk {
    /// Reads the page or moves around it.
    case looking
    /// Opens a page or acts on one: read on the project's own files and servers, external elsewhere.
    case acting
}

struct BrowserTool: Tool {
    let page: BrowserPage
    let name: String
    let risk: BrowserRisk
    let description: String
    let schema: JSONValue
    let perform: @Sendable @MainActor (BrowserPage, JSONValue) async throws -> String
    /// The page an `acting` call goes to; the open page when nil.
    let target: @Sendable (JSONValue) -> URL?

    init(
        page: BrowserPage,
        name: String,
        risk: BrowserRisk,
        description: String,
        schema: JSONValue,
        perform: @escaping @Sendable @MainActor (BrowserPage, JSONValue) async throws -> String,
        target: @escaping @Sendable (JSONValue) -> URL? = { _ in nil }
    ) {
        self.page = page
        self.name = name
        self.risk = risk
        self.description = description
        self.schema = schema
        self.perform = perform
        self.target = target
    }

    var spec: ToolSpec {
        ToolSpec(name: name, description: description, inputSchema: schema, risk: .read)
    }

    func spec(for arguments: JSONValue) -> ToolSpec {
        guard risk == .acting else { return spec }
        let url = target(arguments) ?? page.location.current
        return ToolSpec(name: name, description: description, inputSchema: schema, risk: BrowserLocation.isLocal(url) ? .read : .external)
    }

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        do {
            let answer = try await perform(page, arguments)
            // A screenshot goes as a picture too, for a model that sees.
            if name == "browser_screenshot", answer.hasPrefix("Saved "), let image = MessageAttachments.image(URL(filePath: String(answer.dropFirst("Saved ".count)))) {
                return ToolResult(answer, images: [image])
            }
            return ToolResult(answer)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return ToolResult(error.localizedDescription, isError: true)
        }
    }
}

extension JSONValue {
    fileprivate func text(_ key: String) throws -> String {
        guard let value = self[key]?.stringValue, !value.isEmpty else { throw BrowserFailure("Missing argument: \(key).") }
        return value
    }

    fileprivate func number(_ key: String) throws -> Int {
        guard let value = self[key]?.intValue else { throw BrowserFailure("Missing argument: \(key).") }
        return value
    }
}
