import AppKit

public enum EditorAction: String, CaseIterable, Sendable {
    case assist
    case zen, focusCode, presentCode, panelProfiles
    case refactor, extractVariable, extractMethod, extractConstant, inlineVariable, imports
    case everywhere, recentFiles, recentPlaces, switchTabs, reopen, bookmark, bookmarks, nextIssue, prevIssue, quickDoc, parameters, peek
    case expand, shrink, nextMatch, allMatches, join, blockComment, finish, moveScopeUp, moveScopeDown, deleteWordEnd, smartPaste
    case duplicate, delete, up, down, above, below, selectLine, selectWord, toggleCase
    case definition, implementations, usages, fileSymbols, workspaceSymbols, goToLine, back, forward
    case format, fixes, rename, completions
    case goToFile, findInFiles, saveAll

    func standard(jetBrains: Bool) -> EditorShortcut? {
        switch self {
        case .assist: .init("i", .command)
        case .zen: .init("z", [.control, .command, .option])
        case .focusCode: .init("d", [.control, .command, .option])
        case .presentCode: .init("p", [.control, .command, .option])
        case .panelProfiles: .init("l", [.control, .command, .option])
        case .refactor: .init("t", .control)
        case .extractVariable: .init("v", [.command, .option])
        case .extractMethod: .init("m", [.command, .option])
        case .extractConstant: .init("c", [.command, .option])
        case .inlineVariable: .init("n", [.command, .option])
        case .imports: .init("o", [.control, .option])
        case .everywhere: .init("k", [.command, .control])
        case .recentFiles: .init("e", .command)
        case .recentPlaces: .init("e", [.command, .control])
        case .switchTabs: .init("\t", .control)
        case .reopen: .init("t", [.command, .shift])
        case .bookmark: .init("\u{f706}", [])
        case .bookmarks: .init("\u{f706}", .command)
        case .nextIssue: jetBrains ? .init("\u{f705}", []) : nil
        case .prevIssue: .init("\u{f705}", .shift)
        case .quickDoc: .init("\u{f704}", [])
        case .parameters: .init("p", .command)
        case .peek: jetBrains ? .init(" ", .option) : .init(" ", [.option, .command])
        case .expand: jetBrains ? .init("\u{f700}", .option) : nil
        case .shrink: jetBrains ? .init("\u{f701}", .option) : nil
        case .nextMatch: jetBrains ? .init("g", .control) : nil
        case .allMatches: .init("g", [.control, .command])
        case .join: .init("j", [.control, .shift])
        case .blockComment: .init("/", [.option, .command])
        case .finish: .init("\r", [.shift, .command])
        case .moveScopeUp: jetBrains ? .init("\u{f700}", [.command, .shift]) : nil
        case .moveScopeDown: jetBrains ? .init("\u{f701}", [.command, .shift]) : nil
        case .deleteWordEnd: .init("\u{f728}", .option)
        case .smartPaste: .init("v", [.control, .shift])
        case .duplicate: .init("d", .command)
        case .delete: .init("\u{7f}", .command)
        case .up: .init("\u{f700}", [.shift, .option])
        case .down: .init("\u{f701}", [.shift, .option])
        case .above: .init("\r", [.command, .option])
        case .below: .init("\r", .shift)
        case .selectLine, .selectWord: nil
        case .toggleCase: jetBrains ? .init("u", [.command, .shift]) : nil
        case .definition: jetBrains ? .init("b", .command) : .init("\u{f70f}", [])
        case .implementations: jetBrains ? .init("b", [.command, .option]) : .init("\u{f70f}", .command)
        case .usages: jetBrains ? .init("\u{f70a}", .option) : .init("\u{f70f}", .shift)
        case .fileSymbols: jetBrains ? .init("\u{f70f}", .command) : .init("o", [.command, .option])
        case .workspaceSymbols: jetBrains ? .init("o", [.command, .option]) : .init("t", .command)
        case .goToLine: jetBrains ? .init("l", .command) : .init("g", .control)
        // CodeEdit owns Command-brackets for indentation and Control-Space for completion.
        case .back: .init("-", .control)
        case .forward: .init("-", [.control, .shift])
        case .format: jetBrains ? .init("l", [.command, .option]) : .init("f", [.shift, .option])
        case .fixes: .init("\r", .option)
        case .rename: jetBrains ? .init("\u{f709}", .shift) : .init("\u{f705}", [])
        case .completions: jetBrains ? .init(" ", [.control, .option]) : .init(" ", .option)
        case .goToFile: .init("o", [.shift, .command])
        case .findInFiles: .init("f", [.shift, .command])
        case .saveAll: .init("s", [.option, .command])
        }
    }
}

public struct EditorShortcut: Hashable, Codable, Sendable {
    public let key: String
    private let modifiers: UInt
    public var flags: NSEvent.ModifierFlags { .init(rawValue: modifiers) }

    public init(_ key: String, _ flags: NSEvent.ModifierFlags) {
        self.key = key
        modifiers = flags.intersection([.command, .shift, .option, .control]).rawValue
    }

    private static let latin = Array("asdfhgzxcv§bqweryt123465=97-80]ou[ip\rlj'k;\\,/nm.")

    public static func eventKey(_ event: NSEvent) -> Self {
        let value = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if event.keyCode == 36 { return Self("\r", event.modifierFlags) }
        if event.keyCode == 51 { return Self("\u{7f}", event.modifierFlags) }
        if event.modifierFlags.contains(.function) { return Self(value, event.modifierFlags) }
        // Use the physical Latin key on Cyrillic layouts, including punctuation.
        let key = event.characters(byApplyingModifiers: [])?.lowercased() ?? value
        let index = Int(event.keyCode)
        if index < latin.count, key.first?.isASCII == false {
            return Self(String(latin[index]), event.modifierFlags)
        }
        return Self(key, event.modifierFlags)
    }

    private var functionNumber: Int? {
        guard let scalar = key.unicodeScalars.first, (0xf704...0xf717).contains(scalar.value) else { return nil }
        return Int(scalar.value) - 0xf703
    }

    public var display: String {
        let symbols = ["\t": "⇥", "\u{f728}": "⌦", "\r": "↩", " ": "␣", "\u{7f}": "⌫", "\u{f700}": "↑", "\u{f701}": "↓",
                       "\u{f702}": "←", "\u{f703}": "→"]
        return (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "")
            + (flags.contains(.shift) ? "⇧" : "") + (flags.contains(.command) ? "⌘" : "")
            + (functionNumber.map { "F\($0)" } ?? symbols[key] ?? key.uppercased())
    }

    public var available: Bool {
        guard key.count == 1 else { return false }
        if let number = functionNumber {
            if flags.isEmpty { return ![5, 7, 8, 9, 10, 11].contains(number) }
            return !(number == 8 && flags == .shift || number == 5 && flags == [.command, .shift]
                     || number == 2 && flags == .command)
        }
        if key == "\t" { return flags == .control }
        if key == "\r" { return !flags.isEmpty }
        if flags == .option && ["\u{f700}", "\u{f701}", "\u{f728}"].contains(key) { return true }
        guard !flags.intersection([.command, .control]).isEmpty || flags == [.shift, .option]
                || (key == " " && flags == .option) else { return false }
        if flags == .command && "acvxswofnqzhm,/.[]k ".contains(key) { return false }
        if flags == [.command, .shift] && "znjd".contains(key) { return false }
        if flags == [.command, .option] && key == "h" { return false }
        if flags == [.command, .option, .shift] && key == "f" { return false }
        if flags == [.control, .option] && key.first?.isNumber == true { return false }
        if flags == .control && key == " " { return false }
        return key.first?.isASCII == true && key >= " " || ["\u{f700}", "\u{f701}", "\u{f702}", "\u{f703}", "\u{f728}"].contains(key)
    }
}

public struct EditorKeymap: RawRepresentable, Equatable, Sendable {
    public static let storageKey = "editor.keymap.v1"
    private struct Settings: Codable, Equatable, Sendable {
        var jetBrains = false
        var overrides: [String: EditorShortcut] = [:]
    }
    private var settings = Settings()
    public init() {}
    public init?(rawValue: String) {
        guard let decoded = try? JSONDecoder().decode(Settings.self, from: Data(rawValue.utf8)) else { return nil }
        settings = decoded
    }
    public var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: (try? encoder.encode(settings)) ?? Data(), as: UTF8.self)
    }
    public var jetBrains: Bool {
        get { settings.jetBrains }
        set { settings.jetBrains = newValue }
    }
    private var prefix: String { jetBrains ? "jb." : "studio." }
    public subscript(action: EditorAction) -> EditorShortcut? {
        if let custom = settings.overrides[prefix + action.rawValue] { return custom.key.isEmpty ? nil : custom }
        return action.standard(jetBrains: jetBrains)
    }
    public func action(for shortcut: EditorShortcut) -> EditorAction? {
        EditorAction.allCases.first { self[$0] == shortcut }
    }
    @discardableResult
    public mutating func assign(_ shortcut: EditorShortcut?, to action: EditorAction) -> Bool {
        if let shortcut {
            // These chords also serve other pages when the editor is not in front.
            if shortcut == EditorAction.goToFile.standard(jetBrains: false), action != .goToFile { return false }
            if shortcut == EditorAction.findInFiles.standard(jetBrains: false), action != .findInFiles { return false }
            guard shortcut.available else { return false }
            if let other = self.action(for: shortcut), other != action { return false }
        }
        settings.overrides[prefix + action.rawValue] = shortcut ?? EditorShortcut("", [])
        return true
    }
    public mutating func reset() {
        let current = prefix
        settings.overrides = settings.overrides.filter { !$0.key.hasPrefix(current) }
    }
}
