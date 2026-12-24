@testable import CodeEditing
import Foundation
import Testing

struct EditorProposalTests {
    @Test func independentChanges() {
        let original = "a\r\nb\r\nc\r\nd"
        let proposal = EditorProposal(original: original, proposed: "A\nb\nc\nD")
        #expect(proposal.blocks.count == 2)
        #expect(proposal.applying([]) == original)
        #expect(proposal.applying([1]) == "a\r\nb\r\nc\r\nD")
        #expect(proposal.applying([0, 1]) == "A\r\nb\r\nc\r\nD")
    }

    @Test func largeFile() {
        let middle = (0..<2000).map(String.init).joined(separator: "\n")
        let proposal = EditorProposal(original: "old\n" + middle, proposed: middle + "\nnew")
        #expect(proposal.blocks.count == 2)
        #expect(proposal.applying([0]) == middle)
        #expect(proposal.applying([1]) == "old\n" + middle + "\nnew")
    }

    @Test func roundTrips() {
        let cases = ["", "\n", "a", "foo\n\nfoo", "a\nb\nc", "a\nc", "b\na", "😄\n一\n", "a\nb\nb\na"]
        for before in cases {
            for after in cases {
                let result = EditorProposal(original: before, proposed: after)
                #expect(result.applying(Set(result.blocks.map(\.id))) == after)
                #expect(result.applying([]) == before)
                for block in result.blocks {
                    let edit = result.edit(for: block)
                    #expect((before as NSString).replacingCharacters(in: edit.range, with: edit.text) == result.applying([block.id]))
                }
            }
        }
    }

    @Test func functionScope() {
        let text: NSString = "class Example {\n  func f() {\n    run()\n  }\n}"
        let range = EditorProposal.scope(text, line: 2)
        #expect(text.substring(with: range) == "  func f() {\n    run()\n  }\n")
    }
}
