import Foundation

/// A user-started, bounded handoff sequence. No stage grants tool access or authorizes a merge.
public struct DeliveryCycle: Equatable, Codable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case develop, review, fix, report, confirmation, monitor, finished, stopped
    }
    public private(set) var phase: Phase = .develop
    public private(set) var fixes = 0
    public private(set) var link: TaskReviewLink?
    public let lead: String

    public init(lead: String) { self.lead = lead }

    public var agent: String? {
        switch phase {
        case .develop, .fix: "dev"
        case .review: "review"
        case .report: lead
        case .monitor: "devops"
        default: nil
        }
    }

    public var instructions: String {
        let target = link.map { "\nReview URL: " + $0.url.absoluteString } ?? ""
        let limit = "\nDo not merge, enable auto-merge, publish releases or deploy. If blocked, explain why and end with BLOCKED."
        switch phase {
        case .develop:
            return "Implement this task, run tests and open a PR or MR through the configured project tools. End with a separate line READY followed by a space and the HTTPS review URL." + limit
        case .review:
            return "Review the current diff and CI without making changes. Identify the head SHA and give actionable findings. End with exactly PASSED only if the review and required CI passed, FIX for actionable failures, or BLOCKED if uncertain." + target + limit
        case .fix:
            return "Address the last review and CI findings on the same branch, test and update the existing request. End with READY followed by a space and the same HTTPS review URL." + target + limit
        case .report:
            return "Verify the reviewed head, CI and unresolved discussions. Summarize the result for the user. End with CONFIRM only when ready for the user to decide." + target + limit
        case .monitor:
            return "Check the merged revision's release and deployment using read-only project tools. Report links, environments, status and any pending checks. Do not start a deployment or publish anything." + target
        default: return ""
        }
    }

    public mutating func complete(agent worker: String, prompt: String, answer: String, clean: Bool) {
        guard let agent, worker == agent, prompt == instructions || prompt.hasSuffix("\n\n" + instructions), clean,
              let last = answer.split(whereSeparator: \.isNewline).last?.trimmingCharacters(in: .whitespaces) else {
            phase = .stopped
            return
        }
        switch phase {
        case .develop, .fix:
            guard last.hasPrefix("READY "), let url = URL(string: String(last.dropFirst(6))),
                  let request = TaskReviewLink(url), link == nil || link == request else { phase = .stopped; return }
            link = request
            phase = .review
        case .review where last == "PASSED": phase = .report
        case .review where last == "FIX" && fixes < 2:
            fixes += 1
            phase = .fix
        case .report where last == "CONFIRM": phase = .confirmation
        case .monitor where last != "BLOCKED": phase = .finished
        default: phase = .stopped
        }
    }

    public mutating func merged(_ request: TaskReviewLink) {
        if phase == .confirmation && request == link { phase = .monitor }
    }
}
