@testable import Calls
import Dictation
import Foundation
import Testing

@Suite struct CallAssistantTests {
    let lines = [
        CallAssistant.Line(speaker: .others, text: "Can you send the migration plan by Friday?"),
        CallAssistant.Line(speaker: .me, text: "Yes, I'll write it up tomorrow."),
    ]

    @Test func theTranscriptNamesBothSides() {
        #expect(CallAssistant.transcript(lines) == "THEM: Can you send the migration plan by Friday?\nME: Yes, I'll write it up tomorrow.")
        #expect(CallAssistant.transcript(lines, limit: 1) == "ME: Yes, I'll write it up tomorrow.")
    }

    @Test func aHintOnSelectedWordsAsksAboutThem() {
        let (system, user) = CallAssistant.hint(lines, quote: "migration plan", topic: "Planning the Postgres move", earlier: ["Say yes."])
        #expect(system.contains("selected part of the transcript"))
        #expect(system.hasSuffix("What the call is about, from the user: Planning the Postgres move"))
        #expect(user.contains("<selected>\nmigration plan\n</selected>"))
        #expect(user.contains("<earlier_hints>\nSay yes.\n</earlier_hints>"))
    }

    @Test func aHintByItselfMaySayNothing() {
        let (system, user) = CallAssistant.hint(lines)
        #expect(system.contains("reply with exactly: -"))
        #expect(!user.contains("<selected>"))
        #expect(!system.contains("What the call is about"))
        #expect(CallAssistant.cleaned(" - ") == nil)
        #expect(CallAssistant.cleaned("—") == nil)
        #expect(CallAssistant.cleaned("NONE.") == nil)
        #expect(CallAssistant.cleaned("**Yes** — by Friday.\n") == "**Yes** — by Friday.")
    }

    @Test func theSummaryAndTasksReadTheWholeCall() {
        let summary = CallAssistant.summary(lines, topic: "Postgres move")
        #expect(summary.user.hasPrefix("What the call was about: Postgres move"))
        #expect(summary.user.contains("THEM: Can you send"))
        let tasks = CallAssistant.tasks(lines, summary: "Plan by Friday.", project: "billing")
        #expect(tasks.system.contains("“billing”"))
        #expect(tasks.user.contains("<summary>\nPlan by Friday.\n</summary>"))
    }

    @Test func tasksAreReadFromTheAnswer() {
        let answer = """
        Here they are:
        ```json
        [{"title": " Send the migration plan ", "details": "By Friday, to the team.", "owner": "me"},
         {"title": "Review the plan", "owner": "Anna"},
         {"title": "  ", "details": "nothing"}]
        ```
        """
        let tasks = CallAssistant.tasks(from: answer)
        #expect(tasks.map(\.title) == ["Send the migration plan", "Review the plan"])
        #expect(tasks[0].isMine && !tasks[1].isMine)
        #expect(tasks[1].details.isEmpty)
        #expect(CallAssistant.tasks(from: "Nothing came of it.").isEmpty)
        #expect(CallAssistant.tasks(from: "[]").isEmpty)
        #expect(CallAssistant.tasks(from: "[{oops").isEmpty)
    }
}

@Suite struct CallSourceTests {
    let zoom = CallSource.app(bundleID: "us.zoom.xos", name: "Zoom")
    let safari = CallSource.app(bundleID: "com.apple.Safari", name: "Safari")

    @Test func aRunningMeetingAppIsTakenWhenNothingRunsThatWasChosen() {
        #expect(CallSession.pick(chosen: nil, running: [safari, zoom]) == zoom)
        #expect(CallSession.pick(chosen: .app(bundleID: "com.microsoft.teams2", name: "Teams"), running: [safari, zoom]) == zoom)
        #expect(CallSession.pick(chosen: nil, running: [safari]) == .wholeMac)
    }

    @Test func theChoiceStandsWhileItCanBeHeard() {
        #expect(CallSession.pick(chosen: safari, running: [safari, zoom]) == safari)
        #expect(CallSession.pick(chosen: .microphoneOnly, running: [zoom]) == .microphoneOnly)
        #expect(CallSession.pick(chosen: .wholeMac, running: [zoom]) == .wholeMac)
        #expect(!CallSource.microphoneOnly.hearsOthers && zoom.hearsOthers)
    }

    @Test func aCallAppIsFoundAmongThoseTakingTheMicrophone() {
        #expect(CallDetector.callApp(amongTakingInput: ["com.google.Chrome.helper", "us.zoom.xos"]) == "Zoom")
        #expect(CallDetector.callApp(amongTakingInput: ["com.google.Chrome.helper"]) == "Google Chrome")
        #expect(CallDetector.callApp(amongTakingInput: ["com.apple.dt.Xcode"]) == nil)
    }
}
