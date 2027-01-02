import AgentKit
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Synchronization

/// The Mac's apps for agents, as a person sees and uses them: which windows are open, a window's controls as a
/// numbered tree, and pressing a control, filling in a field or pressing keys — through Accessibility, which works on
/// a window in the background and never moves the user's pointer. A screenshot of one window is `screenshot` with
/// `app`. The first use needs AI Studio allowed in System Settings → Privacy & Security → Accessibility.
public enum MacAppTools {
    /// A role that only reads gets the ones that act asking the user each time (`ReadingShell.askingEveryTime`).
    public static var all: [any Tool] { [InspectAppTool(), InspectArtifactTool(), YARAScanTool(), AppBundleTool(), AppMachOTool(), AppUsageTool(), AppWindowsTool(), AppUITool(), AppPressTool(), AppSetValueTool(), AppKeysTool()] }
}

// MARK: Finding apps and windows

enum AppWindows {
    static let appProperty = (name: "app", type: "string", description: "The app: its name as in the Dock, its bundle ID, or its process ID (as xcode_run gives it).")
    static let windowProperty = (name: "window", type: "string", description: "Part of the window's title; the app's front window when not given.")

    /// The running app the agent named: a process ID, a bundle ID, or a name — exact first, then the one it starts.
    static func app(_ arguments: JSONValue) throws -> NSRunningApplication {
        guard let query = arguments["app"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            throw ToolFailure("Name the app: as in the Dock, its bundle ID or its process ID; app_windows lists them.")
        }
        return try app(query, among: NSWorkspace.shared.runningApplications)
    }

    static func app(_ query: String, among apps: [NSRunningApplication]) throws -> NSRunningApplication {
        if let pid = Int32(query), let found = apps.first(where: { $0.processIdentifier == pid }) { return found }
        if let found = apps.first(where: { $0.bundleIdentifier?.caseInsensitiveCompare(query) == .orderedSame }) { return found }
        let named = apps.filter { $0.activationPolicy == .regular }
        if let found = named.first(where: { $0.localizedName?.caseInsensitiveCompare(query) == .orderedSame }) { return found }
        if let found = named.first(where: { $0.localizedName?.lowercased().hasPrefix(query.lowercased()) == true }) { return found }
        throw ToolFailure("No app “\(query)” is running. Running: \(named.compactMap(\.localizedName).sorted().joined(separator: ", ")).")
    }

    /// Accessibility is allowed, or the user is asked once and the agent told how.
    static func requireAccess() throws {
        guard !AXIsProcessTrusted() else { return }
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        throw ToolFailure("AI Studio isn’t allowed to use other apps’ windows. Ask the user to turn AI Studio on in System Settings → Privacy & Security → Accessibility, then call again.")
    }

    /// Runs `body`, which speaks to the app through Accessibility, where it may: on the main thread for AI Studio
    /// itself — in its own process Accessibility calls SwiftUI's controls on the calling thread, and a button pressed
    /// off the main thread ended the app (the user, 2026-12-16: an agent's app_press on AI Studio) — and elsewhere
    /// off it, so another app that is slow to answer doesn't hold AI Studio's window.
    static func speaking<T: Sendable>(to arguments: JSONValue, _ body: @escaping @Sendable (NSRunningApplication) throws -> T) async throws -> T {
        let pid = try app(arguments).processIdentifier
        if pid == ProcessInfo.processInfo.processIdentifier {
            return try await MainActor.run { try body(try app(arguments)) }
        }
        return try body(try app(arguments))
    }

    static func element(_ app: NSRunningApplication) -> AXUIElement {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        // A busy app doesn't hold the agent for long.
        AXUIElementSetMessagingTimeout(element, 3)
        return element
    }

    /// The window the agent named, or the app's focused, main or first one.
    static func window(of app: NSRunningApplication, titled part: String?) throws -> AXUIElement {
        let root = element(app)
        let windows = (attribute(root, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        let name = app.localizedName ?? "the app"
        if let part = part?.trimmingCharacters(in: .whitespacesAndNewlines), !part.isEmpty {
            if let found = windows.first(where: { (attribute($0, kAXTitleAttribute) as? String)?.localizedCaseInsensitiveContains(part) == true }) { return found }
            let titles = windows.compactMap { attribute($0, kAXTitleAttribute) as? String }.map { "“\($0)”" }
            throw ToolFailure("\(name) has no window titled like “\(part)”. Its windows: \(titles.isEmpty ? "none" : titles.joined(separator: ", ")).")
        }
        for key in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let value = attribute(root, key), CFGetTypeID(value) == AXUIElementGetTypeID() { return value as! AXUIElement }
        }
        guard let first = windows.first else { throw ToolFailure("\(name) has no window open.") }
        return first
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = attribute(element, kAXPositionAttribute), let size = attribute(element, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, extent = CGSize.zero
        AXValueGetValue(position as! AXValue, .cgPoint, &point)
        AXValueGetValue(size as! AXValue, .cgSize, &extent)
        return CGRect(origin: point, size: extent)
    }
}

// MARK: The numbered tree

/// One control as the tree shows it.
struct UINode: Sendable, Equatable {
    var role: String
    var subrole: String?
    var title: String?
    var label: String?
    var value: String?
    var identifier: String?
    var enabled = true
    var focused = false
    var selected = false
    var frame: CGRect?
    var children: [UINode] = []
    /// The number to name it by, given when it is shown.
    var ref: Int?
}

/// Controls the agent named by number, until the next tree of the same app.
final class UIRefs: Sendable {
    struct Element: @unchecked Sendable { let element: AXUIElement }
    static let shared = UIRefs()
    private let refs = Mutex<[pid_t: [Int: Element]]>([:])

    func keep(_ elements: [Int: AXUIElement], for pid: pid_t) {
        refs.withLock { $0[pid] = elements.mapValues(Element.init) }
    }

    func element(_ ref: Int, of pid: pid_t) -> AXUIElement? {
        refs.withLock { $0[pid]?[ref]?.element }
    }
}

struct AXPage {
    let offset: Int
    let size: Int
    let query: String
    private(set) var returned = 0

    init(_ arguments: JSONValue = .object([:])) throws {
        func integer(_ key: String, default fallback: Int, range: ClosedRange<Int>) throws -> Int {
            guard let value = arguments[key] else { return fallback }
            guard let n = value.numberValue.flatMap({ Int(exactly: $0) }), range.contains(n) else {
                throw ToolFailure("Invalid \(key), expected an integer in \(range).")
            }
            return n
        }
        offset = try integer("offset", default: 0, range: 0...100_000)
        size = try integer("limit", default: AXTree.limit, range: 1...AXTree.limit)
        query = arguments["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    func finished(_ count: Int) -> Bool {
        returned >= size || count >= offset + 3500
    }

    mutating func include(_ node: UINode, index: Int) -> Bool {
        guard index > offset, returned < size else { return false }
        guard query.isEmpty || [node.role, node.subrole, node.title, node.label, node.value, node.identifier]
            .contains(where: { $0?.localizedCaseInsensitiveContains(query) == true }) else { return false }
        returned += 1
        return true
    }
}

enum AXTree {
    static func geometry(_ frame: CGRect, sizeOnly: Bool = false) -> String {
        guard !frame.isNull, !frame.isInfinite,
              let width = Int(exactly: frame.width.rounded(.towardZero)),
              let height = Int(exactly: frame.height.rounded(.towardZero)) else { return "" }
        let size = " \(width)×\(height)"
        if sizeOnly { return size }
        guard let x = Int(exactly: frame.minX.rounded(.towardZero)),
              let y = Int(exactly: frame.minY.rounded(.towardZero)) else { return "" }
        return " \(x),\(y)" + size
    }

    /// Roles worth a line even without words: what a person acts on.
    static let actionable: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXComboBox", "AXTextField", "AXTextArea",
        "AXSearchField", "AXSlider", "AXIncrementor", "AXDisclosureTriangle", "AXTab", "AXLink", "AXMenuItem", "AXMenuBarItem",
        "AXRow", "AXCell", "AXSegmentedControl", "AXSwitch", "AXToggle", "AXColorWell", "AXDateField",
    ]
    static let limit = 700

    /// Reads the element and what is under it, giving each shown control a number; `refs` keeps the elements.
    static func read(_ element: AXUIElement, page: inout AXPage, depth: Int = 0, maxDepth: Int = 40, count: inout Int, refs: inout [Int: AXUIElement]) -> UINode {
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                     kAXIdentifierAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXSelectedAttribute, kAXChildrenAttribute] as CFArray
        var values: CFArray?
        AXUIElementCopyMultipleAttributeValues(element, names, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
        let list = (values as? [Any]) ?? []
        func value(_ index: Int) -> Any? {
            guard index < list.count else { return nil }
            let item = list[index] as CFTypeRef
            // A missing attribute comes back as an AXValue holding an error.
            if CFGetTypeID(item) == AXValueGetTypeID(), AXValueGetType(item as! AXValue) == .axError { return nil }
            return list[index]
        }
        var node = UINode(role: value(0) as? String ?? "AXUnknown")
        node.subrole = value(1) as? String
        node.title = text(value(2))
        node.label = text(value(3))
        node.value = text(value(4))
        node.identifier = text(value(5))
        node.enabled = value(6) as? Bool ?? true
        node.focused = value(7) as? Bool ?? false
        node.selected = value(8) as? Bool ?? false
        if shows(node) {
            count += 1
            if page.include(node, index: count) {
                node.frame = AppWindows.frame(element)
                node.ref = count
                refs[count] = element
            }
        }
        if depth < maxDepth, let children = value(9) as? [AXUIElement] {
            for child in children {
                if page.finished(count) { break }
                node.children.append(read(child, page: &page, depth: depth + 1, maxDepth: maxDepth, count: &count, refs: &refs))
            }
        }
        return node
    }

    private static func text(_ value: Any?) -> String? {
        let text: String? = switch value {
        case let string as String: string
        case let number as NSNumber: number.stringValue
        case let url as URL: url.absoluteString
        default: nil
        }
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text.count > 200 ? String(text.prefix(200)) + "…" : text
    }

    /// Whether a control gets a line: one a person acts on, or one with words.
    static func shows(_ node: UINode) -> Bool {
        actionable.contains(node.role) || node.title != nil || node.label != nil || (node.value != nil && node.role == "AXStaticText")
            || node.role == "AXWindow" || node.role == "AXSheet" || node.role == "AXDialog"
    }

    /// The tree as lines: `[ref] Role "title" (label) = value {flags} x,y w×h`, children indented under the shown
    /// control above them; controls without a line give their place to their children.
    static func lines(_ node: UINode, indent: Int = 0) -> [String] {
        var lines: [String] = []
        var below = indent
        if let ref = node.ref {
            lines.append(String(repeating: "  ", count: indent) + line(node, ref: ref))
            below = indent + 1
        }
        for child in node.children { lines += Self.lines(child, indent: below) }
        return lines
    }

    static func line(_ node: UINode, ref: Int) -> String {
        var line = "[\(ref)] " + (node.role.hasPrefix("AX") ? String(node.role.dropFirst(2)) : node.role)
        if let subrole = node.subrole, subrole != "AXUnknown" { line += "/" + (subrole.hasPrefix("AX") ? String(subrole.dropFirst(2)) : subrole) }
        if let title = node.title { line += " “\(title)”" }
        if let label = node.label, label != node.title { line += " (\(label))" }
        if let value = node.value, value != node.title { line += " = \(value)" }
        if let identifier = node.identifier { line += " #\(identifier)" }
        var flags: [String] = []
        if !node.enabled { flags.append("disabled") }
        if node.focused { flags.append("focused") }
        if node.selected { flags.append("selected") }
        if !flags.isEmpty { line += " {" + flags.joined(separator: ", ") + "}" }
        if let frame = node.frame { line += geometry(frame) }
        return line
    }
}

// MARK: The tools

struct AppWindowsTool: Tool {
    let spec = ToolSpec(
        name: "app_windows",
        description: "The Mac's running apps and their open windows: name, bundle ID, process ID, each window's title and size. For app_ui, app_press and screenshot with app.",
        inputSchema: schema([], required: []),
        risk: .read
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let trusted = AXIsProcessTrusted()
        var lines: [String] = []
        for app in apps.sorted(by: { ($0.localizedName ?? "") < ($1.localizedName ?? "") }) {
            var line = "\(app.localizedName ?? "?") — \(app.bundleIdentifier ?? "no bundle ID"), pid \(app.processIdentifier)"
            if app.isActive { line += ", in front" }
            if app.isHidden { line += ", hidden" }
            lines.append(line)
            guard trusted else { continue }
            // AI Studio's own windows are read on the main thread, as `AppWindows.speaking` does.
            let pid = app.processIdentifier
            lines += pid == ProcessInfo.processInfo.processIdentifier ? await MainActor.run { Self.windows(of: pid) } : Self.windows(of: pid)
        }
        if !trusted { lines.append("\nWindows aren’t listed: AI Studio isn’t allowed Accessibility (System Settings → Privacy & Security → Accessibility).") }
        return ToolResult(lines.joined(separator: "\n"))
    }

    static func windows(of pid: pid_t) -> [String] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 3)
        let windows = (AppWindows.attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        return windows.map { window in
            let title = AppWindows.attribute(window, kAXTitleAttribute) as? String ?? ""
            let size = AppWindows.frame(window).map { AXTree.geometry($0, sizeOnly: true) } ?? ""
            return "  window “\(title)”\(size)"
        }
    }
}

struct AppUITool: Tool {
    let spec = ToolSpec(
        name: "app_ui",
        description: """
            A Mac app's window as its controls, numbered: role, title, label, value, state and place in points. \
            Number a control to app_press or app_set_value it; the numbers hold until the next app_ui of that app. \
            menu_bar: true gives the app's menus instead — their items are pressed the same way. Cheaper and more \
            exact than a screenshot for finding what to press; a screenshot shows how it looks.
            """,
        inputSchema: schema([AppWindows.appProperty, AppWindows.windowProperty, ("menu_bar", "boolean", "The app's menu bar and its menus, not a window."),
            ("query", "string", "Case-insensitive substring in role, title, label, value or identifier. Scans up to 3500 controls per page."),
            ("offset", "integer", "Skip this many controls before filtering (0–100000). Use the next offset returned with the same query."),
            ("limit", "integer", "Maximum results, 1–700 (default 700).")], required: ["app"]),
        risk: .read,
        alwaysAsks: true,
        grantable: true
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        try AppWindows.requireAccess()
        return try await AppWindows.speaking(to: arguments) { app in try Self.read(app, arguments) }
    }

    static func read(_ app: NSRunningApplication, _ arguments: JSONValue) throws -> ToolResult {
        let root: AXUIElement
        if arguments["menu_bar"] == .bool(true) {
            guard let bar = AppWindows.attribute(AppWindows.element(app), kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() else {
                throw ToolFailure("\(app.localizedName ?? "The app") has no menu bar.")
            }
            root = bar as! AXUIElement
        } else {
            root = try AppWindows.window(of: app, titled: arguments["window"]?.stringValue)
        }
        var count = 0
        var refs: [Int: AXUIElement] = [:]
        var page = try AXPage(arguments)
        let tree = AXTree.read(root, page: &page, count: &count, refs: &refs)
        UIRefs.shared.keep(refs, for: app.processIdentifier)
        let lines = AXTree.lines(tree)
        let more = page.finished(count) ? (count <= 100_000 ? "\n… continue with offset \(count) and the same filters." : "\n… scan limit reached.") : ""
        guard !lines.isEmpty else { return ToolResult("\(app.localizedName ?? "The app") shows no matching controls on this page." + more) }
        return ToolResult("\(app.localizedName ?? "") (pid \(app.processIdentifier)):\n" + lines.joined(separator: "\n") + more)
    }
}

struct AppPressTool: Tool {
    let spec = ToolSpec(
        name: "app_press",
        description: """
            Presses a control in a Mac app's window or menu, by its number from the last app_ui of that app — a \
            button, checkbox, tab, menu item; a row of a list or sidebar is chosen — without moving the pointer. action: AXPress by default; \
            AXShowMenu, AXIncrement, AXDecrement, AXConfirm, AXCancel, AXRaise or AXPick for what has them.
            """,
        inputSchema: schema([AppWindows.appProperty, ("ref", "integer", "The control's number in app_ui."),
                             ("action", "string", "AXPress by default.")], required: ["app", "ref"]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        try AppWindows.requireAccess()
        let action = arguments["action"]?.stringValue?.trimmingCharacters(in: .whitespaces).nonEmpty ?? kAXPressAction
        let result = try await AppWindows.speaking(to: arguments) { app in
            let element = try AppControl.element(arguments, of: app)
            var actions: CFArray?
            AXUIElementCopyActionNames(element, &actions)
            let offered = (actions as? [String]) ?? []
            guard offered.contains(action) else {
                // A list's or sidebar's row isn't pressed but chosen: the row it is, or the one it is in, is selected.
                if action == kAXPressAction, let row = AppControl.selectable(from: element) {
                    let status = AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                    guard status == .success else { throw ToolFailure("The row couldn’t be chosen (\(status.rawValue)).") }
                    return "Chosen: the row is selected. Call app_ui or screenshot to see what changed."
                }
                throw ToolFailure("That control can’t \(action). It can: \(offered.isEmpty ? "nothing" : offered.joined(separator: ", ")).")
            }
            let status = AXUIElementPerformAction(element, action as CFString)
            guard status == .success else { throw ToolFailure("\(action) didn’t go through (\(status.rawValue)); call app_ui again — the window may have changed.") }
            return "Done: \(action). Call app_ui or screenshot to see what changed."
        }
        try await Task.sleep(for: .milliseconds(400))
        return ToolResult(result)
    }
}

struct AppSetValueTool: Tool {
    let spec = ToolSpec(
        name: "app_set_value",
        description: "Fills in a text field, search field or text area of a Mac app by its number from app_ui, replacing what is in it; submit: true confirms it as Return would.",
        inputSchema: schema([AppWindows.appProperty, ("ref", "integer", "The field's number in app_ui."), ("text", "string", "What it should hold."),
                             ("submit", "boolean", "Confirm it afterwards, as Return.")], required: ["app", "ref", "text"]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        try AppWindows.requireAccess()
        let text = arguments["text"]?.stringValue ?? ""
        try await AppWindows.speaking(to: arguments) { app in
            let element = try AppControl.element(arguments, of: app)
            AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            let status = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString)
            guard status == .success else { throw ToolFailure("The field didn’t take the text (\(status.rawValue)): it may not be editable; app_ui shows what it is.") }
            if arguments["submit"] == .bool(true) {
                var actions: CFArray?
                AXUIElementCopyActionNames(element, &actions)
                if ((actions as? [String]) ?? []).contains(kAXConfirmAction) {
                    AXUIElementPerformAction(element, kAXConfirmAction as CFString)
                } else {
                    try Keys.post(Keys.parse("return"), to: app.processIdentifier)
                }
            }
        }
        try await Task.sleep(for: .milliseconds(300))
        return ToolResult("Filled in\(arguments["submit"] == .bool(true) ? " and confirmed" : "").")
    }
}

struct AppKeysTool: Tool {
    let spec = ToolSpec(
        name: "app_keys",
        description: """
            Sends keys to a Mac app without bringing it forward: a shortcut such as cmd+s, cmd+shift+k, return, \
            escape, tab, up, down, delete, f5 — several separated by spaces — or text to type into its focused field.
            """,
        inputSchema: schema([AppWindows.appProperty, ("keys", "string", "Such as “cmd+n” or “tab tab return”."),
                             ("text", "string", "Text to type, instead of keys.")], required: ["app"]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        try AppWindows.requireAccess()
        let app = try AppWindows.app(arguments)
        if let text = arguments["text"]?.stringValue, !text.isEmpty {
            Keys.type(text, to: app.processIdentifier)
        } else if let keys = arguments["keys"]?.stringValue?.nonEmpty {
            for combo in keys.split(separator: " ") {
                try Keys.post(Keys.parse(String(combo)), to: app.processIdentifier)
                try await Task.sleep(for: .milliseconds(60))
            }
        } else {
            throw ToolFailure("Give keys, such as cmd+s, or text.")
        }
        try await Task.sleep(for: .milliseconds(300))
        return ToolResult("Sent. Call app_ui or screenshot to see what changed.")
    }
}

enum AppControl {
    /// The element, or the nearest one above it, that is chosen by selecting it: a row of a list, table or sidebar.
    static func selectable(from element: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = element
        for _ in 0..<4 {
            guard let candidate = current else { return nil }
            var settable = DarwinBoolean(false)
            if AXUIElementIsAttributeSettable(candidate, kAXSelectedAttribute as CFString, &settable) == .success, settable.boolValue,
               ["AXRow", "AXCell", "AXOutlineRow", "AXTableRow"].contains(AppWindows.attribute(candidate, kAXRoleAttribute) as? String ?? "")
                || (AppWindows.attribute(candidate, kAXSubroleAttribute) as? String)?.hasSuffix("Row") == true {
                return candidate
            }
            current = AppWindows.attribute(candidate, kAXParentAttribute).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        }
        return nil
    }

    static func element(_ arguments: JSONValue, of app: NSRunningApplication) throws -> AXUIElement {
        guard let ref = arguments["ref"]?.intValue ?? arguments["ref"]?.numberValue.flatMap({ Int(exactly: $0) }) ?? arguments["ref"]?.stringValue.flatMap({ Int($0) }) else {
            throw ToolFailure("Give ref, the control's number from app_ui.")
        }
        guard let element = UIRefs.shared.element(ref, of: app.processIdentifier) else {
            throw ToolFailure("No control \(ref) of \(app.localizedName ?? "the app"): call app_ui for it first.")
        }
        return element
    }
}

// MARK: Keys

enum Keys {
    struct Combo: Equatable {
        var code: CGKeyCode
        var flags: CGEventFlags
    }

    static let named: [String: Int] = [
        "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space, "delete": kVK_Delete, "backspace": kVK_Delete,
        "forwarddelete": kVK_ForwardDelete, "escape": kVK_Escape, "esc": kVK_Escape, "left": kVK_LeftArrow, "right": kVK_RightArrow,
        "up": kVK_UpArrow, "down": kVK_DownArrow, "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7, "f8": kVK_F8,
        "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G,
        "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N,
        "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U,
        "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6,
        "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash,
        ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket, "-": kVK_ANSI_Minus,
        "=": kVK_ANSI_Equal, "`": kVK_ANSI_Grave, "\\": kVK_ANSI_Backslash,
    ]

    static let modifiers: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand, "⌘": .maskCommand, "shift": .maskShift, "⇧": .maskShift,
        "opt": .maskAlternate, "option": .maskAlternate, "alt": .maskAlternate, "⌥": .maskAlternate,
        "ctrl": .maskControl, "control": .maskControl, "⌃": .maskControl, "fn": .maskSecondaryFn,
    ]

    /// `cmd+shift+k`: the key last, its modifiers before it.
    static func parse(_ text: String) throws -> Combo {
        let parts = text.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let key = parts.last, !key.isEmpty else { throw ToolFailure("No key in “\(text)”.") }
        var flags: CGEventFlags = []
        for part in parts.dropLast() {
            guard let flag = modifiers[part] else { throw ToolFailure("“\(part)” isn’t a modifier: cmd, shift, option, ctrl or fn.") }
            flags.insert(flag)
        }
        guard let code = named[key] else { throw ToolFailure("“\(key)” isn’t a key this knows: a letter, a digit, return, tab, escape, arrows, f1–f12 and the like.") }
        return Combo(code: CGKeyCode(code), flags: flags)
    }

    static func post(_ combo: Combo, to pid: pid_t) throws {
        let source = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: combo.code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: combo.code, keyDown: false) else { throw ToolFailure("The key couldn’t be made.") }
        down.flags = combo.flags
        up.flags = combo.flags
        down.postToPid(pid)
        up.postToPid(pid)
    }

    static func type(_ text: String, to pid: pid_t) {
        let source = CGEventSource(stateID: .privateState)
        for chunk in Array(text.utf16).chunked(20) {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { continue }
            down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            down.postToPid(pid)
            up.postToPid(pid)
        }
    }
}

private extension Array {
    func chunked(_ size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
