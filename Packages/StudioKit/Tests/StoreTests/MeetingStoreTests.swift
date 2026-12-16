import Foundation
import Store
import Testing

@Test func meetingsKeepTheirLinesAndEndWhenLeftOpen() throws {
    let database = try StudioDatabase()
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let meeting = try database.meetings.add(Meeting(title: "Stand-up", startedAt: start, locale: "ru_RU"))
    try database.meetings.append(MeetingLine(meetingID: meeting.id, speaker: "others", text: "Релиз готов.", start: 4, end: 6))
    try database.meetings.append(MeetingLine(meetingID: meeting.id, speaker: "me", text: "Проверю до пятницы.", start: 65, end: 68))
    let lines = try database.meetings.lines(of: meeting.id)
    #expect(Meeting.transcript(lines) == "[00:04] Others: Релиз готов.\n[01:05] Me: Проверю до пятницы.")
    #expect(try database.meetings.closeUnfinished() == 1)
    try database.meetings.remove(meeting.id)
    #expect(try database.meetings.lines(of: meeting.id).isEmpty)
}

@Test func callsKeepTheirTopicAndHints() throws {
    let database = try StudioDatabase()
    var meeting = try database.meetings.add(Meeting(title: "Interview", locale: "en_US", topic: "An iOS role"))
    #expect(meeting.hints.isEmpty)
    meeting.hints = [MeetingHint(text: "**Yes**, five years of Swift.", quote: "How long Swift?")]
    try database.meetings.update(meeting)
    let read = try #require(try database.meetings.meeting(meeting.id))
    #expect(read.topic == "An iOS role")
    #expect(read.hints.map(\.quote) == ["How long Swift?"])
    #expect(read.hints.first?.text == "**Yes**, five years of Swift.")
}
