import Foundation
import Testing
@testable import Orchestration

@Suite("Messages added while an agent works")
struct AddedMessageTests {
    @Test func acknowledgementsKeepTheOriginalPositions() {
        var messages = [AddedMessage(text: "first"), AddedMessage(text: "second")]
        messages[0].afterSteps = 2
        messages[0].afterThoughts = 1
        messages[1].afterSteps = 2
        messages[1].afterThoughts = 3
        messages.markTaken([messages[1].id])
        messages.markTaken([messages[0].id])
        #expect(messages.map(\.shown) == ["first", "second"])
        #expect(messages.map(\.afterSteps) == [2, 2])
        #expect(messages.map(\.afterThoughts) == [1, 3])
        #expect(!messages.hasPending)
    }

    @Test func startsPending() {
        let message = AddedMessage(text: "and the old rows too")
        #expect(message.state == .pending)
        #expect([message].hasPending)
    }

    @Test func takenOnesAreMarkedByIdAndOthersStayPending() {
        var all = [AddedMessage(text: "one"), AddedMessage(text: "two"), AddedMessage(text: "three")]
        all.markTaken([all[0].id, all[2].id])
        #expect(all.map(\.state) == [.taken, .pending, .taken])
        #expect(all.hasPending)
        all.markTaken([all[1].id])
        #expect(!all.hasPending)
    }

    @Test func markingAnIdThatWasWithdrawnChangesNothing() {
        var all = [AddedMessage(text: "one")]
        all.markTaken([UUID()])
        #expect(all.map(\.state) == [.pending])
    }

    @Test func aDiscardedMessageLeavesOnceAndTheRestKeepOrder() {
        var all = [AddedMessage(text: "one"), AddedMessage(text: "two"), AddedMessage(text: "three")]
        let two = all[1].id
        let first = all.discard(two)
        let second = all.discard(two)
        #expect(first)
        #expect(!second)
        #expect(all.map(\.text) == ["one", "three"])
    }

    @Test func sameTextSentTwiceStaysTwoMessages() {
        var all = [AddedMessage(text: "again"), AddedMessage(text: "again")]
        all.discard(all[1].id)
        #expect(all.count == 1)
        #expect(all[0].text == "again")
    }

    @Test func aMessageOfOnlyFilesShowsTheirNames() {
        #expect(AddedMessage(text: "", fileNames: ["a.png", "b.pdf"]).shown == "a.png, b.pdf")
        #expect(AddedMessage(text: "look", fileNames: ["a.png"]).shown == "look")
    }
}

@Test func whatTheAgentTookIsKeptWithTheQuestion() {
    var added = [AddedMessage(text: "also the tests"), AddedMessage(text: "", fileNames: ["log.txt"]), AddedMessage(text: "never read")]
    added.markTaken([added[0].id, added[1].id])
    #expect(added.kept(with: "Fix it") == "Fix it\n\n+ also the tests\n\n+ log.txt")
    #expect([AddedMessage]().kept(with: "Fix it") == "Fix it")
    // An unprompted turn has no question of its own.
    #expect(added.kept(with: "") == "+ also the tests\n\n+ log.txt")
}
