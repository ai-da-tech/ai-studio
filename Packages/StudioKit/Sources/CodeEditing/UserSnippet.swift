import Foundation

/// User templates use numbered LSP tab stops but leave language variables such as $user intact.
public struct UserSnippet: Codable, Identifiable, Equatable, Sendable {
    public static let storageKey = "Editor.UserSnippets.v1"
    public var id = UUID()
    public var trigger: String
    public var title: String
    public var extensions: String
    public var project: String?
    public var hotkey: Int?
    public var body: String

    public init(trigger: String = "", title: String = "", extensions: String = "", body: String = "") {
        self.trigger = trigger
        self.title = title
        self.extensions = extensions
        self.body = body
    }

    public static func read(_ data: Data) -> [Self] {
        (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }

    public var suffixes: Set<String> {
        Set(extensions.lowercased().split { $0 == "," || $0.isWhitespace }.map {
            String($0.drop(while: { $0 == "." }))
        })
    }

    public func matches(fileName: String) -> Bool {
        let types = suffixes
        return types.isEmpty || types.contains((fileName as NSString).pathExtension.lowercased())
    }

    public var validTrigger: Bool {
        guard let first = trigger.first, !first.isNumber else { return false }
        return trigger.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }
    }

    public func conflicts(with other: Self) -> Bool {
        id != other.id && (trigger == other.trigger || (hotkey != nil && hotkey == other.hotkey)) &&
            (project == nil || other.project == nil || project == other.project) &&
            (suffixes.isEmpty || other.suffixes.isEmpty || !suffixes.isDisjoint(with: other.suffixes))
    }

    /// Keep a pasted selection literal, including regular expressions, interpolation and shell variables.
    public static func literal(_ selection: String) -> String {
        let lines = selection.components(separatedBy: "\n")
        let indents = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { String($0.prefix { $0 == " " || $0 == "\t" }) }
        var common = indents.first ?? ""
        for indent in indents.dropFirst() { common = common.commonPrefix(with: indent) }
        return lines.map { String($0.dropFirst(common.count)) }.joined(separator: "\n")
            .replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "$", with: "\\$")
    }

    public func expansion(indent: String = "") -> (text: String, stops: [NSRange]) {
        let result = linked(indent: indent)
        return (result.text, result.groups.map { $0[0] })
    }

    func linked(indent: String, file: String = "", selection: String = "", context: [String: String] = [:]) -> (text: String, groups: [[NSRange]], transforms: [SnippetTransform], choices: [Int: [String]]) {
        let source = body.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: "\n" + indent)
        let now = Date()
        let date = now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        let time = Calendar.current.dateComponents([.hour, .minute, .second], from: now)
        var variables = [
            "TM_FILENAME": file, "TM_FILENAME_BASE": (file as NSString).deletingPathExtension,
            "TM_SELECTED_TEXT": selection, "CURRENT_YEAR": String(date.prefix(4)),
            "CURRENT_YEAR_SHORT": String(date.dropFirst(2).prefix(2)),
            "CURRENT_MONTH": String(date.dropFirst(5).prefix(2)), "CURRENT_DATE": String(date.suffix(2)),
            "CURRENT_HOUR": String(format: "%02d", time.hour ?? 0),
            "CURRENT_MINUTE": String(format: "%02d", time.minute ?? 0),
            "CURRENT_SECOND": String(format: "%02d", time.second ?? 0),
            "CURRENT_SECONDS_UNIX": String(Int(now.timeIntervalSince1970)),
            "CURRENT_DAY_NAME": now.formatted(.dateTime.weekday(.wide)),
            "CURRENT_DAY_NAME_SHORT": now.formatted(.dateTime.weekday(.abbreviated)),
            "CURRENT_MONTH_NAME": now.formatted(.dateTime.month(.wide)),
            "CURRENT_MONTH_NAME_SHORT": now.formatted(.dateTime.month(.abbreviated)),
            "CURSOR_INDEX": "0", "CURSOR_NUMBER": "1"
        ]
        if source.contains("UUID") { variables["UUID"] = UUID().uuidString.lowercased() }
        if source.contains("RANDOM") {
            variables["RANDOM"] = String(format: "%06d", Int.random(in: 0...999999))
            variables["RANDOM_HEX"] = String(format: "%06x", Int.random(in: 0...0xffffff))
        }
        variables.merge(context) { _, value in value }
        return Snippet.linked(source, expandVariables: false, variables: variables)
    }

    func completion() -> EditorCompletion {
        var item = EditorCompletion(label: trigger, detail: title.isEmpty ? nil : title,
                                    documentation: nil, insert: body, kind: 15)
        item.isSnippet = true
        item.origin = .user
        return item
    }
}

enum LocalCompletions {
    /// Scan a bounded window. Keep the nearest spelling first, skipping the identifier being edited.
    static func words(in text: NSString, start: Int, end: Int, excluding: Set<String>) -> [EditorCompletion] {
        let left = max(0, start - 8192), right = min(text.length, end + 4096)
        var seen = excluding
        var result: [EditorCompletion] = []
        func collect(_ part: String, backwards: Bool) {
            var words = part.split { !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "$" }
            if backwards { words.reverse() }
            for word in words where word.count >= 3 && word.count <= 100 && word.first?.isNumber == false {
                let name = String(word)
                guard seen.insert(name).inserted else { continue }
                var item = EditorCompletion(label: name, detail: nil, documentation: nil, insert: name, kind: 1)
                item.origin = .document
                result.append(item)
                if result.count >= 400 { break }
            }
        }
        let before = text.substring(with: NSRange(location: left, length: start - left))
        let after = text.substring(with: NSRange(location: end, length: right - end))
        collect(before, backwards: true)
        collect(String(after.drop(while: { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" })), backwards: false)
        return result
    }
}
