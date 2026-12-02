import Darwin
import Foundation

enum TestStoreDirectory {
    // SwiftData has no synchronous close. Keep the store and sidecars together until
    // the runner exits, even if a model context or background actor outlives its test.
    private static let runnerDirectory = Result<URL, Error> {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("FugueTestStores", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        for directory in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let name = directory.lastPathComponent.split(separator: "-", maxSplits: 1)
            guard name.count == 2, UUID(uuidString: String(name[1])) != nil,
                  let pid = pid_t(name[0]), pid > 0, kill(pid, 0) == -1, errno == ESRCH else { continue }
            try? files.removeItem(at: directory)
        }
        let directory = root.appendingPathComponent("\(getpid())-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func make(copying archive: URL? = nil) throws -> URL {
        let directory = try runnerDirectory.get().appendingPathComponent(UUID().uuidString, isDirectory: true)
        if let archive {
            try FileManager.default.copyItem(at: archive, to: directory)
        } else {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        return directory
    }
}
