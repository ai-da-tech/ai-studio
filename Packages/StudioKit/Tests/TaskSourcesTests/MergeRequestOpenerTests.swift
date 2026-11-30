import Foundation
import Synchronization
import Testing
@testable import TaskSources

struct MergeRequestOpenerTests {
    @Test func opensOneOnASelfHostedServerAndTakesTheOpenOneOnA409() async throws {
        let urls = Mutex<[String]>([])
        let transport: HTTPTransport = { request in
            let url = request.url!
            urls.withLock { $0.append("\(request.httpMethod ?? "GET") \(url.absoluteString)") }
            #expect(request.value(forHTTPHeaderField: "PRIVATE-TOKEN") == "glpat")
            if request.httpMethod == "POST" {
                let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                if body["source_branch"] as? String == "taken" {
                    return (Data(#"{"message":["Another open merge request already exists"]}"#.utf8), HTTPURLResponse(url: url, statusCode: 409, httpVersion: nil, headerFields: nil)!)
                }
                #expect(body["target_branch"] as? String == "develop" && body["title"] as? String == "Fix")
                return (Data(#"{"iid":12,"web_url":"https://gitlab.acme.com/base/app/-/merge_requests/12"}"#.utf8), HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)!)
            }
            return (Data(#"[{"iid":9,"web_url":"https://gitlab.acme.com/base/app/-/merge_requests/9"}]"#.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let opener = GitLabMergeRequestOpener(server: URL(string: "https://gitlab.acme.com")!, project: "base/lime/app", token: "glpat", transport: transport)
        let opened = try await opener.open(title: "Fix", description: "", source: "ai/x", target: "develop")
        #expect(opened.number == 12)
        #expect(urls.withLock { $0.first } == "POST https://gitlab.acme.com/api/v4/projects/base%2Flime%2Fapp/merge_requests")
        #expect(try await opener.open(title: "Fix", description: "", source: "taken", target: "develop").number == 9)
    }
}
