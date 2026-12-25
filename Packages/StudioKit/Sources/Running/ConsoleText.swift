import Foundation

public enum ConsoleText {
    public static func plain(_ text: String) -> String {
        guard text.contains("\u{1B}") || text.contains("\r") else { return text }
        var result = text.replacing(/\x1B\[[0-?]*[ -\/]*[@-~]/, with: "")
        result = result.replacing(/\x1B\][^\x07\x1B]*(\x07|\x1B\\)/, with: "")
        return result.replacingOccurrences(of: "\r", with: "\n")
    }
}
