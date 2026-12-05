import Foundation

/// A conflicted file as git leaves it — `<<<<<<<`, `|||||||` (with `merge.conflictStyle=diff3`), `=======`,
/// `>>>>>>>` — split into the text both sides agree on and the blocks where they don't, each settled on its own.
public struct ConflictText: Sendable, Equatable {
    public enum Segment: Sendable, Equatable {
        case common(String)
        case conflict(Block)
    }

    /// One conflicting block. `yours` and `theirs` are named as JetBrains IDEs name them; in a rebase the
    /// markers' first side is the branch rebased onto, so they come swapped.
    public struct Block: Sendable, Equatable {
        public let yours: String
        public let base: String?
        public let theirs: String

        public init(yours: String, base: String?, theirs: String) {
            self.yours = yours
            self.base = base
            self.theirs = theirs
        }
    }

    /// How a block is settled.
    public enum Choice: Sendable, Equatable, Hashable {
        case yours, theirs, yoursThenTheirs, theirsThenYours
        case custom(String)
    }

    public let segments: [Segment]

    public var blocks: [Block] {
        segments.compactMap { if case .conflict(let block) = $0 { block } else { nil } }
    }

    /// Nil when the text has no complete conflict in it.
    public init?(_ text: String, rebase: Bool = false) {
        var segments: [Segment] = []
        var common = ""
        var first = "", base: String?, second = ""
        enum Part { case none, first, base, second }
        var part = Part.none
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for (number, line) in lines.enumerated() {
            let content = line + (number == lines.count - 1 ? "" : "\n")
            switch part {
            case .none where line.hasPrefix("<<<<<<<"):
                if !common.isEmpty { segments.append(.common(common)); common = "" }
                part = .first; first = ""; base = nil; second = ""
            case .none:
                common += content
            case .first where line.hasPrefix("|||||||"):
                part = .base; base = ""
            case .first where line.hasPrefix("======="), .base where line.hasPrefix("======="):
                part = .second
            case .first:
                first += content
            case .base:
                base = (base ?? "") + content
            case .second where line.hasPrefix(">>>>>>>"):
                segments.append(.conflict(rebase ? Block(yours: second, base: base, theirs: first) : Block(yours: first, base: base, theirs: second)))
                part = .none
            case .second:
                second += content
            }
        }
        guard part == .none, segments.contains(where: { if case .conflict = $0 { true } else { false } }) else { return nil }
        if !common.isEmpty { segments.append(.common(common)) }
        self.segments = segments
    }

    /// The file with every block settled as chosen; a block without a choice keeps its markers.
    public func resolved(_ choices: [Int: Choice]) -> String {
        var text = ""
        var index = 0
        for segment in segments {
            switch segment {
            case .common(let common):
                text += common
            case .conflict(let block):
                switch choices[index] {
                case .yours: text += block.yours
                case .theirs: text += block.theirs
                case .yoursThenTheirs: text += block.yours + block.theirs
                case .theirsThenYours: text += block.theirs + block.yours
                case .custom(let custom): text += custom
                case nil: text += "<<<<<<< Yours\n" + block.yours + "=======\n" + block.theirs + ">>>>>>> Theirs\n"
                }
                index += 1
            }
        }
        return text
    }
}
