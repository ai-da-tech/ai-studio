import SwiftUI

extension EnvironmentValues {
    @Entry public var editorReadingMode: EditorAction?
}

public struct EditorLayout: Codable, Identifiable, Sendable {
    public let id: String
    public let files, right, chat, git, runs: Bool
    public let height: Double
    public let layout: String
    public init(id: String, files: Bool, right: Bool, chat: Bool, git: Bool, runs: Bool, height: Double, layout: String) {
        self.id = id
        self.files = files
        self.right = right
        self.chat = chat
        self.git = git
        self.runs = runs
        self.height = height
        self.layout = layout
    }
}
