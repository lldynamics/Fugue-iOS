import Foundation
import FuguePersistence

extension WebDAVSyncService {
    static func downloadEncryptedBackup(
        serverURL rawServerURL: String,
        remotePath: String,
        username: String,
        password: String,
        session: URLSession? = nil
    ) async throws -> (Data, WebDAVRemoteMetadata) {
        let (data, meta) = try await downloadRawData(
            serverURL: rawServerURL,
            remotePath: remotePath,
            username: username,
            password: password,
            session: session
        )
        guard EncryptedBackupService.isEncryptedBackup(data) else {
            throw WebDAVSyncError.notEncryptedBackup
        }
        return (data, meta)
    }
}
