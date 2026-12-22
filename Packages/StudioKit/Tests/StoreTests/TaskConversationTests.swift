import Foundation
import Store
import Testing

@Test func fullConversationIncludesHistoryAndStreamingTextOnce() {
    let task = ProjectTask(projectID: UUID(), title: "Задача", details: "Описание")
    func turn(_ time: Double, _ answer: String) -> TaskEntry {
        TaskEntry(taskID: task.id, kind: .turn(agentID: "dev", prompt: "Вопрос", answer: answer,
            steps: ["internal step"], error: nil), at: Date(timeIntervalSince1970: time))
    }
    let long = String(repeating: "Строка 📄\n", count: 3000)
    var history = (0..<15).map { turn(Double($0), "Ответ") }
    history.append(turn(17, long))
    let text = task.conversationText(entries: history, live: [turn(16, long), turn(18, "Ещё пишу")])
    #expect(text.hasPrefix("Задача\n\nОписание\n\nВопрос"))
    #expect(text.components(separatedBy: "Вопрос").count == 18)
    #expect(text.components(separatedBy: long).count == 2)
    #expect(text.hasSuffix("Вопрос\n\n@dev\nЕщё пишу"))
    #expect(!text.contains("internal step"))
}
