import AgentKit
import Foundation
import Testing

@Test func guidedMergeRequiresSuccessfulChecksOnReviewedCommit() throws {
    let sha = String(repeating: "a", count: 40)
    let github = #"{"headRefOid":"\#(sha)","state":"OPEN","mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"SUCCESS"}}}]}}"#
    let gitlab = #"{"sha":"\#(sha)","state":"opened","has_conflicts":false,"detailed_merge_status":"mergeable","pipeline":{"status":"success"},"approvals":{"approvals_left":0}}"#
    for (lab, text) in [(true, gitlab), (false, github)] {
        let data = try JSONValue(json: Data(text.utf8))
        #expect(ReviewReport.verified(data, gitLab: lab, sha: sha))
        #expect(!ReviewReport.verified(data, gitLab: lab, sha: String(repeating: "b", count: 40)))
        let failed = try JSONValue(json: Data(text.replacing(lab ? "success" : "SUCCESS", with: "failed").utf8))
        #expect(!ReviewReport.verified(failed, gitLab: lab, sha: sha))
    }
}

@Test func reviewThreadsFollowTheNewSideOfEachHunk() throws {
    let threads = try JSONValue(json: Data(#"{"threads":[{"path":"Foo","line":4,"comments":[{"body":"note","author":{"username":"dev"}}]}]}"#.utf8))
    for header in ["Foo", "diff --git a/Foo b/Foo\n--- a/Foo\n+++ b/Foo"] {
        let diff = header + "\n@@ -3,2 +3,2 @@\n context\n-old\n+new"
        let text = ReviewReport.annotatedDiff(diff, threads: threads)
        #expect(text.hasSuffix("+new\n    │ ○ @dev  note"))
    }
}

@Test func reviewRunsUseProviderIDsAndStatus() throws {
    let github = try JSONValue(json: Data(#"{"workflow_runs":[{"id":42,"status":"completed","conclusion":"failure"},{"id":44,"status":"queued"}]}"#.utf8))
    let runs = ReviewReport.runs(github)
    #expect(runs.map(\.id) == [42, 44])
    #expect(runs.first?.failed == true && runs.last?.active == true)
    let gitlab = try JSONValue(json: Data(#"{"id":23,"status":"running"}"#.utf8))
    #expect(ReviewReport.runs(gitlab).first?.active == true)
}
