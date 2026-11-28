import Foundation
import Store
import Testing

@Test func chatsKeepTheirTurnsAndTheLatestComesFirst() throws {
    let database = try StudioDatabase()
    let older = try database.chats.add(Chat(title: "Trip", createdAt: .now.addingTimeInterval(-600)))
    let newer = try database.chats.add(Chat(title: "Recipe", createdAt: .now.addingTimeInterval(-300)))
    try database.chats.append(ChatTurn(chatID: older.id, agentID: "default", prompt: "Where to?", answer: "Lisbon.", steps: ["web_search lisbon"]))
    try database.chats.append(ChatTurn(chatID: older.id, agentID: "dev", prompt: "And then?", answer: "", error: "No key"))
    let turns = try database.chats.turns(of: older.id)
    #expect(turns.map(\.prompt) == ["Where to?", "And then?"])
    #expect(turns[0].steps == ["web_search lisbon"] && turns[1].error == "No key")
    #expect(try database.chats.chat(older.id)!.updatedAt > newer.updatedAt)

    try database.chats.remove(older.id)
    #expect(try database.chats.turns(of: older.id).isEmpty)
    #expect(try database.chats.chat(newer.id)?.title == "Recipe")
}

@Test func aChatIsNamedAfterItsFirstQuestion() {
    #expect(Chat.title(from: "  How do I bake bread?\nWith rye.") == "How do I bake bread?")
    #expect(Chat.title(from: String(repeating: "word ", count: 30)).hasSuffix("…"))
}
