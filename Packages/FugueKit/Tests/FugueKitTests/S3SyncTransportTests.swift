import Foundation
import FuguePersistence
import Testing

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
}
