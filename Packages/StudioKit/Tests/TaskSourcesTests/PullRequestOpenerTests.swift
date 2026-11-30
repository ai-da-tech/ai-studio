import Foundation
import Testing
@testable import TaskSources

struct PullRequestOpenerTests {
    @Test func opensOneAndTakesTheExistingOneOnA422() async throws {
        let calls = Calls()
        let transport: HTTPTransport = { request in
            let url = request.url!
            await calls.add("\(request.httpMethod ?? "GET") \(url.path)\(url.query.map { "?\($0)" } ?? "")")
            if request.httpMethod == "POST" {
                let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: String]
                if body["head"] == "taken" {
                    return (Data(#"{"message":"A pull request already exists"}"#.utf8), HTTPURLResponse(url: url, statusCode: 422, httpVersion: nil, headerFields: nil)!)
                }
                #expect(body == ["title": "Fix", "body": "Closes #12", "head": "ai/x", "base": "main"])
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer t0k")
                return (Data(#"{"number":7,"html_url":"https://github.com/acme/app/pull/7"}"#.utf8), HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)!)
            }
            return (Data(#"[{"number":5,"html_url":"https://github.com/acme/app/pull/5"}]"#.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let opener = GitHubPullRequestOpener(repository: "acme/app", token: "t0k", transport: transport)
        let opened = try await opener.open(title: "Fix", body: "Closes #12", head: "ai/x", base: "main")
        #expect(opened == .init(number: 7, url: URL(string: "https://github.com/acme/app/pull/7")!))
        let existing = try await opener.open(title: "Fix", body: "", head: "taken", base: "main")
        #expect(existing.number == 5)
        #expect(await calls.all.last == "GET /repos/acme/app/pulls?head=acme:taken&state=open")
    }
}

private actor Calls {
    private(set) var all: [String] = []
    func add(_ call: String) { all.append(call) }
}
