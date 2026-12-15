import AppKit
import AgentKit
import Environments
import Foundation
import Synchronization
import Testing
@testable import Browsing

@Suite struct BrowserProxyTests {
    @Test func connectNamesWhereTheTunnelGoes() throws {
        let request = try #require(BrowserProxy.request(Data("CONNECT example.com:8443 HTTP/1.1\r\nHost: example.com:8443\r\n\r\n".utf8)))
        #expect(request.host == "example.com")
        #expect(request.port == 8443)
        #expect(request.isConnect)
        let v6 = try #require(BrowserProxy.request(Data("CONNECT [::1]:3000 HTTP/1.1\r\n\r\n".utf8)))
        #expect(v6.host == "::1" && v6.port == 3000)
    }

    @Test func aPlainRequestGoesOnWithItsPathAlone() throws {
        let head = "GET http://localhost:5173/login?next=%2F HTTP/1.1\r\nHost: localhost:5173\r\n\r\n"
        let request = try #require(BrowserProxy.request(Data(head.utf8)))
        #expect(request.host == "localhost" && request.port == 5173 && !request.isConnect)
        #expect(String(decoding: request.forwardedHead, as: UTF8.self) == "GET /login?next=%2F HTTP/1.1\r\nHost: localhost:5173\r\n\r\n")
        #expect(BrowserProxy.request(Data("GET /relative HTTP/1.1\r\n\r\n".utf8)) == nil)
        #expect(BrowserProxy.request(Data("nonsense\r\n\r\n".utf8)) == nil)
    }

    /// A page's request reaches the server the project's host opens, and its answer comes back.
    @Test func requestsGoThroughTheHostsChannel() async throws {
        let opened = Mutex<[String]>([])
        let proxy = BrowserProxy { host, port in
            opened.withLock { $0.append("\(host):\(port)") }
            return FakeServer()
        }
        let port = try await proxy.start()
        defer { proxy.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable: true, kCFNetworkProxiesHTTPProxy: "127.0.0.1", kCFNetworkProxiesHTTPPort: Int(port)
        ]
        let session = URLSession(configuration: configuration)
        let (data, response) = try await session.data(from: URL(string: "http://localhost:3000/health")!)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self) == "GET /health")
        #expect(opened.withLock { $0 } == ["localhost:3000"])
    }
}

/// A server that answers each request with its request line.
private final class FakeServer: ByteChannel, @unchecked Sendable {
    let incoming: AsyncStream<Data>
    let diagnostics = AsyncStream<String> { $0.finish() }
    private let continuation: AsyncStream<Data>.Continuation
    private let buffer = Mutex(Data())

    init() {
        (incoming, continuation) = AsyncStream.makeStream()
    }

    func send(_ data: Data) throws {
        let head: String? = buffer.withLock { buffer in
            buffer.append(data)
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
            let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
            buffer.removeSubrange(..<end.upperBound)
            return head
        }
        guard let line = head?.components(separatedBy: "\r\n").first else { return }
        let body = line.replacingOccurrences(of: " HTTP/1.1", with: "")
        continuation.yield(Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nContent-Type: text/plain\r\n\r\n\(body)".utf8))
    }

    func close() { continuation.finish() }
}

@Suite struct BrowserAddressTests {
    @Test func theProjectsOwnServersAreLocal() {
        for address in ["http://localhost:3000", "http://127.0.0.1:8080/x", "http://[::1]:5000", "http://app.localhost", "http://mac.local", "about:blank"] {
            #expect(BrowserLocation.isLocal(URL(string: address)), "\(address)")
        }
        for address in ["https://example.com", "http://10.0.0.5", "https://localhost.example.com"] {
            #expect(!BrowserLocation.isLocal(URL(string: address)), "\(address)")
        }
    }

    @Test func filesAreToldFromSites() {
        #expect(BrowserPage.filePath("Retail-WMS/Stock Operations/Retail-WMS-L126.html") == "Retail-WMS/Stock Operations/Retail-WMS-L126.html")
        #expect(BrowserPage.filePath("/work/app/index.html") == "/work/app/index.html")
        #expect(BrowserPage.filePath("file:///work/app/My%20Page.html") == "/work/app/My Page.html")
        #expect(BrowserPage.filePath("./docs/index.htm") == "./docs/index.htm")
        #expect(BrowserPage.filePath("index.html") == "index.html")
        #expect(BrowserPage.filePath("example.com/page.html") == nil)
        #expect(BrowserPage.filePath("localhost:8080/index.html") == nil)
        #expect(BrowserPage.filePath("localhost:5173/login") == nil)
        #expect(BrowserPage.filePath("https://example.com/a.html") == nil)
    }

    @Test func addressesWithoutASchemeGetOne() {
        #expect(BrowserPage.url("localhost:5173/login")?.absoluteString == "http://localhost:5173/login")
        #expect(BrowserPage.url("example.com")?.absoluteString == "https://example.com")
        #expect(BrowserPage.url("https://example.com/a")?.absoluteString == "https://example.com/a")
        #expect(BrowserPage.url("  ") == nil)
    }

    @Test func textGoesIntoScriptsAsAString() {
        #expect(PageScripts.jsString("it's \"quoted\"\n</script>") == #""it's \"quoted\"\n<\/script>""#)
    }

    @Test func actingOnSomeoneElsesSiteIsExternal() async {
        let page = await BrowserPage(name: "Test", host: nil)
        let open = BrowserTools.tools(page).first { $0.spec.name == "browser_open" }!
        // The project's own pages are every agent's, those that only read included.
        #expect(open.spec.risk == .read)
        #expect(open.spec(for: .object(["url": .string("localhost:3000")])).risk == .read)
        #expect(open.spec(for: .object(["url": .string("Stock Operations/Retail-WMS-L126.html")])).risk == .read)
        #expect(open.spec(for: .object(["url": .string("https://example.com")])).risk == .external)
        let click = BrowserTools.tools(page).first { $0.spec.name == "browser_click" }!
        #expect(click.spec.risk == .read)
        #expect(click.spec(for: .object(["ref": .number(1)])).risk == .read)
        let snapshot = BrowserTools.tools(page).first { $0.spec.name == "browser_snapshot" }!
        #expect(snapshot.spec.risk == .read)
    }
}

/// A Retina page's picture comes down to `screenshotWidth`, its proportions kept; a narrow one stays as it is.
@Test @MainActor func screenshotsAreNarrowedToWhatAgentsRead() throws {
    func picture(_ width: Int, _ height: Int) -> NSImage {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let image = NSImage(size: NSSize(width: width / 2, height: height / 2))
        image.addRepresentation(rep)
        return image
    }
    func size(_ image: NSImage) -> (Int, Int)? {
        BrowserPage.jpeg(image, width: BrowserPage.screenshotWidth).flatMap(NSBitmapImageRep.init(data:)).map { ($0.pixelsWide, $0.pixelsHigh) }
    }
    #expect(size(picture(2420, 1512)).map { $0 == (1280, 800) } == true)
    #expect(size(picture(800, 600)).map { $0 == (800, 600) } == true)
}
