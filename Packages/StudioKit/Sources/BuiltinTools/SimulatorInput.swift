import AgentKit
import Foundation

/// Hands on a running simulator through AXe (github.com/cameroncooke/AXe), a program AI Studio installs from its
/// releases: taps, typing, swipes, hardware buttons and keys, and the screen's accessibility tree, which says what
/// is where — all without a window, in points as the app lays itself out. Reading the tree doesn't change anything;
/// the rest goes through the permission gate.
struct AXe: Sendable {
    let executable: URL

    func run(_ arguments: [String], on device: SimulatorDevice, timeout: Duration = .seconds(60), input: Data? = nil, limit: Int = 100_000) async throws -> ProcessOutput {
        try await ProcessRunner.run(executable.path(percentEncoded: false), arguments + ["--udid", device.udid], timeout: timeout, limit: limit, input: input)
    }

    /// The device, which must be running.
    static func running(_ arguments: JSONValue) async throws -> SimulatorDevice {
        let device = try await Simctl.device(arguments)
        guard device.isBooted else { throw ToolFailure("\(device.name) isn’t running; start it with simulator_boot.") }
        return device
    }

    static func failure(_ result: ProcessOutput, _ fallback: String) -> ToolResult {
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return ToolResult(text.isEmpty ? fallback : clippedOutput(text.replacingOccurrences(of: "Error: ", with: "")), isError: true)
    }
}

/// The accessibility tree as AXe gives it, made short for an agent: one line per element that says something —
/// its kind, label, value and identifier — with its frame and the point to tap, nested as on screen.
enum UITree {
    static func compact(_ json: Data, limit: Int = 400) -> String {
        guard let roots = (try? JSONSerialization.jsonObject(with: json)) as? [[String: Any]] else { return "" }
        var lines: [String] = []
        var seen = Set<String>()
        func number(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? 0 }
        func walk(_ node: [String: Any], depth: Int) {
            let label = (node["AXLabel"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let value = (node["AXValue"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            // Identifiers that carry state after a `?` keep their name only.
            let id = (node["AXUniqueId"] as? String).flatMap { $0.isEmpty ? nil : String($0.split(separator: "?").first ?? "") }
            var shown = depth
            if label != nil || value != nil || id != nil {
                let frame = node["frame"] as? [String: Any] ?? [:]
                let (x, y, width, height) = (number(frame["x"]), number(frame["y"]), number(frame["width"]), number(frame["height"]))
                var text = node["type"] as? String ?? "Element"
                if let label { text += " “\(oneLine(label))”" }
                if let value { text += " = “\(oneLine(value))”" }
                if let id { text += " #\(id)" }
                if node["enabled"] as? Bool == false { text += " (disabled)" }
                text += " [\(Int(x.rounded())),\(Int(y.rounded())) \(Int(width.rounded()))×\(Int(height.rounded()))] tap \(Int((x + width / 2).rounded())),\(Int((y + height / 2).rounded()))"
                if seen.insert(text).inserted {
                    lines.append(String(repeating: "  ", count: depth) + text)
                    shown = depth + 1
                }
            }
            for child in node["children"] as? [[String: Any]] ?? [] { walk(child, depth: shown) }
        }
        for root in roots { walk(root, depth: 0) }
        if lines.count > limit { return lines.prefix(limit).joined(separator: "\n") + "\n… \(lines.count - limit) more" }
        return lines.joined(separator: "\n")
    }

    private static func oneLine(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\u{200e}", with: "")
        return flat.count > 120 ? String(flat.prefix(120)) + "…" : flat
    }
}

private let deviceProperty = ("device", "string", "The simulator: a name, a UDID, or \"booted\" for the running one (the default).")

struct SimulatorUITool: Tool {
    let axe: AXe
    let spec = ToolSpec(
        name: "simulator_ui",
        description: "Read what is on a running simulator's screen as its accessibility tree: each element's kind, label, value and #identifier, its frame in points and the point to tap. Read it before tapping, and again after, to see what changed.",
        inputSchema: schema([deviceProperty], required: []),
        risk: .read
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let device = try await AXe.running(arguments)
        let result = try await axe.run(["describe-ui"], on: device, limit: 50_000_000)
        guard result.status == 0 else { return AXe.failure(result, "Couldn’t read \(device.name)’s screen.") }
        let tree = UITree.compact(Data(result.output.utf8))
        return ToolResult(tree.isEmpty ? "Nothing on \(device.name)’s screen says what it is." : "\(device.name), in points:\n" + tree)
    }
}

struct SimulatorTapTool: Tool {
    let axe: AXe
    let spec = ToolSpec(
        name: "simulator_tap",
        description: "Tap on a running simulator: at a point (x and y in points, as simulator_ui gives them), or the element with this accessibility label or #identifier. Optionally a long press (hold seconds) or a double tap (count 2).",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "x": .object(["type": .string("number"), "description": .string("Points from the left.")]),
                "y": .object(["type": .string("number"), "description": .string("Points from the top.")]),
                "label": .object(["type": .string("string"), "description": .string("The element's accessibility label, such as Continue.")]),
                "id": .object(["type": .string("string"), "description": .string("The element's accessibility identifier, without the #.")]),
                "hold": .object(["type": .string("number"), "description": .string("Seconds to hold, for a long press.")]),
                "count": .object(["type": .string("integer"), "description": .string("2 for a double tap.")]),
                "device": .object(["type": .string("string"), "description": .string(deviceProperty.2)]),
            ]),
            "required": .array([]),
        ]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        var tap = ["tap"]
        if let id = arguments.optionalString("id") {
            tap += ["--id", id.hasPrefix("#") ? String(id.dropFirst()) : id, "--wait-timeout", "5"]
        } else if let label = arguments.optionalString("label") {
            tap += ["--label", label, "--wait-timeout", "5"]
        } else if let x = arguments["x"]?.numberValue, let y = arguments["y"]?.numberValue {
            tap += ["-x", Self.format(x), "-y", Self.format(y)]
        } else {
            throw ToolFailure("Give x and y, a label or an id.")
        }
        if let hold = arguments["hold"]?.numberValue, hold > 0 { tap += ["--hold", Self.format(hold)] }
        if let count = arguments["count"]?.numberValue, count > 1 { tap += ["--count", String(Int(count))] }
        let device = try await AXe.running(arguments)
        let result = try await axe.run(tap, on: device)
        guard result.status == 0 else { return AXe.failure(result, "The tap on \(device.name) didn’t happen.") }
        return ToolResult("Tapped on \(device.name). " + result.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func format(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }
}

struct SimulatorTypeTool: Tool {
    let axe: AXe
    let spec = ToolSpec(
        name: "simulator_type",
        description: "Type text into the focused field of a running simulator, as its hardware keyboard would; tap the field first. Set submit to press Return after it.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "text": .object(["type": .string("string"), "description": .string("What to type.")]),
                "submit": .object(["type": .string("boolean"), "description": .string("Press Return after typing.")]),
                "device": .object(["type": .string("string"), "description": .string(deviceProperty.2)]),
            ]),
            "required": .array([.string("text")]),
        ]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let text = try arguments.string("text")
        let device = try await AXe.running(arguments)
        // From standard input, so text that starts with a dash isn't taken for an option.
        let typed = try await axe.run(["type", "--stdin"], on: device, timeout: .seconds(120), input: Data(text.utf8))
        guard typed.status == 0 else { return AXe.failure(typed, "Couldn’t type on \(device.name).") }
        if arguments["submit"] == .bool(true) {
            let enter = try await axe.run(["key", "40"], on: device)
            guard enter.status == 0 else { return AXe.failure(enter, "Typed, but Return wasn’t pressed.") }
        }
        return ToolResult("Typed \(text.count) characters on \(device.name)" + (arguments["submit"] == .bool(true) ? " and pressed Return." : "."))
    }
}

struct SimulatorSwipeTool: Tool {
    let axe: AXe
    let spec = ToolSpec(
        name: "simulator_swipe",
        description: "Swipe on a running simulator from one point to another, in points; or scroll the middle of the screen by direction: up shows what is below, down what is above.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "direction": .object(["type": .string("string"), "enum": .array(["up", "down", "left", "right"].map(JSONValue.string)), "description": .string("Instead of points: where the finger moves.")]),
                "from_x": .object(["type": .string("number")]),
                "from_y": .object(["type": .string("number")]),
                "to_x": .object(["type": .string("number")]),
                "to_y": .object(["type": .string("number")]),
                "device": .object(["type": .string("string"), "description": .string(deviceProperty.2)]),
            ]),
            "required": .array([]),
        ]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let device = try await AXe.running(arguments)
        let points: (Double, Double, Double, Double)
        if let a = arguments["from_x"]?.numberValue, let b = arguments["from_y"]?.numberValue, let c = arguments["to_x"]?.numberValue, let d = arguments["to_y"]?.numberValue {
            points = (a, b, c, d)
        } else if let direction = arguments.optionalString("direction") {
            let (width, height) = try await screenSize(device)
            let (cx, cy) = (width / 2, height / 2)
            switch direction {
            case "up": points = (cx, height * 0.7, cx, height * 0.3)
            case "down": points = (cx, height * 0.3, cx, height * 0.7)
            case "left": points = (width * 0.8, cy, width * 0.2, cy)
            case "right": points = (width * 0.2, cy, width * 0.8, cy)
            default: throw ToolFailure("The direction is up, down, left or right.")
            }
        } else {
            throw ToolFailure("Give from_x, from_y, to_x and to_y, or a direction.")
        }
        let format = SimulatorTapTool.format
        let result = try await axe.run(["swipe", "--start-x", format(points.0), "--start-y", format(points.1), "--end-x", format(points.2), "--end-y", format(points.3)], on: device)
        guard result.status == 0 else { return AXe.failure(result, "The swipe on \(device.name) didn’t happen.") }
        return ToolResult("Swiped on \(device.name) from \(format(points.0)),\(format(points.1)) to \(format(points.2)),\(format(points.3)).")
    }

    /// The active screen in points.
    private func screenSize(_ device: SimulatorDevice) async throws -> (Double, Double) {
        let json = try await ProcessRunner.run(axe.executable.path(percentEncoded: false), ["--output", "json", "displays", "--udid", device.udid], timeout: .seconds(30))
        guard json.status == 0 else { throw ToolFailure("Couldn’t read \(device.name)’s screen size.") }
        return try Self.size(inDisplays: Data(json.output.utf8))
    }

    static func size(inDisplays data: Data) throws -> (Double, Double) {
        let object = try JSONValue(json: data)
        guard let screen = object["data"]?["result"]?["activeScreen"], let width = screen["width"]?.numberValue, let height = screen["height"]?.numberValue else {
            throw ToolFailure("AXe didn’t say the screen’s size.")
        }
        return (width, height)
    }
}

struct SimulatorButtonTool: Tool {
    let axe: AXe
    static let keys = ["return": "40", "escape": "41", "backspace": "42", "tab": "43", "space": "44"]
    let spec = ToolSpec(
        name: "simulator_press",
        description: "Press a hardware button (home, lock, side-button, siri) or a key (return, escape, backspace, tab, space) on a running simulator.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "button": .object(["type": .string("string"), "enum": .array(["home", "lock", "side-button", "siri", "return", "escape", "backspace", "tab", "space"].map(JSONValue.string))]),
                "device": .object(["type": .string("string"), "description": .string(deviceProperty.2)]),
            ]),
            "required": .array([.string("button")]),
        ]),
        risk: .write
    )

    func call(_ arguments: JSONValue) async throws -> ToolResult {
        let button = try arguments.string("button").lowercased()
        let device = try await AXe.running(arguments)
        let command = Self.keys[button].map { ["key", $0] } ?? ["button", button]
        let result = try await axe.run(command, on: device)
        guard result.status == 0 else { return AXe.failure(result, "\(button) wasn’t pressed on \(device.name).") }
        return ToolResult("Pressed \(button) on \(device.name).")
    }
}
