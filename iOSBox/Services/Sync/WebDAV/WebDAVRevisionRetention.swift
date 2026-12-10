import Foundation
import FugueCore
import FuguePersistence

enum WebDAVRevisionKind: String, CaseIterable, Codable, Sendable {
    case hot, cold

    func digest(in manifest: FugueV2Manifest) -> String? {
        switch self {
        case .hot: manifest.hotRevisionDigest
        case .cold: manifest.coldRevisionDigest
        }
    }

    func fileName(digest: String) -> String { "\(rawValue)-\(digest).enc" }
}

struct WebDAVRevisionRetention: Codable, Sendable {
    static let minimumRetirementAge: TimeInterval = 30 * 86_400
    private static let minimumRetiredPerKind = 2
    private static let maximumTrackedRevisions = 8_192
    private static let maximumChecksPerPush = 4

    struct Revision: Codable, Equatable, Sendable {
        let kind: WebDAVRevisionKind
        let digest: String
        let identity: UUID
        let etag: String?

        var fileName: String { kind.fileName(digest: digest) }

        fileprivate var isValid: Bool {
            CASBlobStore.isValidDigest(digest) && (etag == nil || WebDAVSyncService.isStrongETag(etag))
        }
    }

    struct Retired: Codable, Equatable, Sendable {
        let revision: Revision
        var observedInactiveAt: Date? = nil
    }

    let scope: String
    var active: [Revision]
    var retired: [Retired]
    // Digest -> strong ETag observed on the same verified GET, scoped to this account and directory.
    var verifiedBlobTags: [String: String]? = nil

    func isValid(for manifest: FugueV2Manifest) -> Bool {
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
    func observingRetirements(on serverDate: Date?) -> Self {
        guard let serverDate else { return self }
        var observed = self
        for index in observed.retired.indices where observed.retired[index].observedInactiveAt == nil {
            observed.retired[index].observedInactiveAt = serverDate
        }
        return observed
    }

    func advancing(to manifest: FugueV2Manifest, active current: [Revision], canRetirePrevious: Bool) -> Self {
        var retained = retired.filter { $0.revision.kind.digest(in: manifest) != $0.revision.digest }
        if canRetirePrevious {
            for revision in active where revision.etag != nil && revision.kind.digest(in: manifest) != revision.digest {
                guard retained.count < Self.maximumTrackedRevisions else { break }
                retained.append(Retired(revision: revision))
            }
        }
        return Self(scope: scope, active: current, retired: retained)
    }

    func candidates(on serverDate: Date?) -> [Retired] {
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
