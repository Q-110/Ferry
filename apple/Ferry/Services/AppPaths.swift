import FerryKit
import Foundation

enum AppPaths {
    private static let legacyInboxMigrationKey = "ferry.receivedInboxMigration.v1"

    static var applicationSupport: URL {
        let root = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        return root.appendingPathComponent("Ferry", isDirectory: true)
    }

    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var received: URL {
        documents.appendingPathComponent("Received", isDirectory: true)
    }

    static var legacySystemInbox: URL {
        documents.appendingPathComponent("Inbox", isDirectory: true)
    }

    static var imports: URL {
        applicationSupport.appendingPathComponent("Imports", isDirectory: true)
    }

    static var transfers: URL {
        applicationSupport.appendingPathComponent("Transfers", isDirectory: true)
    }

    static var uploadIntents: URL {
        applicationSupport.appendingPathComponent("UploadIntents", isDirectory: true)
    }

    static var sharedImports: URL {
        applicationSupport.appendingPathComponent("ShareImports", isDirectory: true)
    }

    static var recordsFile: URL {
        applicationSupport.appendingPathComponent("local-transfers.json")
    }

    static var pendingIntentsFile: URL {
        applicationSupport.appendingPathComponent("pending-upload-intents.json")
    }

    static func transferDirectory(_ id: UUID) -> URL {
        transfers.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func sourceDirectory(_ id: UUID) -> URL {
        transferDirectory(id).appendingPathComponent("source", isDirectory: true)
    }

    static func chunksDirectory(_ id: UUID) -> URL {
        transferDirectory(id).appendingPathComponent("chunks", isDirectory: true)
    }

    static func chunkFile(_ id: UUID, index: Int) -> URL {
        chunksDirectory(id).appendingPathComponent("\(index).part")
    }

    static func incomingChunkFile(_ id: UUID, index: Int) -> URL {
        chunksDirectory(id).appendingPathComponent("\(index).incoming")
    }

    static func uploadIntentDirectory(_ id: UUID) -> URL {
        uploadIntents.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func uploadIntentSourceDirectory(_ id: UUID) -> URL {
        uploadIntentDirectory(id).appendingPathComponent("source", isDirectory: true)
    }

    static func ensureDirectories() throws {
        for url in [
            applicationSupport,
            received,
            imports,
            transfers,
            uploadIntents,
            sharedImports
        ] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            var excludedURL = url
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? excludedURL.setResourceValues(values)
        }
    }

    static func stagedImportURL(fileName: String) throws -> URL {
        let directory = imports.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(FilenamePlanner.sanitized(fileName))
    }

    static func inboxItems() -> [URL] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: received,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls.sorted { lhs, rhs in
            let left = try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            let right = try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return (left ?? .distantPast) > (right ?? .distantPast)
        }
    }

    static func migrateLegacySystemInboxIfNeeded(
        defaults: UserDefaults = .standard
    ) {
        guard !defaults.bool(forKey: legacyInboxMigrationKey) else {
            return
        }
        let result = ReceivedInboxMigration.copyRegularFiles(
            from: legacySystemInbox,
            to: received
        )
        switch result {
        case .noLegacyDirectory, .completed(_, _):
            defaults.set(true, forKey: legacyInboxMigrationKey)
        case .incomplete(_, _, _), .unreadable:
            return
        }
    }
}
