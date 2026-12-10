import Foundation
import MCP

/// AI Studio's own Figma MCP server's tools, over Figma's REST API with a personal access token: a file's pages and
/// frames, a frame as an outline of its layers — sizes, auto layout, colours, texts and their fonts, components —
/// the frame drawn as a PNG for an agent to look at, the file's comments, and layers found by their text. Read only.
/// Figma's own remote MCP server lets in only the clients Figma has approved; this one needs only the token, or the
/// user's own OAuth app signed in through the browser.
public struct FigmaTools: Sendable {
    /// A personal access token, empty when `oauth` signs the requests.
    let token: String
    let oauth: FigmaOAuth?
    let base: URL
    /// Where pictures of frames are saved.
    let pictures: URL
    let session: URLSession

    public init(token: String, base: URL = URL(string: "https://api.figma.com/v1/")!, pictures: URL? = nil) {
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        oauth = nil
        self.base = base
        self.pictures = pictures ?? URL.applicationSupportDirectory.appending(path: "AI Studio/Figma", directoryHint: .isDirectory)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 90
        session = URLSession(configuration: configuration)
    }

    /// Requests signed with the OAuth app's tokens, refreshed as they run out.
    public init(oauth: FigmaOAuth, base: URL = URL(string: "https://api.figma.com/v1/")!, pictures: URL? = nil) {
        self.init(token: "", base: base, pictures: pictures)
        self = FigmaTools(copying: self, oauth: oauth)
    }

    private init(copying tools: FigmaTools, oauth: FigmaOAuth) {
        token = tools.token
        self.oauth = oauth
        base = tools.base
        pictures = tools.pictures
        session = tools.session
    }

    private static func string(_ description: String) -> Value { .object(["type": "string", "description": .string(description)]) }
    private static let link = string("A link to the file or to a frame in it, as Figma copies it (figma.com/design/KEY/Name?node-id=505-371723), or the file's key.")
    private static let node = string("A layer's id, 505:371723 or 505-371723; taken from the link's node-id when not given.")

    public var tools: [Tool] {
        let read = Tool.Annotations(readOnlyHint: true, openWorldHint: true)
        return [
            Tool(name: "figma_whoami", description: "The Figma user the token belongs to.", inputSchema: KafkaTools.schema([:]), annotations: read),
            Tool(name: "figma_file", description: "A file's name, when it changed, its pages and the frames on each with their ids and sizes. Start here when given a file rather than a frame.",
                 inputSchema: KafkaTools.schema(["url": Self.link], required: ["url"]), annotations: read),
            Tool(
                name: "figma_node",
                description: """
                    A frame or any layer as an outline of its layers, one a line: kind, name, id, size; auto layout \
                    (direction, gap, padding, alignment), fills and strokes as hex colours with their style names, corner \
                    radius, effects; texts with their words and font (family, size/line height, weight); instances with \
                    their component. Use it to build or check a screen against the design.
                    """,
                inputSchema: KafkaTools.schema([
                    "url": Self.link, "node_id": Self.node,
                    "depth": .object(["type": "integer", "description": "How many levels of layers under it; 6 by default, up to 12."]),
                ], required: ["url"]),
                annotations: read
            ),
            Tool(
                name: "figma_image",
                description: """
                    Draws frames or layers as pictures, saved on this Mac; gives each file's path — read it to see the design. \
                    PNG at 2× by default; svg or pdf for vector art.
                    """,
                inputSchema: KafkaTools.schema([
                    "url": Self.link, "node_id": Self.string("Layer ids, comma-separated; the link's node-id when not given."),
                    "format": .object(["type": "string", "enum": ["png", "jpg", "svg", "pdf"]]),
                    "scale": .object(["type": "number", "description": "0.01 to 4; 2 by default."]),
                ], required: ["url"]),
                annotations: read
            ),
            Tool(name: "figma_comments", description: "The file's comments, oldest first, with who wrote them, the layer they are on, replies and whether they are resolved.",
                 inputSchema: KafkaTools.schema(["url": Self.link, "unresolved_only": .object(["type": "boolean"])], required: ["url"]), annotations: read),
            Tool(
                name: "figma_find",
                description: "Layers whose name or text has the words, in a frame or in the whole file: their ids, kinds and the frame they are in — to find the screen or the element a task means.",
                inputSchema: KafkaTools.schema(["url": Self.link, "text": Self.string("Words to find, case ignored."), "node_id": Self.node], required: ["url", "text"]),
                annotations: read
            ),
        ]
    }

    public func call(_ name: String, _ arguments: [String: Value]) async -> CallTool.Result {
        do {
            return CallTool.Result(content: [.text(text: try await answer(name, arguments), annotations: nil, _meta: nil)])
        } catch {
            return CallTool.Result(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    typealias JSON = [String: Any]

    private func answer(_ name: String, _ arguments: [String: Value]) async throws -> String {
        func text(_ key: String) -> String? {
            let value = arguments[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        func place() throws -> (key: String, node: String?) {
            guard let url = text("url"), let place = Self.locate(url) else { throw KafkaTools.Problem("Give url: a Figma link or a file's key.") }
            return (place.key, text("node_id").map(Self.nodeID) ?? place.node)
        }

        switch name {
        case "figma_whoami":
            let me = try await object("me")
            return "\(me["handle"] ?? "") <\(me["email"] ?? "")>, id \(me["id"] ?? "")"
        case "figma_file":
            let (key, _) = try place()
            let file = try await object("files/\(key)", ["depth": "2"])
            var lines = ["\(file["name"] ?? key) — changed \(file["lastModified"] ?? "?"), version \(file["version"] ?? "?")"]
            for page in ((file["document"] as? JSON)?["children"] as? [JSON]) ?? [] {
                let frames = (page["children"] as? [JSON]) ?? []
                lines.append("Page \"\(page["name"] ?? "")\" \(page["id"] ?? "") — \(frames.count) layers")
                for frame in frames.prefix(200) { lines.append("  " + Self.headline(frame)) }
                if frames.count > 200 { lines.append("  … \(frames.count - 200) more") }
            }
            return lines.joined(separator: "\n")
        case "figma_node":
            let (key, node) = try place()
            guard let node else { throw KafkaTools.Problem("Give node_id, or a link with node-id; figma_file lists the frames.") }
            let depth = min(12, max(1, arguments["depth"]?.intValue ?? 6))
            let found = try await nodes(key, [node], depth: depth)
            guard let entry = found[node], let document = entry["document"] as? JSON else { throw KafkaTools.Problem("The file has no layer \(node).") }
            var outline = Outline(components: entry["components"] as? JSON ?? [:], styles: entry["styles"] as? JSON ?? [:], limit: 60_000)
            outline.add(document, depth: 0, levels: depth)
            return outline.text
        case "figma_image":
            let (key, node) = try place()
            let ids = (text("node_id").map { $0.split(separator: ",").map { Self.nodeID(String($0)) } } ?? node.map { [$0] }) ?? []
            guard !ids.isEmpty else { throw KafkaTools.Problem("Give node_id, or a link with node-id.") }
            let format = text("format") ?? "png"
            let scale = min(4, max(0.01, arguments["scale"]?.doubleValue ?? Double(arguments["scale"]?.intValue ?? 2)))
            let answer = try await object("images/\(key)", ["ids": ids.joined(separator: ","), "format": format, "scale": String(scale)])
            if let error = answer["err"] as? String, !error.isEmpty { throw KafkaTools.Problem("Figma couldn't draw it: \(error).") }
            let links = answer["images"] as? JSON ?? [:]
            try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
            var lines: [String] = []
            for id in ids {
                guard let address = links[id] as? String, let url = URL(string: address) else {
                    lines.append("\(id): nothing to draw (hidden or empty)")
                    continue
                }
                let (data, response) = try await session.data(from: url)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw KafkaTools.Problem("The picture of \(id) couldn't be downloaded.") }
                let file = pictures.appending(path: "\(key)-\(id.replacingOccurrences(of: ":", with: "-"))@\(Self.number(scale))x.\(format)")
                try data.write(to: file)
                lines.append("\(id): \(file.path) (\(data.count / 1024) KB)")
            }
            return lines.joined(separator: "\n")
        case "figma_comments":
            let (key, _) = try place()
            let comments = (try await object("files/\(key)/comments")["comments"] as? [JSON]) ?? []
            let unresolvedOnly = arguments["unresolved_only"]?.boolValue == true
            let replies = Dictionary(grouping: comments.filter { ($0["parent_id"] as? String).map { !$0.isEmpty } ?? false }) { $0["parent_id"] as? String ?? "" }
            let threads = comments
                .filter { ($0["parent_id"] as? String).map(\.isEmpty) ?? true }
                .filter { !unresolvedOnly || ($0["resolved_at"] is NSNull || $0["resolved_at"] == nil) }
                .sorted { ($0["created_at"] as? String ?? "") < ($1["created_at"] as? String ?? "") }
            guard !threads.isEmpty else { return "No comments." }
            return threads.map { comment in
                var line = Self.comment(comment)
                if let node = (comment["client_meta"] as? JSON)?["node_id"] as? String { line += " — on \(node)" }
                if !(comment["resolved_at"] is NSNull), comment["resolved_at"] != nil { line += " — resolved" }
                for reply in (replies[comment["id"] as? String ?? ""] ?? []).sorted(by: { ($0["created_at"] as? String ?? "") < ($1["created_at"] as? String ?? "") }) {
                    line += "\n    ↳ " + Self.comment(reply)
                }
                return line
            }.joined(separator: "\n")
        case "figma_find":
            let (key, node) = try place()
            guard let words = text("text")?.lowercased() else { throw KafkaTools.Problem("Give text.") }
            let root: JSON
            if let node {
                guard let document = try await nodes(key, [node], depth: nil)[node]?["document"] as? JSON else { throw KafkaTools.Problem("The file has no layer \(node).") }
                root = document
            } else {
                root = try await object("files/\(key)")["document"] as? JSON ?? [:]
            }
            var hits: [String] = []
            Self.find(words, in: root, frame: nil, hits: &hits)
            guard !hits.isEmpty else { return "Nothing has “\(words)”." }
            return hits.prefix(100).joined(separator: "\n") + (hits.count > 100 ? "\n… \(hits.count - 100) more" : "")
        default:
            throw KafkaTools.Problem("No tool \(name).")
        }
    }

    // MARK: Figma's API

    private func request(_ path: String, _ query: [String: String] = [:]) async throws -> Data {
        guard var components = URLComponents(string: base.absoluteString + path) else { throw KafkaTools.Problem("Bad path \(path).") }
        if !query.isEmpty { components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let url = components.url else { throw KafkaTools.Problem("Bad path \(path).") }
        var request = URLRequest(url: url)
        if let oauth {
            request.setValue("Bearer " + (try await oauth.accessToken()), forHTTPHeaderField: "Authorization")
        } else {
            request.setValue(token, forHTTPHeaderField: "X-Figma-Token")
        }
        var (data, response) = try await session.data(for: request)
        // An OAuth token Figma no longer takes — refreshed elsewhere, revoked — gets one refresh before giving up.
        if let oauth, (response as? HTTPURLResponse)?.statusCode == 401, let access = try? await oauth.refreshed() {
            request.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
            (data, response) = try await session.data(for: request)
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let object = try? JSONSerialization.jsonObject(with: data) as? JSON
            let message = (object?["err"] ?? object?["message"]).map { "\($0)" }
            if oauth != nil, status == 401 {
                throw KafkaTools.Problem("Figma didn't accept the sign-in: \(message ?? ""). Sign in again in AI Studio — Edit Project → MCP servers → the Figma server.")
            }
            if status == 401 || (status == 403 && message?.lowercased().contains("token") == true) {
                throw KafkaTools.Problem("Figma didn't accept the token: \(message ?? ""). Make one in Figma → Settings → Security → Personal access tokens with File content read.")
            }
            switch status {
            case 403: throw KafkaTools.Problem("Figma refused\(message.map { ": \($0)" } ?? ""): the token's user may not have access to this file.")
            case 404: throw KafkaTools.Problem("Figma has no such file\(message.map { " (\($0))" } ?? ""), or the token's user can't see it.")
            case 429: throw KafkaTools.Problem("Figma's rate limit: try again in \(http?.value(forHTTPHeaderField: "Retry-After") ?? "a minute") seconds.")
            default: throw KafkaTools.Problem("Figma answered \(status)\(message.map { ": \($0)" } ?? "").")
            }
        }
        return data
    }

    private func object(_ path: String, _ query: [String: String] = [:]) async throws -> JSON {
        guard let object = try JSONSerialization.jsonObject(with: try await request(path, query)) as? JSON else {
            throw KafkaTools.Problem("Figma's answer to \(path) isn't an object.")
        }
        return object
    }

    private func nodes(_ key: String, _ ids: [String], depth: Int?) async throws -> [String: JSON] {
        var query = ["ids": ids.joined(separator: ",")]
        if let depth { query["depth"] = String(depth) }
        let answer = try await object("files/\(key)/nodes", query)
        return (answer["nodes"] as? JSON ?? [:]).compactMapValues { $0 as? JSON }
    }

    // MARK: Links

    /// The file's key and the layer a link points at: `figma.com/design/KEY/Name?node-id=1-2`, `/file/`, `/proto/`,
    /// `/board/`, a branch's `/design/KEY/branch/BRANCH/…` (the branch is the file), or a bare key.
    static func locate(_ input: String) -> (key: String, node: String?)? {
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return nil }
        guard input.contains("figma.com"), let url = URL(string: input.contains("://") ? input : "https://" + input) else {
            return input.contains("/") || input.contains(" ") ? nil : (input, nil)
        }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let kind = parts.firstIndex(where: { ["file", "design", "proto", "board", "slides", "deck"].contains($0) }), kind + 1 < parts.count else { return nil }
        var key = parts[kind + 1]
        if kind + 3 < parts.count, parts[kind + 2] == "branch" { key = parts[kind + 3] }
        let node = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "node-id" }?.value
        return (key, node.map(nodeID))
    }

    /// A layer's id as the API has it: links write 505-371723, the API 505:371723.
    static func nodeID(_ given: String) -> String {
        let id = given.trimmingCharacters(in: .whitespacesAndNewlines).removingPercentEncoding ?? given
        return id.contains(":") ? id : id.replacingOccurrences(of: "-", with: ":")
    }

    // MARK: Text

    static func number(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }

    static func size(_ node: JSON) -> String? {
        guard let box = node["absoluteBoundingBox"] as? JSON, let width = box["width"] as? Double, let height = box["height"] as? Double else { return nil }
        return "\(number(width))×\(number(height))"
    }

    static func headline(_ node: JSON) -> String {
        var line = "\(node["type"] ?? "?") \"\(node["name"] ?? "")\" \(node["id"] ?? "")"
        if let size = size(node) { line += " " + size }
        return line
    }

    static func comment(_ comment: JSON) -> String {
        let user = (comment["user"] as? JSON)?["handle"] ?? "?"
        let date = (comment["created_at"] as? String).map { String($0.prefix(10)) } ?? ""
        return "\(date) \(user): \(comment["message"] ?? "")"
    }

    static func hex(_ color: JSON, opacity: Double = 1) -> String {
        func byte(_ key: String) -> Int { Int((((color[key] as? Double) ?? 0) * 255).rounded()) }
        let alpha = ((color["a"] as? Double) ?? 1) * opacity
        var text = String(format: "#%02X%02X%02X", byte("r"), byte("g"), byte("b"))
        if alpha < 0.999 { text += " \(Int((alpha * 100).rounded()))%" }
        return text
    }

    /// Fills or strokes as they look: a colour, a gradient's stops, a picture.
    static func paints(_ paints: Any?) -> String? {
        let shown = ((paints as? [JSON]) ?? []).filter { $0["visible"] as? Bool != false }
        guard !shown.isEmpty else { return nil }
        return shown.map { paint -> String in
            let opacity = (paint["opacity"] as? Double) ?? 1
            switch paint["type"] as? String {
            case "SOLID": return hex(paint["color"] as? JSON ?? [:], opacity: opacity)
            case "IMAGE": return "image"
            case let kind?:
                let stops = ((paint["gradientStops"] as? [JSON]) ?? []).compactMap { ($0["color"] as? JSON).map { hex($0, opacity: opacity) } }
                return kind.lowercased().replacingOccurrences(of: "gradient_", with: "") + " gradient " + stops.joined(separator: "→")
            default: return "?"
            }
        }.joined(separator: ", ")
    }

    /// Layers matching the words, depth first.
    static func find(_ words: String, in node: JSON, frame: String?, hits: inout [String]) {
        let name = (node["name"] as? String) ?? ""
        let characters = (node["characters"] as? String) ?? ""
        if name.lowercased().contains(words) || characters.lowercased().contains(words) {
            var line = headline(node)
            if !characters.isEmpty { line += " — \"\(characters.prefix(120))\"" }
            if let frame { line += " — in \(frame)" }
            hits.append(line)
        }
        let isFrame = ["FRAME", "COMPONENT", "COMPONENT_SET", "SECTION"].contains(node["type"] as? String ?? "")
        let inside = isFrame && frame == nil ? "\"\(name)\" \(node["id"] ?? "")" : frame
        for child in (node["children"] as? [JSON]) ?? [] { find(words, in: child, frame: inside, hits: &hits) }
    }

    /// A layer tree as indented lines, cut at `limit` characters.
    struct Outline {
        let components: JSON
        let styles: JSON
        let limit: Int
        private(set) var text = ""
        private var cut = false

        init(components: JSON, styles: JSON, limit: Int) {
            self.components = components
            self.styles = styles
            self.limit = limit
        }

        mutating func add(_ node: JSON, depth: Int, levels: Int) {
            guard !cut, node["visible"] as? Bool != false else { return }
            let line = String(repeating: "  ", count: depth) + describe(node)
            if text.count + line.count > limit {
                text += "… cut here; ask for a layer below with its id, or less depth\n"
                cut = true
                return
            }
            text += line + "\n"
            let children = (node["children"] as? [JSON]) ?? []
            if depth + 1 >= levels, !children.isEmpty {
                text += String(repeating: "  ", count: depth + 1) + "… \(children.count) layers inside\n"
                return
            }
            for child in children { add(child, depth: depth + 1, levels: levels) }
        }

        func style(_ node: JSON, _ kind: String) -> String? {
            guard let id = (node["styles"] as? JSON)?[kind] as? String else { return nil }
            return (styles[id] as? JSON)?["name"] as? String
        }

        func describe(_ node: JSON) -> String {
            var parts = [FigmaTools.headline(node)]
            let type = node["type"] as? String ?? ""
            if type == "INSTANCE", let id = node["componentId"] as? String, let component = (components[id] as? JSON)?["name"] as? String {
                parts.append("instance of \(component)")
            }
            if let mode = node["layoutMode"] as? String, mode != "NONE" {
                var layout = "auto layout \(mode == "HORIZONTAL" ? "row" : "column")"
                if let gap = node["itemSpacing"] as? Double, gap != 0 { layout += " gap \(FigmaTools.number(gap))" }
                let pads = ["paddingTop", "paddingRight", "paddingBottom", "paddingLeft"].map { (node[$0] as? Double) ?? 0 }
                if pads.contains(where: { $0 != 0 }) {
                    layout += " padding " + (Set(pads).count == 1 ? FigmaTools.number(pads[0]) : pads.map(FigmaTools.number).joined(separator: " "))
                }
                if let main = node["primaryAxisAlignItems"] as? String, main != "MIN" { layout += " main \(main.lowercased())" }
                if let cross = node["counterAxisAlignItems"] as? String, cross != "MIN" { layout += " cross \(cross.lowercased())" }
                if node["layoutWrap"] as? String == "WRAP" { layout += " wrap" }
                parts.append(layout)
            }
            for (key, sizing) in [("layoutSizingHorizontal", "width"), ("layoutSizingVertical", "height")] {
                if let value = node[key] as? String, value != "FIXED" { parts.append("\(sizing) \(value.lowercased())") }
            }
            if type == "TEXT" {
                if let characters = node["characters"] as? String { parts.append("\"\(characters.count > 300 ? String(characters.prefix(300)) + "…" : characters)\"") }
                if let font = node["style"] as? JSON {
                    var text = "\(font["fontFamily"] ?? "?") \(FigmaTools.number(font["fontSize"] as? Double ?? 0))"
                    if let line = font["lineHeightPx"] as? Double { text += "/\(FigmaTools.number(line))" }
                    if let weight = font["fontWeight"] as? Double { text += " \(FigmaTools.number(weight))" }
                    if let spacing = font["letterSpacing"] as? Double, spacing != 0 { text += " tracking \(FigmaTools.number(spacing))" }
                    if let align = font["textAlignHorizontal"] as? String, align != "LEFT" { text += " \(align.lowercased())" }
                    if let style = style(node, "text") { text += " (\(style))" }
                    parts.append(text)
                }
            }
            if let fills = FigmaTools.paints(node["fills"]) { parts.append((type == "TEXT" ? "colour " : "fill ") + fills + (style(node, "fill").map { " (\($0))" } ?? "")) }
            if let strokes = FigmaTools.paints(node["strokes"]) {
                parts.append("stroke \(FigmaTools.number(node["strokeWeight"] as? Double ?? 1)) \(strokes)" + (style(node, "stroke").map { " (\($0))" } ?? ""))
            }
            if let radius = node["cornerRadius"] as? Double, radius != 0 {
                parts.append("radius \(FigmaTools.number(radius))")
            } else if let radii = node["rectangleCornerRadii"] as? [Double], radii.contains(where: { $0 != 0 }) {
                parts.append("radius " + radii.map(FigmaTools.number).joined(separator: " "))
            }
            let effects = ((node["effects"] as? [JSON]) ?? []).filter { $0["visible"] as? Bool != false }
            if !effects.isEmpty {
                parts.append(effects.map { effect -> String in
                    let kind = (effect["type"] as? String ?? "").lowercased().replacingOccurrences(of: "_", with: " ")
                    guard kind.contains("shadow"), let offset = effect["offset"] as? JSON else { return kind + " \(FigmaTools.number(effect["radius"] as? Double ?? 0))" }
                    return "\(kind) \(FigmaTools.number(offset["x"] as? Double ?? 0)) \(FigmaTools.number(offset["y"] as? Double ?? 0)) blur \(FigmaTools.number(effect["radius"] as? Double ?? 0)) \(FigmaTools.hex(effect["color"] as? JSON ?? [:]))"
                }.joined(separator: ", ") + (style(node, "effect").map { " (\($0))" } ?? ""))
            }
            if let opacity = node["opacity"] as? Double, opacity < 0.999 { parts.append("opacity \(Int((opacity * 100).rounded()))%") }
            return parts.joined(separator: " · ")
        }
    }
}
