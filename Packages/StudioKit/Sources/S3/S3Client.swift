import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// Where an S3 is and the key it's reached with: AWS, or any storage speaking S3 at its own endpoint (MinIO,
/// Yandex Object Storage, Ceph…).
public struct S3Connection: Sendable, Hashable {
    public var accessKey: String
    public var secretKey: String
    public var sessionToken: String?
    public var region: String
    /// Nil for AWS itself, whose endpoint follows the region.
    public var endpoint: URL?

    public init(accessKey: String, secretKey: String, sessionToken: String? = nil, region: String = "us-east-1", endpoint: URL? = nil) {
        self.accessKey = accessKey
        self.secretKey = secretKey
        self.sessionToken = sessionToken
        self.region = region
        self.endpoint = endpoint
    }

    /// The S3 an MCP server's environment reaches — AWS's variables, as its SDKs read them — and whether the
    /// server was kept to reading (`READ_OPERATIONS_ONLY=true`, the AWS API server's switch). A server with only a
    /// profile gives nothing: AI Studio doesn't read `~/.aws`.
    public static func from(environment env: [String: String]) -> (connection: S3Connection, readOnly: Bool)? {
        func value(_ name: String) -> String? {
            env[name].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let key = value("AWS_ACCESS_KEY_ID"), let secret = value("AWS_SECRET_ACCESS_KEY") else { return nil }
        let endpoint = (value("AWS_ENDPOINT_URL_S3") ?? value("AWS_ENDPOINT_URL")).flatMap { text in
            URL(string: text.contains("://") ? text : "https://" + text)
        }
        let connection = S3Connection(accessKey: key, secretKey: secret, sessionToken: value("AWS_SESSION_TOKEN"),
                                      region: value("AWS_REGION") ?? value("AWS_DEFAULT_REGION") ?? "us-east-1", endpoint: endpoint)
        return (connection, value("READ_OPERATIONS_ONLY")?.lowercased() == "true")
    }

    /// What the connection is called where its name isn't enough: the endpoint's host, or AWS and the region.
    public var place: String {
        endpoint.flatMap { $0.host() }.map { host in endpoint?.port.map { "\(host):\($0)" } ?? host } ?? "AWS \(region)"
    }
}

public struct S3Bucket: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let created: Date?
}

/// A key under the listed prefix: an object, or a "folder" — the common prefix of the keys below it.
public struct S3Entry: Identifiable, Hashable, Sendable {
    public var id: String { key }
    public let key: String
    public let isFolder: Bool
    public let size: Int64
    public let modified: Date?
    public let storageClass: String

    /// The last part of the key, without a folder's slash.
    public var name: String {
        let trimmed = isFolder ? String(key.dropLast()) : key
        return trimmed.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? trimmed
    }
}

public struct S3Listing: Sendable {
    public var entries: [S3Entry]
    /// Where the next page starts; nil once the last is read.
    public var next: String?
}

/// An object's headers: type, size, date, ETag and the user's metadata.
public struct S3ObjectInfo: Sendable, Hashable {
    public let contentType: String?
    public let size: Int64
    public let modified: Date?
    public let etag: String?
    public let storageClass: String?
    public let metadata: [String: String]
}

public struct S3Failure: LocalizedError, Sendable {
    public let code: String
    public let message: String
    public let status: Int
    /// Where the bucket really is, when S3 said so.
    let region: String?

    public var errorDescription: String? { message.isEmpty ? "\(code) (\(status))" : "\(message) (\(code))" }
}

/// One S3, talked to directly over HTTPS with the key's signature on every request.
public actor S3Client {
    public nonisolated let connection: S3Connection
    private let session: URLSession
    /// Buckets AWS said are in another region than the connection's.
    private var regions: [String: String] = [:]

    public init(_ connection: S3Connection, session: URLSession = .shared) {
        self.connection = connection
        self.session = session
    }

    // MARK: Reading

    public func buckets() async throws -> [S3Bucket] {
        let data = try await send("GET", bucket: nil).0
        let root = try S3XML.root(data)
        return S3XML.all(root, "Buckets", "Bucket").map { bucket in
            S3Bucket(name: S3XML.text(bucket, "Name") ?? "", created: S3XML.date(S3XML.text(bucket, "CreationDate")))
        }
    }

    /// One page — up to a thousand — of what's directly under `prefix`: its folders first, then its objects.
    public func list(bucket: String, prefix: String, after token: String? = nil, recursive: Bool = false) async throws -> S3Listing {
        var query = ["list-type": "2", "prefix": prefix, "max-keys": "1000"]
        if !recursive { query["delimiter"] = "/" }
        if let token { query["continuation-token"] = token }
        let root = try S3XML.root(try await send("GET", bucket: bucket, query: query).0)
        let folders = S3XML.all(root, "CommonPrefixes").compactMap { S3XML.text($0, "Prefix") }.map {
            S3Entry(key: $0, isFolder: true, size: 0, modified: nil, storageClass: "")
        }
        let objects = S3XML.all(root, "Contents").compactMap { item -> S3Entry? in
            guard let key = S3XML.text(item, "Key"), key != prefix else { return nil }
            return S3Entry(key: key, isFolder: false, size: Int64(S3XML.text(item, "Size") ?? "") ?? 0,
                           modified: S3XML.date(S3XML.text(item, "LastModified")), storageClass: S3XML.text(item, "StorageClass") ?? "")
        }
        let truncated = S3XML.text(root, "IsTruncated") == "true"
        return S3Listing(entries: folders + objects, next: truncated ? S3XML.text(root, "NextContinuationToken") : nil)
    }

    public func info(bucket: String, key: String) async throws -> S3ObjectInfo {
        let response = try await send("HEAD", bucket: bucket, key: key).1
        var metadata: [String: String] = [:]
        for (name, value) in response.allHeaderFields {
            guard let name = (name as? String)?.lowercased(), name.hasPrefix("x-amz-meta-") else { continue }
            metadata[String(name.dropFirst("x-amz-meta-".count))] = "\(value)"
        }
        return S3ObjectInfo(
            contentType: response.value(forHTTPHeaderField: "Content-Type"),
            size: Int64(response.value(forHTTPHeaderField: "Content-Length") ?? "") ?? 0,
            modified: response.value(forHTTPHeaderField: "Last-Modified").flatMap(S3XML.httpDate),
            etag: response.value(forHTTPHeaderField: "ETag"),
            storageClass: response.value(forHTTPHeaderField: "x-amz-storage-class"),
            metadata: metadata)
    }

    /// The object's first `bytes` bytes, to show it.
    public func head(bucket: String, key: String, bytes: Int) async throws -> Data {
        try await send("GET", bucket: bucket, key: key, headers: ["Range": "bytes=0-\(max(bytes, 1) - 1)"]).0
    }

    public func download(bucket: String, key: String, to destination: URL) async throws {
        let request = try await request("GET", bucket: bucket, key: key, query: [:], headers: [:], payloadHash: S3Signer.emptyHash)
        let (file, response) = try await session.download(for: request)
        try check(response, body: (try? Data(contentsOf: file)) ?? Data(), bucket: bucket)
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.moveItem(at: file, to: destination)
    }

    /// A link that downloads the object for `expires` seconds without the key.
    public func link(bucket: String, key: String, expires: Int = 3600) async throws -> URL {
        let target = address(bucket: bucket, key: key)
        let signer = signer(for: bucket)
        let query = signer.presignedQuery(method: "GET", host: target.hostHeader, path: target.path, expires: expires)
        return try url(target, query: query)
    }

    // MARK: Changing

    /// Uploads a file as one object (up to 5 GB, S3's limit for a single PUT).
    public func upload(_ file: URL, bucket: String, key: String) async throws {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= 5_000_000_000 else {
            throw S3Failure(code: "EntityTooLarge", message: String(localized: "Files over 5 GB aren't uploaded here yet."), status: 0, region: nil)
        }
        let type = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        var headers = ["Content-Type": type]
        headers["Content-Length"] = String(size)
        for attempt in 0..<2 {
            let request = try await request("PUT", bucket: bucket, key: key, query: [:], headers: headers, payloadHash: S3Signer.unsignedPayload)
            let (data, response) = try await session.upload(for: request, fromFile: file)
            do {
                try check(response, body: data, bucket: bucket)
                return
            } catch let failure as S3Failure where attempt == 0 && failure.region != nil {
                continue
            }
        }
    }

    /// A "folder": an empty object whose key ends with a slash, as the S3 console makes one.
    public func makeFolder(bucket: String, key: String) async throws {
        let key = key.hasSuffix("/") ? key : key + "/"
        _ = try await send("PUT", bucket: bucket, key: key, body: Data())
    }

    /// Deletes the objects, a thousand at a time; a folder's keys are found first with `keys(bucket:under:)`.
    public func delete(bucket: String, keys: [String]) async throws {
        for start in stride(from: 0, to: keys.count, by: 1000) {
            let batch = keys[start..<min(start + 1000, keys.count)]
            let body = Data(("<Delete><Quiet>true</Quiet>" + batch.map { "<Object><Key>\(S3XML.escape($0))</Key></Object>" }.joined() + "</Delete>").utf8)
            let md5 = Data(Insecure.MD5.hash(data: body)).base64EncodedString()
            let data = try await send("POST", bucket: bucket, query: ["delete": ""], headers: ["Content-MD5": md5, "Content-Type": "application/xml"], body: body).0
            if let root = try? S3XML.root(data), let error = S3XML.all(root, "Error").first {
                throw S3Failure(code: S3XML.text(error, "Code") ?? "", message: "\(S3XML.text(error, "Key") ?? ""): \(S3XML.text(error, "Message") ?? "")",
                                status: 200, region: nil)
            }
        }
    }

    /// Every key under a prefix, for deleting a folder; stops at `limit`.
    public func keys(bucket: String, under prefix: String, limit: Int = 100_000) async throws -> [String] {
        var keys: [String] = []
        var token: String?
        repeat {
            let page = try await list(bucket: bucket, prefix: prefix, after: token, recursive: true)
            keys += page.entries.map(\.key)
            token = page.next
        } while token != nil && keys.count < limit
        // The folder's own marker, which `list` leaves out.
        return [prefix] + keys
    }

    // MARK: Requests

    private struct Address {
        var scheme: String
        var host: String
        var port: Int?
        var path: String
        var hostHeader: String { port.map { "\(host):\($0)" } ?? host }
    }

    /// AWS: the bucket in the host where its name allows; any other endpoint: the bucket in the path.
    private func address(bucket: String?, key: String? = nil) -> Address {
        let keyPath = key.map { S3Signer.encode($0, keepingSlash: true) } ?? ""
        if let endpoint = connection.endpoint {
            var base = endpoint.path(percentEncoded: true)
            while base.hasSuffix("/") { base.removeLast() }
            let bucketPath = bucket.map { "/" + S3Signer.encode($0) + "/" + keyPath } ?? "/"
            let port = endpoint.port.flatMap { ($0 == 443 && endpoint.scheme == "https") || ($0 == 80 && endpoint.scheme == "http") ? nil : $0 }
            return Address(scheme: endpoint.scheme ?? "https", host: endpoint.host() ?? "", port: port, path: base + bucketPath)
        }
        let region = bucket.flatMap { regions[$0] } ?? connection.region
        let regional = "s3.\(region).amazonaws.com"
        guard let bucket else { return Address(scheme: "https", host: regional, path: "/") }
        if bucket.contains(".") {
            return Address(scheme: "https", host: regional, path: "/\(S3Signer.encode(bucket))/\(keyPath)")
        }
        return Address(scheme: "https", host: "\(bucket).\(regional)", path: "/" + keyPath)
    }

    private func signer(for bucket: String?) -> S3Signer {
        let region = connection.endpoint == nil ? (bucket.flatMap { regions[$0] } ?? connection.region) : connection.region
        return S3Signer(accessKey: connection.accessKey, secretKey: connection.secretKey, sessionToken: connection.sessionToken, region: region)
    }

    private func url(_ address: Address, query: [String: String]) throws -> URL {
        var components = URLComponents()
        components.scheme = address.scheme
        components.host = address.host
        components.port = address.port
        components.percentEncodedPath = address.path
        let encoded = S3Signer.canonicalQuery(query)
        if !encoded.isEmpty { components.percentEncodedQuery = encoded }
        guard let url = components.url else {
            throw S3Failure(code: "InvalidURL", message: String(localized: "The S3 endpoint isn't a valid address."), status: 0, region: nil)
        }
        return url
    }

    private func request(_ method: String, bucket: String?, key: String? = nil, query: [String: String], headers: [String: String],
                         payloadHash: String) async throws -> URLRequest {
        let target = address(bucket: bucket, key: key)
        var request = URLRequest(url: try url(target, query: query))
        request.httpMethod = method
        let signedHeaders = headers.filter { $0.key != "Content-Length" }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let signature = signer(for: bucket).sign(method: method, host: target.hostHeader, path: target.path, query: query,
                                                 headers: signedHeaders, payloadHash: payloadHash)
        for (name, value) in signature { request.setValue(value, forHTTPHeaderField: name) }
        request.timeoutInterval = 60
        return request
    }

    /// Sends a request; a bucket AWS keeps in another region is asked again there.
    private func send(_ method: String, bucket: String?, key: String? = nil, query: [String: String] = [:],
                      headers: [String: String] = [:], body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        for attempt in 0..<2 {
            let hash = body.map { S3Signer.hex(SHA256.hash(data: $0)) } ?? S3Signer.emptyHash
            var request = try await request(method, bucket: bucket, key: key, query: query, headers: headers, payloadHash: hash)
            request.httpBody = body
            let (data, response) = try await session.data(for: request)
            do {
                let http = try check(response, body: data, bucket: bucket)
                return (data, http)
            } catch let failure as S3Failure where attempt == 0 && failure.region != nil {
                continue
            }
        }
        throw S3Failure(code: "Redirect", message: String(localized: "S3 kept sending the request elsewhere."), status: 301, region: nil)
    }

    @discardableResult
    private func check(_ response: URLResponse, body: Data, bucket: String?) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else {
            throw S3Failure(code: "NoResponse", message: String(localized: "S3 didn't answer over HTTP."), status: 0, region: nil)
        }
        if (200..<300).contains(http.statusCode) { return http }
        let root = try? S3XML.root(body)
        let code = root.flatMap { S3XML.text($0, "Code") } ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
        let message = root.flatMap { S3XML.text($0, "Message") } ?? ""
        // AWS names the bucket's region; the request goes again there, once.
        var moved: String?
        if connection.endpoint == nil, let bucket, let region = http.value(forHTTPHeaderField: "x-amz-bucket-region") ?? root.flatMap({ S3XML.text($0, "Region") }),
           region != regions[bucket] ?? connection.region, [301, 307, 400].contains(http.statusCode) {
            regions[bucket] = region
            moved = region
        }
        throw S3Failure(code: code, message: message, status: http.statusCode, region: moved)
    }
}

/// S3's XML, read with Foundation's XMLDocument by local names (S3 answers in its own namespace).
enum S3XML {
    static func root(_ data: Data) throws -> XMLElement {
        guard let root = try XMLDocument(data: data).rootElement() else {
            throw S3Failure(code: "EmptyAnswer", message: String(localized: "S3 answered with nothing to read."), status: 0, region: nil)
        }
        return root
    }

    static func children(_ element: XMLElement, _ name: String) -> [XMLElement] {
        (element.children ?? []).compactMap { $0 as? XMLElement }.filter { ($0.localName ?? $0.name) == name }
    }

    /// The elements at a path of names below `element`.
    static func all(_ element: XMLElement, _ path: String...) -> [XMLElement] {
        path.reduce([element]) { found, name in found.flatMap { children($0, name) } }
    }

    static func text(_ element: XMLElement, _ name: String) -> String? {
        children(element, name).first?.stringValue
    }

    static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        return (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))) ?? (try? Date(text, strategy: .iso8601))
    }

    /// An HTTP date, as in Last-Modified.
    static func httpDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text)
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
