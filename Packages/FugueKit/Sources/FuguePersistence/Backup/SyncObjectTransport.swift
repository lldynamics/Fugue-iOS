import Foundation

public struct SyncObjectMetadata: Equatable, Sendable {
    public let exists: Bool
    public let etag: String?
    public let lastModified: Date?
    public let contentLength: Int64?

    public static let missing = SyncObjectMetadata(exists: false, etag: nil, lastModified: nil, contentLength: nil)

    public init(exists: Bool, etag: String?, lastModified: Date?, contentLength: Int64?) {
        self.exists = exists
        self.etag = etag
        self.lastModified = lastModified
        self.contentLength = contentLength
    }
}

public protocol SyncObjectTransport: Sendable {
    func headObject(relativePath: String) async throws -> SyncObjectMetadata
    func getObject(relativePath: String, maxBytes: Int) async throws -> (data: Data, metadata: SyncObjectMetadata)
    func putObject(
        relativePath: String,
        data: Data,
        contentType: String,
        ifMatch: String?,
        ifNoneMatch: String?
    ) async throws -> SyncObjectMetadata
    func listObjects(prefix: String, maxKeys: Int) async throws -> [String]
    func deleteObject(relativePath: String, ifMatch: String?) async throws
}
