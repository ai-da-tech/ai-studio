import Foundation
import Testing
@testable import TaskSources

@Suite struct TrackerUploadTests {
    @Test func uploadKeepsBytesAndReference() async throws {
        let bytes = Data([0, 255, 13, 10])
        let writer = JiraRESTWriter(site: URL(string: "https://example.test")!, email: "u", token: "t", transport: { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/rest/api/3/issue/EX-42/attachments")
            #expect(request.value(forHTTPHeaderField: "X-Atlassian-Token") == "no-check")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic dTp0")
            let type = try #require(request.value(forHTTPHeaderField: "Content-Type"))
            #expect(type.hasPrefix("multipart/form-data; boundary="))
            let boundary = String(type.split(separator: "=").last!)
            let data = try #require(request.httpBody)
            #expect(data.range(of: Data("filename=\"пример.txt\"".utf8)) != nil)
            #expect(data.suffix(bytes.count + boundary.utf8.count + 8) == bytes + Data("\r\n--\(boundary)--\r\n".utf8))
            return (Data(#"[{"id":"123","filename":"пример.txt","size":4}]"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let file = try TrackerUpload(name: "пример.txt", data: bytes)
        let direct: any ItemWriter = writer
        let connected: any ItemWriter = JiraMCPWriter(call: { _, _ in throw CocoaError(.featureUnsupported) }, uploader: writer)
        for source in [direct, connected] {
            let uploads = try #require(source.uploader)
            try await uploads.upload(file, to: "EX-42")
        }
        await #expect(throws: CocoaError.self) { try await writer.upload(file, to: "../other") }
    }

    @Test(arguments: [
        "[]", "{}", "", #"[{"filename":"a.txt","size":1}]"#,
        #"[{"id":"1","filename":"other.txt","size":1}]"#,
        #"[{"id":"1","filename":"a.txt","size":0}]"#
    ])
    func unconfirmedUpload(_ reply: String) async throws {
        let writer = JiraRESTWriter(site: URL(string: "https://example.test")!, email: "u", token: "t") { request in
            (Data(reply.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let file = try TrackerUpload(name: "a.txt", data: Data([1]))
        await #expect(throws: TaskSourceError.self) { try await writer.upload(file, to: "EX-42") }
    }

    @Test func invalidUploads() {
        for name in ["", "../x", "a\r\nb", "a\"b"] {
            #expect(throws: CocoaError.self) { try TrackerUpload(name: name, data: Data()) }
        }
        #expect(throws: CocoaError.self) { try TrackerUpload(name: "large", data: Data(count: TrackerUpload.limit + 1)) }
    }
}
