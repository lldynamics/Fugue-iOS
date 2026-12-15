import Foundation
import FugueCore

public enum WebDAVRevisionKind: String, CaseIterable, Codable, Sendable {
    case hot, cold

    public func digest(in manifest: FugueV2Manifest) -> String? {
        switch self {
        case .hot: manifest.hotRevisionDigest
        case .cold: manifest.coldRevisionDigest
        }
    }

    public func fileName(digest: String) -> String { "\(rawValue)-\(digest).enc" }
}

public struct WebDAVRevisionRetention: Codable, Sendable {
    public static let minimumRetirementAge: TimeInterval = 30 * 86_400
    private static let minimumRetiredPerKind = 2
    private static let maximumTrackedRevisions = 8_192
    private static let maximumChecksPerPush = 4

    public struct Revision: Codable, Equatable, Sendable {
        public let kind: WebDAVRevisionKind
        public let digest: String
        public let identity: UUID
        public let etag: String?
        public init(kind: WebDAVRevisionKind, digest: String, identity: UUID, etag: String?) {
            self.kind = kind; self.digest = digest; self.identity = identity; self.etag = etag
        }

        public var fileName: String { kind.fileName(digest: digest) }

        fileprivate var isValid: Bool {
            CASBlobStore.isValidDigest(digest) && (etag == nil || WebDAVSyncService.isStrongETag(etag))
        }
    }

    public struct Retired: Codable, Equatable, Sendable {
        public let revision: Revision
        public var observedInactiveAt: Date? = nil
        public init(revision: Revision, observedInactiveAt: Date? = nil) {
            self.revision = revision; self.observedInactiveAt = observedInactiveAt
        }
    }

    public let scope: String
    public var active: [Revision]
    public var retired: [Retired]
    // Digest -> strong ETag observed on the same verified GET, scoped to this account and directory.
    public var verifiedBlobTags: [String: String]? = nil

    public init(scope: String, active: [Revision], retired: [Retired], verifiedBlobTags: [String: String]? = nil) {
        self.scope = scope; self.active = active; self.retired = retired; self.verifiedBlobTags = verifiedBlobTags
    }

    public func isValid(for manifest: FugueV2Manifest) -> Bool {
        guard manifest.usesRevisionPaths == true, CASBlobStore.isValidDigest(scope), active.count <= WebDAVRevisionKind.allCases.count,
              retired.count <= Self.maximumTrackedRevisions else { return false }
        return Set(active.map(\.kind)).count == active.count && active.allSatisfy {
            $0.isValid && $0.kind.digest(in: manifest) == $0.digest
        } && Set(retired.map(\.revision.fileName)).count == retired.count && retired.allSatisfy {
            $0.revision.isValid && $0.revision.etag != nil && $0.revision.kind.digest(in: manifest) != $0.revision.digest
        }
    }

    // A newly displaced reference gets no timestamp until a later GET observes its retirement.
    // The server clock, rather than the uploading device's clock, starts the grace period.
    public func observingRetirements(on serverDate: Date?) -> Self {
        guard let serverDate else { return self }
        var observed = self
        for index in observed.retired.indices where observed.retired[index].observedInactiveAt == nil {
            observed.retired[index].observedInactiveAt = serverDate
        }
        return observed
    }

    public func advancing(to manifest: FugueV2Manifest, active current: [Revision], canRetirePrevious: Bool) -> Self {
        var retained = retired.filter { $0.revision.kind.digest(in: manifest) != $0.revision.digest }
        if canRetirePrevious {
            for revision in active where revision.etag != nil && revision.kind.digest(in: manifest) != revision.digest {
                guard retained.count < Self.maximumTrackedRevisions else { break }
                retained.append(Retired(revision: revision))
            }
        }
        return Self(scope: scope, active: current, retired: retained)
    }

    public func candidates(on serverDate: Date?) -> [Retired] {
        guard let serverDate else { return [] }
        let protected = Set(WebDAVRevisionKind.allCases.flatMap { kind in
            retired.lazy.filter { $0.revision.kind == kind }.suffix(Self.minimumRetiredPerKind).map(\.revision.fileName)
        })
        return Array(retired.lazy.filter {
            guard let observed = $0.observedInactiveAt else { return false }
            return !protected.contains($0.revision.fileName) && serverDate.timeIntervalSince(observed) >= Self.minimumRetirementAge
        }.prefix(Self.maximumChecksPerPush))
    }
}
