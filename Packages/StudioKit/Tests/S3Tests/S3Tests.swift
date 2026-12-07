import Foundation
@testable import S3
import Testing

/// AWS's own examples of Signature Version 4 for S3 (the "Authenticating Requests" pages), with their key.
struct S3SignerTests {
    let signer = S3Signer(accessKey: "AKIAIOSFODNN7EXAMPLE", secretKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", region: "us-east-1")
    let date = Date(timeIntervalSince1970: 1_369_353_600) // 2013-05-24T00:00:00Z

    func signature(_ headers: [String: String]) -> String? {
        headers["Authorization"]?.components(separatedBy: "Signature=").last
    }

    @Test func getObjectIsSignedAsAWSShows() {
        let headers = signer.sign(method: "GET", host: "examplebucket.s3.amazonaws.com", path: "/test.txt", query: [:],
                                  headers: ["Range": "bytes=0-9"], payloadHash: S3Signer.emptyHash, date: date)
        #expect(signature(headers) == "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")
        #expect(headers["Authorization"]?.contains("SignedHeaders=host;range;x-amz-content-sha256;x-amz-date,") == true)
        #expect(headers["x-amz-date"] == "20130524T000000Z")
    }

    @Test func putObjectIsSignedAsAWSShows() {
        let body = "Welcome to Amazon S3."
        let hash = "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072"
        let headers = signer.sign(method: "PUT", host: "examplebucket.s3.amazonaws.com", path: "/" + S3Signer.encode("test$file.text", keepingSlash: true),
                                  query: [:], headers: ["Date": "Fri, 24 May 2013 00:00:00 GMT", "x-amz-storage-class": "REDUCED_REDUNDANCY"],
                                  payloadHash: hash, date: date)
        #expect(body.utf8.count == 21)
        #expect(signature(headers) == "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd")
    }

    @Test func aListingIsSignedAsAWSShows() {
        let headers = signer.sign(method: "GET", host: "examplebucket.s3.amazonaws.com", path: "/", query: ["max-keys": "2", "prefix": "J"],
                                  payloadHash: S3Signer.emptyHash, date: date)
        #expect(signature(headers) == "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7")
    }

    @Test func aPresignedLinkIsAsAWSShows() {
        let query = signer.presignedQuery(method: "GET", host: "examplebucket.s3.amazonaws.com", path: "/test.txt", expires: 86400, date: date)
        #expect(query["X-Amz-Signature"] == "aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404")
        #expect(query["X-Amz-Credential"] == "AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request")
    }

    @Test func keysAreEncodedOnce() {
        #expect(S3Signer.encode("a b/ä+c", keepingSlash: true) == "a%20b/%C3%A4%2Bc")
        #expect(S3Signer.encode("a/b") == "a%2Fb")
        #expect(S3Signer.canonicalQuery(["prefix": "x y", "delete": ""]) == "delete=&prefix=x%20y")
    }
}

struct S3ConnectionTests {
    @Test func aServersEnvironmentGivesTheConnection() throws {
        let found = try #require(S3Connection.from(environment: [
            "AWS_ACCESS_KEY_ID": "id", "AWS_SECRET_ACCESS_KEY": "secret", "AWS_REGION": "ru-central1",
            "AWS_ENDPOINT_URL_S3": "storage.yandexcloud.net", "READ_OPERATIONS_ONLY": "true",
        ]))
        #expect(found.connection.endpoint?.absoluteString == "https://storage.yandexcloud.net")
        #expect(found.connection.region == "ru-central1")
        #expect(found.connection.place == "storage.yandexcloud.net")
        #expect(found.readOnly)
        let aws = try #require(S3Connection.from(environment: ["AWS_ACCESS_KEY_ID": "id", "AWS_SECRET_ACCESS_KEY": "secret"]))
        #expect(aws.connection.endpoint == nil && aws.connection.place == "AWS us-east-1" && !aws.readOnly)
        // Only a profile: nothing, since ~/.aws isn't read.
        #expect(S3Connection.from(environment: ["AWS_API_MCP_PROFILE_NAME": "default"]) == nil)
    }

    @Test func aListingReadsInItsNamespace() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>b</Name><Prefix>docs/</Prefix>
        <IsTruncated>true</IsTruncated><NextContinuationToken>tok</NextContinuationToken>
        <Contents><Key>docs/a &amp; b.txt</Key><LastModified>2026-12-01T10:20:30.000Z</LastModified><Size>42</Size><StorageClass>STANDARD</StorageClass></Contents>
        <CommonPrefixes><Prefix>docs/img/</Prefix></CommonPrefixes></ListBucketResult>
        """
        let root = try S3XML.root(Data(xml.utf8))
        #expect(S3XML.text(root, "NextContinuationToken") == "tok")
        let item = try #require(S3XML.all(root, "Contents").first)
        #expect(S3XML.text(item, "Key") == "docs/a & b.txt")
        #expect(S3XML.date(S3XML.text(item, "LastModified")) == Date(timeIntervalSince1970: 1_796_120_430))
        #expect(S3XML.all(root, "CommonPrefixes").compactMap { S3XML.text($0, "Prefix") } == ["docs/img/"])
        #expect(S3Entry(key: "docs/img/", isFolder: true, size: 0, modified: nil, storageClass: "").name == "img")
        #expect(S3XML.httpDate("Fri, 24 May 2013 00:00:00 GMT") == Date(timeIntervalSince1970: 1_369_353_600))
    }

    /// `STUDIO_S3_LIVE=http://127.0.0.1:9000|key|secret`, a MinIO to write to: a bucket's whole round.
    @Test func anS3IsWorkedWith() async throws {
        guard let live = ProcessInfo.processInfo.environment["STUDIO_S3_LIVE"] else { return }
        let parts = live.split(separator: "|").map(String.init)
        let client = S3Client(S3Connection(accessKey: parts[1], secretKey: parts[2], endpoint: URL(string: parts[0])))
        let buckets = try await client.buckets()
        let bucket = try #require(buckets.first?.name)
        try await client.makeFolder(bucket: bucket, key: "studio-test/")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("studio s3 + test.txt")
        try Data("hello from AI Studio\n".utf8).write(to: file)
        try await client.upload(file, bucket: bucket, key: "studio-test/inner/studio s3 + test.txt")
        let listing = try await client.list(bucket: bucket, prefix: "studio-test/")
        #expect(listing.entries.map(\.name) == ["inner"])
        let inner = try await client.list(bucket: bucket, prefix: "studio-test/inner/")
        #expect(inner.entries.map(\.name) == ["studio s3 + test.txt"])
        let info = try await client.info(bucket: bucket, key: "studio-test/inner/studio s3 + test.txt")
        #expect(info.size == 21 && info.contentType == "text/plain")
        #expect(try await client.head(bucket: bucket, key: "studio-test/inner/studio s3 + test.txt", bytes: 5) == Data("hello".utf8))
        let link = try await client.link(bucket: bucket, key: "studio-test/inner/studio s3 + test.txt")
        let (data, _) = try await URLSession.shared.data(from: link)
        #expect(String(decoding: data, as: UTF8.self) == "hello from AI Studio\n", "\(link) \(String(decoding: data, as: UTF8.self))")
        let back = FileManager.default.temporaryDirectory.appendingPathComponent("studio-s3-back.txt")
        try await client.download(bucket: bucket, key: "studio-test/inner/studio s3 + test.txt", to: back)
        #expect(try Data(contentsOf: back) == Data("hello from AI Studio\n".utf8))
        let keys = try await client.keys(bucket: bucket, under: "studio-test/")
        #expect(Set(keys) == ["studio-test/", "studio-test/inner/studio s3 + test.txt"])
        try await client.delete(bucket: bucket, keys: keys)
        #expect(try await client.list(bucket: bucket, prefix: "studio-test/").entries.isEmpty)
    }
}
