import Foundation
import FuguePersistence
import Testing

private final class S3ListingFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "fixture.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        let prefix = value("prefix") ?? ""
        let token = value("continuation-token")
        let xml: String
        if prefix.hasSuffix("large") {
            let key = "Fugue/v2/large/" + String(repeating: "x", count: 980)
            let contents = String(repeating: "<Contents><Key>\(key)</Key></Contents>", count: 1_000)
            let next = (Int(token ?? "0") ?? 0) + 1
            xml = "<ListBucketResult>\(contents)<IsTruncated>true</IsTruncated><NextContinuationToken>\(next)</NextContinuationToken></ListBucketResult>"
        } else if prefix.hasSuffix("loop") {
            xml = "<ListBucketResult><IsTruncated>true</IsTruncated><NextContinuationToken>same</NextContinuationToken></ListBucketResult>"
        } else if prefix.hasSuffix("missing") {
            xml = "<ListBucketResult><IsTruncated>true</IsTruncated></ListBucketResult>"
        } else {
            let suffix = token == nil ? "first" : "second"
            let next = token == nil ? "<IsTruncated>true</IsTruncated><NextContinuationToken>next</NextContinuationToken>" : "<IsTruncated>false</IsTruncated>"
            xml = "<ListBucketResult><Contents><Key>Fugue/v2/normal/\(suffix)</Key></Contents>\(next)</ListBucketResult>"
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/xml"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(xml.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("S3 / R2 SigV4 Sync Transport Tests")
struct S3SyncTransportTests {
    @Test("AWS SigV4 signer matches official AWS S3 GET test vector bit-for-bit")
    func officialAWSSigV4Vector() throws {
        // Official AWS S3 SigV4 Example: GET Object
        // https://docs.aws.amazon.com/AmazonS3/latest/API/sig-v4-header-based-auth.html
        var request = URLRequest(url: URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!)
        request.httpMethod = "GET"
        request.setValue("bytes=0-9", forHTTPHeaderField: "Range")

        var comps = DateComponents()
        comps.year = 2013
        comps.month = 5
        comps.day = 24
        comps.hour = 0
        comps.minute = 0
        comps.second = 0
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        let date = try #require(Calendar(identifier: .gregorian).date(from: comps))

        try AWSV4Signer.sign(
            request: &request,
            payload: Data(),
            accessKeyID: "AKIAIOSFODNN7EXAMPLE",
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            region: "us-east-1",
            service: "s3",
            date: date
        )

        let auth = try #require(request.value(forHTTPHeaderField: "Authorization"))
        #expect(auth == "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")
    }

    @Test("S3SyncConfig validates endpoint, bucket name, and prefix traversal")
    func configValidation() throws {
        let validR2 = S3SyncConfig(
            endpointURL: "https://account123.r2.cloudflarestorage.com",
            region: "auto",
            bucket: "fugue-sync-bucket",
            prefix: "Fugue/v2"
        )
        _ = try validR2.validatedEndpointURL()
        #expect(try validR2.objectKey(for: "manifest.enc") == "Fugue/v2/manifest.enc")

        let insecure = S3SyncConfig(endpointURL: "http://s3.us-east-1.amazonaws.com", bucket: "my-bucket")
        #expect(throws: S3SyncError.insecurePublicHTTP) {
            _ = try insecure.validatedEndpointURL()
        }
        #expect(throws: S3SyncError.insecurePublicHTTP) {
            _ = try S3SyncConfig(endpointURL: "http://192.168.1.20:9000", bucket: "my-bucket").validatedEndpointURL()
        }
        _ = try S3SyncConfig(endpointURL: "http://127.0.0.1:9000", bucket: "my-bucket").validatedEndpointURL()

        let badBucket = S3SyncConfig(endpointURL: "https://s3.us-east-1.amazonaws.com", bucket: "Bad_Bucket!")
        #expect(throws: S3SyncError.invalidBucket) {
            _ = try badBucket.validatedEndpointURL()
        }

        let traversal = S3SyncConfig(endpointURL: "https://s3.us-east-1.amazonaws.com", bucket: "valid-bucket", prefix: "../escape")
        #expect(throws: S3SyncError.invalidPrefix) {
            _ = try traversal.validatedEndpointURL()
        }
    }

    @Test("ListObjectsV2 XML parser extracts keys cleanly")
    func parseListObjectsV2XML() {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
          <Name>fugue-sync</Name>
          <IsTruncated>true</IsTruncated>
          <NextContinuationToken>tok/abc+123==</NextContinuationToken>
          <Contents><Key>Fugue/v2/kdf.json</Key><Size>120</Size></Contents>
          <Contents><Key>Fugue/v2/blobs/abc123.enc</Key><Size>2048</Size></Contents>
        </ListBucketResult>
        """
        let page = S3SyncTransport.parseListObjectsV2Page(from: Data(xml.utf8))
        #expect(page.keys == ["Fugue/v2/kdf.json", "Fugue/v2/blobs/abc123.enc"])
        #expect(page.isTruncated == true)
        #expect(page.nextContinuationToken == "tok/abc+123==")
        #expect(S3SyncTransport.parseListObjectsV2Keys(from: Data(xml.utf8)) == page.keys)
    }

    @Test("bucketListURL encodes continuation-token for paginated listing")
    func bucketListURLContinuationToken() throws {
        let config = S3SyncConfig(
            endpointURL: "https://account123.r2.cloudflarestorage.com",
            region: "auto",
            bucket: "fugue-sync",
            prefix: "Fugue/v2"
        )
        let transport = try S3SyncTransport(config: config, accessKeyID: "AK", secretAccessKey: "SK")
        let url = try transport.bucketListURL(prefix: "blobs/", maxKeys: 1000, continuationToken: "page-2-token")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.contains(URLQueryItem(name: "continuation-token", value: "page-2-token")))
        #expect(items.contains(URLQueryItem(name: "list-type", value: "2")))
    }

    @Test("Strict ListObjectsV2 XML parser rejects malformed or truncated XML")
    func strictListObjectsV2ParserRejectsTruncatedXML() {
        let truncated = Data("<ListBucketResult><Contents><Key>Fugue/v2/kdf.json".utf8)
        #expect(throws: S3SyncError.invalidResponse) {
            _ = try S3SyncTransport.parseListObjectsV2PageStrict(from: truncated)
        }
    }

    @Test("S3 listings reject excessive keys and continuation tokens")
    func strictListingResourceBounds() {
        let excessiveKey = "<ListBucketResult><Contents><Key>" + String(repeating: "x", count: 1025) + "</Key></Contents></ListBucketResult>"
        let excessiveToken = "<ListBucketResult><NextContinuationToken>" + String(repeating: "x", count: 16_385) + "</NextContinuationToken></ListBucketResult>"
        let excessiveCount = "<ListBucketResult>" + String(repeating: "<Contents><Key>key</Key></Contents>", count: 1001) + "</ListBucketResult>"
        let excessiveDepth = String(repeating: "<group>", count: 33) + String(repeating: "</group>", count: 33)
        let declaredDocument = "<!DOCTYPE ListBucketResult><ListBucketResult/>"
        for xml in [excessiveKey, excessiveToken, excessiveCount, excessiveDepth, declaredDocument] {
            #expect(throws: S3SyncError.invalidResponse) {
                _ = try S3SyncTransport.parseListObjectsV2PageStrict(from: Data(xml.utf8))
            }
        }
    }

    @Test("S3 listing bounds aggregate pages and rejects broken pagination")
    func listingPaginationAndAggregateBudget() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [S3ListingFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let transport = try S3SyncTransport(config: S3SyncConfig(endpointURL: "https://fixture.invalid", bucket: "fixture-bucket"),
                                            accessKeyID: "fixture", secretAccessKey: "fixture", session: session)
        #expect(try await transport.listObjects(prefix: "normal/", maxKeys: 10) == ["normal/first", "normal/second"])
        #expect(try await transport.listObjects(prefix: "normal/", maxKeys: 1) == ["normal/first"])
        for prefix in ["loop/", "missing/"] {
            do { _ = try await transport.listObjects(prefix: prefix, maxKeys: 10); Issue.record("Broken pagination accepted") }
            catch { #expect(error as? S3SyncError == .invalidResponse) }
        }
        do { _ = try await transport.listObjects(prefix: "large/", maxKeys: 50_000); Issue.record("Aggregate budget was not enforced") }
        catch { #expect(error as? S3SyncError == .payloadTooLarge) }
    }
}
