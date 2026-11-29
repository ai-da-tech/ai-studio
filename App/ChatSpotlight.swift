import CoreSpotlight
import Foundation
import Store
import UniformTypeIdentifiers

/// Chats in Spotlight: each found by its title and what was said in it, opened in AI Studio when chosen.
enum ChatSpotlight {
    static let domain = "tech.ai-da.studio.chats"
    private static let prefix = "chat:"

    /// The demo's chats stay out of the real Spotlight.
    private static var isOn: Bool {
        #if DEBUG
        !UserDefaults.standard.bool(forKey: "StudioDemo")
        #else
        true
        #endif
    }

    static func index(_ chat: Chat, turns: [ChatTurn]) {
        guard isOn else { return }
        let attributes = CSSearchableItemAttributeSet(contentType: .text)
        attributes.title = chat.title
        attributes.contentDescription = turns.last.map { String(($0.answer.isEmpty ? $0.prompt : $0.answer).prefix(300)) }
        attributes.textContent = String(turns.map { $0.prompt + "\n" + $0.answer }.joined(separator: "\n\n").prefix(20_000))
        attributes.contentModificationDate = chat.updatedAt
        let item = CSSearchableItem(uniqueIdentifier: prefix + chat.id.uuidString, domainIdentifier: domain, attributeSet: attributes)
        CSSearchableIndex.default().indexSearchableItems([item])
    }

    static func remove(_ id: Chat.ID) {
        guard isOn else { return }
        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: [prefix + id.uuidString])
    }

    /// The chat a Spotlight result names.
    static func chatID(from activity: NSUserActivity) -> Chat.ID? {
        guard let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String, identifier.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(identifier.dropFirst(prefix.count)))
    }
}
