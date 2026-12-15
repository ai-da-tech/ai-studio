import Foundation

/// Context windows set by hand, per model id: for providers that don't say how long a model's window is, and to
/// correct one that does. Set once for a model id, used wherever that model runs — the conversation is summed up
/// and cut to fit it.
public struct ModelWindows: Sendable {
    /// The user defaults key: a dictionary of model id → tokens.
    public static let key = "modelWindows"
    /// Smaller than this is no model's window: taken as a mistake and not kept.
    public static let smallest = 1_000

    private let suite: String?

    /// `suite`: a user defaults suite of its own, for tests; nil for the app's.
    public init(suite: String? = nil) {
        self.suite = suite
    }

    private var defaults: UserDefaults { suite.flatMap(UserDefaults.init(suiteName:)) ?? .standard }

    /// Every window set, by model id.
    public var all: [String: Int] {
        (defaults.dictionary(forKey: Self.key) as? [String: Int]) ?? [:]
    }

    /// The window set for the model id; one set for the same id in other letters' case does too.
    public func window(for model: String) -> Int? {
        let id = Self.normalized(model)
        guard !id.isEmpty else { return nil }
        let all = all
        if let tokens = all[id] { return tokens }
        return all.first { $0.key.lowercased() == id.lowercased() }?.value
    }

    /// Sets the model's window; nil, or less than `smallest`, takes it away.
    public func set(_ tokens: Int?, for model: String) {
        let id = Self.normalized(model)
        guard !id.isEmpty else { return }
        var all = all
        all = all.filter { $0.key.lowercased() != id.lowercased() }
        if let tokens, tokens >= Self.smallest { all[id] = tokens }
        defaults.set(all, forKey: Self.key)
    }

    /// The id as kept: without spaces around it.
    public static func normalized(_ model: String) -> String {
        model.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Where a window came from.
    public enum Source: String, Sendable, Equatable {
        case manual, reported, guessed, unknown
    }

    /// The window a model runs with: the one set by hand, else the provider's, else AI Studio's guess.
    public static func resolve(manual: Int?, reported: Int?, guess: Int? = nil) -> (tokens: Int?, source: Source) {
        if let manual, manual >= smallest { return (manual, .manual) }
        if let reported, reported > 0 { return (reported, .reported) }
        if let guess, guess > 0 { return (guess, .guessed) }
        return (nil, .unknown)
    }

    /// Tokens as people type them: `128000`, `128 000`, `128,000`, `128K`, `1M`, `1.5m`; nil for anything else.
    public static func parse(_ text: String) -> Int? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\u{00A0}", with: "")
            .replacingOccurrences(of: "_", with: "")
        guard !text.isEmpty else { return nil }
        var scale = 1.0
        if text.hasSuffix("k") { scale = 1_000; text.removeLast() } else if text.hasSuffix("m") { scale = 1_000_000; text.removeLast() }
        if scale == 1 {
            text = text.replacingOccurrences(of: ",", with: "")
            return Int(text).flatMap { $0 > 0 ? $0 : nil }
        }
        guard let number = Double(text.replacingOccurrences(of: ",", with: ".")), number > 0 else { return nil }
        return Int((number * scale).rounded())
    }
}
