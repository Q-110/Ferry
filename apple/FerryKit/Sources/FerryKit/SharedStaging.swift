import Foundation

public enum SharedStaging {
    public static let appGroupIdentifier = "group.com.ferry.ios"
    public static let retentionInterval: TimeInterval = 7 * 24 * 60 * 60

    public static func containerURL() -> URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        )
    }

    public static func pendingRootURL(in containerURL: URL) -> URL {
        shareRootURL(in: containerURL)
            .appendingPathComponent("pending", isDirectory: true)
    }

    public static func shareRootURL(in containerURL: URL) -> URL {
        containerURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("ShareStaging", isDirectory: true)
    }

    public static func manifestURL(in batchURL: URL) -> URL {
        batchURL.appendingPathComponent("manifest.json")
    }

    public static func completedURL(in batchURL: URL) -> URL {
        batchURL.appendingPathComponent("completed.json")
    }

    public static func progressURL(in batchURL: URL) -> URL {
        batchURL.appendingPathComponent("progress.json")
    }

    public static func leaseURL(in batchURL: URL) -> URL {
        batchURL.appendingPathComponent("lease.json")
    }

    public static func leaseLockURL(in batchURL: URL) -> URL {
        batchURL.appendingPathComponent(".lease.lock")
    }

    public static func cleanupExpired(
        in containerURL: URL,
        now: Date = Date()
    ) {
        let shareRoot = containerURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("ShareStaging", isDirectory: true)
        let cutoff = now.addingTimeInterval(-retentionInterval)
        for directory in [
            shareRoot.appendingPathComponent("staging", isDirectory: true),
            pendingRootURL(in: containerURL)
        ] {
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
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
    }
}

public struct ShareBatch: Codable, Equatable, Sendable {
    public let id: UUID
    public let createdAtUtc: Date
    public let items: [ShareBatchItem]

    public init(id: UUID, createdAtUtc: Date, items: [ShareBatchItem]) {
        self.id = id
        self.createdAtUtc = createdAtUtc
        self.items = items
    }
}

public struct ShareBatchItem: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case text
        case image
        case video
        case file
    }

    public let id: UUID
    public let kind: Kind
    public let text: String?
    public let fileName: String?
    public let relativePath: String?
    public let mediaType: String?
    public let fileSize: Int64?
    public let lastModifiedUtc: Date?

    public init(
        id: UUID,
        kind: Kind,
        text: String?,
        fileName: String?,
        relativePath: String?,
        mediaType: String?,
        fileSize: Int64? = nil,
        lastModifiedUtc: Date? = nil
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.fileName = fileName
        self.relativePath = relativePath
        self.mediaType = mediaType
        self.fileSize = fileSize
        self.lastModifiedUtc = lastModifiedUtc
    }
}
