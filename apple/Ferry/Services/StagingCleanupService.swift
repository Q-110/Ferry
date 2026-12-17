import FerryKit
import Foundation

enum StagingCleanupService {
    static let importRetention: TimeInterval = 24 * 60 * 60

    static func cleanup(
        records: [UUID: LocalTransferRecord],
        intents: [UUID: PendingUploadIntent],
        now: Date = Date()
    ) {
        cleanupTransient(now: now)
        cleanupOrphanedDirectories(
            in: AppPaths.transfers,
            activeIDs: Set(records.keys)
        )
        var activeIntentIDs = Set(intents.keys)
        for record in records.values {
            if let sourceIntentID = record.sourceIntentID {
                activeIntentIDs.insert(sourceIntentID)
            }
        }
        cleanupOrphanedDirectories(
            in: AppPaths.uploadIntents,
            activeIDs: activeIntentIDs
        )
    }

    static func cleanupTransient(now: Date = Date()) {
        try? AppPaths.ensureDirectories()
        cleanupDirectory(
            AppPaths.imports,
            olderThan: now.addingTimeInterval(-importRetention)
        )
        cleanupDirectory(
            AppPaths.sharedImports,
            olderThan: now.addingTimeInterval(-SharedStaging.retentionInterval)
        )
        cleanupPhotoTemporaryDirectories(
            olderThan: now.addingTimeInterval(-importRetention)
        )
        if let container = SharedStaging.containerURL() {
            SharedStaging.cleanupExpired(in: container, now: now)
        }
    }

    private static func cleanupDirectory(_ directory: URL, olderThan cutoff: Date) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for entry in entries {
            let modified = (try? entry.resourceValues(
                forKeys: [.contentModificationDateKey]
            ).contentModificationDate) ?? .distantFuture
            if modified < cutoff {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }

    private static func cleanupOrphanedDirectories(
        in root: URL,
        activeIDs: Set<UUID>
    ) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for entry in entries {
            guard let id = UUID(uuidString: entry.lastPathComponent),
                  activeIDs.contains(id) else {
                try? FileManager.default.removeItem(at: entry)
                continue
            }
        }
    }

    private static func cleanupPhotoTemporaryDirectories(olderThan cutoff: Date) {
        let temporaryRoot = FileManager.default.temporaryDirectory
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: temporaryRoot,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for entry in entries where entry.lastPathComponent.hasPrefix("FerryPhoto-") {
            let modified = (try? entry.resourceValues(
                forKeys: [.contentModificationDateKey]
            ).contentModificationDate) ?? .distantFuture
            if modified < cutoff {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }
}
