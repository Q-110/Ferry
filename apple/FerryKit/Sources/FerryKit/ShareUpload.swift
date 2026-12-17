import Darwin
import Foundation

/**
 * 分享项上传阶段
 */
public enum ShareBatchItemPhase: String, Codable, Sendable {
    case pending
    case creating
    case uploading
    case awaitingCompletion
    case awaitingHost
    case completed
    case failed
}

/**
 * 单个分享项的可恢复上传状态
 */
public struct ShareBatchItemProgress: Codable, Equatable, Sendable {
    public let itemID: UUID
    public var phase: ShareBatchItemPhase
    public var fileRequest: CreateFileRequest?
    public var clipboardRequest: CreateClipboardRequest?
    public var fileTransferID: UUID?
    public var clipboardID: UUID?
    public var completedChunks: [Int]
    public var completedAssetIDs: [String]
    public var allowRelay: Bool
    public var error: String?
    public var updatedAtUtc: Date

    public init(
        itemID: UUID,
        phase: ShareBatchItemPhase = .pending,
        fileRequest: CreateFileRequest? = nil,
        clipboardRequest: CreateClipboardRequest? = nil,
        fileTransferID: UUID? = nil,
        clipboardID: UUID? = nil,
        completedChunks: [Int] = [],
        completedAssetIDs: [String] = [],
        allowRelay: Bool = false,
        error: String? = nil,
        updatedAtUtc: Date = Date()
    ) {
        self.itemID = itemID
        self.phase = phase
        self.fileRequest = fileRequest
        self.clipboardRequest = clipboardRequest
        self.fileTransferID = fileTransferID
        self.clipboardID = clipboardID
        self.completedChunks = completedChunks
        self.completedAssetIDs = completedAssetIDs
        self.allowRelay = allowRelay
        self.error = error
        self.updatedAtUtc = updatedAtUtc
    }
}

/**
 * 一个分享批次的原子持久化进度
 */
public struct ShareBatchProgress: Codable, Equatable, Sendable {
    public let batchID: UUID
    public var items: [ShareBatchItemProgress]
    public var updatedAtUtc: Date
    public var revision: UInt64

    public init(
        batchID: UUID,
        items: [ShareBatchItemProgress],
        updatedAtUtc: Date = Date(),
        revision: UInt64 = 0
    ) {
        self.batchID = batchID
        self.items = items
        self.updatedAtUtc = updatedAtUtc
        self.revision = revision
    }

    public var isComplete: Bool {
        !items.isEmpty && items.allSatisfy { $0.phase == .completed }
    }

    public var completedCount: Int {
        items.filter { $0.phase == .completed }.count
    }

    public var failedOrPendingCount: Int {
        items.filter { $0.phase != .completed }.count
    }
}

/**
 * 分享批次租约记录
 */
public struct SharedBatchLease: Codable, Equatable, Sendable {
    public let token: UUID
    public let owner: String
    public let acquiredAtUtc: Date
    public let expiresAtUtc: Date

    public init(
        token: UUID = UUID(),
        owner: String,
        acquiredAtUtc: Date,
        expiresAtUtc: Date
    ) {
        self.token = token
        self.owner = owner
        self.acquiredAtUtc = acquiredAtUtc
        self.expiresAtUtc = expiresAtUtc
    }
}

/**
 * 分享租约与进度错误
 */
public enum ShareUploadStoreError: Error, Equatable {
    case fileSystemError
    case leaseLost
    case invalidManifest
    case invalidPath
}

/**
 * 分享批次的原子进度与并发租约
 */
public enum ShareBatchProgressStore {
    public static let defaultLeaseDuration: TimeInterval = 30

    public static func initialProgress(
        for batch: ShareBatch,
        batchURL: URL,
        now: Date = Date()
    ) -> ShareBatchProgress {
        let legacyCompleted = loadLegacyCompletedIDs(batchURL: batchURL)
        return ShareBatchProgress(
            batchID: batch.id,
            items: batch.items.map { item in
                ShareBatchItemProgress(
                    itemID: item.id,
                    phase: legacyCompleted.contains(item.id)
                        ? .completed
                        : .pending,
                    updatedAtUtc: now
                )
            },
            updatedAtUtc: now,
            revision: 0
        )
    }

    public static func read(
        batchURL: URL,
        batch: ShareBatch
    ) -> ShareBatchProgress {
        if let data = try? Data(
            contentsOf: SharedStaging.progressURL(in: batchURL)
        ),
           let stored = try? FerryJSON.decoder().decode(
               ShareBatchProgress.self,
               from: data
           ) {
            return normalized(stored, batch: batch)
        }
        return initialProgress(for: batch, batchURL: batchURL)
    }

    public static func initialize(
        batchURL: URL,
        batch: ShareBatch,
        lease: SharedBatchLease,
        now: Date = Date(),
        leaseDuration: TimeInterval = defaultLeaseDuration
    ) throws -> ShareBatchProgress {
        try withLockedLease(
            batchURL: batchURL,
            lease: lease,
            now: now,
            leaseDuration: leaseDuration
        ) {
            if let existing = readStored(batchURL: batchURL) {
                return normalized(existing, batch: batch)
            }
            let progress = initialProgress(
                for: batch,
                batchURL: batchURL,
                now: now
            )
            try write(progress, batchURL: batchURL)
            return progress
        }
    }

    public static func update(
        batchURL: URL,
        batch: ShareBatch,
        lease: SharedBatchLease,
        now: Date = Date(),
        leaseDuration: TimeInterval = defaultLeaseDuration,
        transform: (inout ShareBatchProgress) throws -> Void
    ) throws -> ShareBatchProgress {
        try withLockedLease(
            batchURL: batchURL,
            lease: lease,
            now: now,
            leaseDuration: leaseDuration
        ) {
            var progress = readStored(batchURL: batchURL)
                ?? initialProgress(
                    for: batch,
                    batchURL: batchURL,
                    now: now
                )
            progress = normalized(progress, batch: batch)
            try transform(&progress)
            progress.updatedAtUtc = now
            progress.revision &+= 1
            try write(progress, batchURL: batchURL)
            return progress
        }
    }

    public static func tryAcquire(
        batchURL: URL,
        owner: String,
        now: Date = Date(),
        leaseDuration: TimeInterval = defaultLeaseDuration
    ) throws -> SharedBatchLease? {
        try withMutex(batchURL: batchURL) {
            if let existing = readLease(batchURL: batchURL),
               existing.expiresAtUtc > now {
                return nil
            }
            let lease = SharedBatchLease(
                owner: owner,
                acquiredAtUtc: now,
                expiresAtUtc: now.addingTimeInterval(leaseDuration)
            )
            try writeLease(lease, batchURL: batchURL)
            return lease
        }
    }

    public static func renew(
        batchURL: URL,
        lease: SharedBatchLease,
        now: Date = Date(),
        leaseDuration: TimeInterval = defaultLeaseDuration
    ) throws -> SharedBatchLease {
        try withMutex(batchURL: batchURL) {
            guard
                let stored = readLease(batchURL: batchURL),
                stored.token == lease.token
            else {
                throw ShareUploadStoreError.leaseLost
            }
            let renewed = SharedBatchLease(
                token: stored.token,
                owner: stored.owner,
                acquiredAtUtc: stored.acquiredAtUtc,
                expiresAtUtc: now.addingTimeInterval(leaseDuration)
            )
            try writeLease(renewed, batchURL: batchURL)
            return renewed
        }
    }

    public static func release(
        batchURL: URL,
        lease: SharedBatchLease
    ) {
        _ = try? withMutex(batchURL: batchURL) {
            guard let stored = readLease(batchURL: batchURL),
                  stored.token == lease.token else {
                return
            }
            try? FileManager.default.removeItem(
                at: SharedStaging.leaseURL(in: batchURL)
            )
        }
    }

    public static func readLease(
        batchURL: URL
    ) -> SharedBatchLease? {
        guard let data = try? Data(
            contentsOf: SharedStaging.leaseURL(in: batchURL)
        ) else {
            return nil
        }
        return try? FerryJSON.decoder().decode(
            SharedBatchLease.self,
            from: data
        )
    }

    private static func withLockedLease<T>(
        batchURL: URL,
        lease: SharedBatchLease,
        now: Date,
        leaseDuration: TimeInterval,
        _ body: () throws -> T
    ) throws -> T {
        try withMutex(batchURL: batchURL) {
            guard
                let stored = readLease(batchURL: batchURL),
                stored.token == lease.token
            else {
                throw ShareUploadStoreError.leaseLost
            }
            let renewed = SharedBatchLease(
                token: stored.token,
                owner: stored.owner,
                acquiredAtUtc: stored.acquiredAtUtc,
                expiresAtUtc: now.addingTimeInterval(leaseDuration)
            )
            try writeLease(renewed, batchURL: batchURL)
            return try body()
        }
    }

    private static func withMutex<T>(
        batchURL: URL,
        _ body: () throws -> T
    ) throws -> T {
        var isDirectory: ObjCBool = false
        guard
            FileManager.default.fileExists(
                atPath: batchURL.path,
                isDirectory: &isDirectory
            ),
            isDirectory.boolValue
        else {
            throw ShareUploadStoreError.fileSystemError
        }
        let lockURL = SharedStaging.leaseLockURL(in: batchURL)
        let mode: mode_t = 0o600
        let descriptor = open(
            lockURL.path,
            O_CREAT | O_RDWR,
            mode
        )
        guard descriptor >= 0 else {
            throw ShareUploadStoreError.fileSystemError
        }
        defer {
            _ = close(descriptor)
        }
        guard flock(descriptor, LOCK_EX) == 0 else {
            throw ShareUploadStoreError.fileSystemError
        }
        defer {
            _ = flock(descriptor, LOCK_UN)
        }
        return try body()
    }

    private static func readStored(
        batchURL: URL
    ) -> ShareBatchProgress? {
        guard let data = try? Data(
            contentsOf: SharedStaging.progressURL(in: batchURL)
        ) else {
            return nil
        }
        return try? FerryJSON.decoder().decode(
            ShareBatchProgress.self,
            from: data
        )
    }

    private static func normalized(
        _ progress: ShareBatchProgress,
        batch: ShareBatch
    ) -> ShareBatchProgress {
        var byID = Dictionary(
            uniqueKeysWithValues: progress.items.map { ($0.itemID, $0) }
        )
        let items = batch.items.map { item in
            if let existing = byID.removeValue(forKey: item.id) {
                return existing
            }
            return ShareBatchItemProgress(
                itemID: item.id,
                updatedAtUtc: progress.updatedAtUtc
            )
        }
        return ShareBatchProgress(
            batchID: batch.id,
            items: items + byID.values.sorted {
                $0.itemID.uuidString < $1.itemID.uuidString
            },
            updatedAtUtc: progress.updatedAtUtc,
            revision: progress.revision
        )
    }

    private static func write(
        _ progress: ShareBatchProgress,
        batchURL: URL
    ) throws {
        let data = try FerryJSON.encoder().encode(progress)
        try data.write(
            to: SharedStaging.progressURL(in: batchURL),
            options: .atomic
        )
    }

    private static func writeLease(
        _ lease: SharedBatchLease,
        batchURL: URL
    ) throws {
        let data = try FerryJSON.encoder().encode(lease)
        try data.write(
            to: SharedStaging.leaseURL(in: batchURL),
            options: .atomic
        )
    }

    private static func loadLegacyCompletedIDs(
        batchURL: URL
    ) -> Set<UUID> {
        guard let data = try? Data(
            contentsOf: SharedStaging.completedURL(in: batchURL)
        ),
        let values = try? JSONDecoder().decode(
            [String].self,
            from: data
        ) else {
            return []
        }
        return Set(values.compactMap(UUID.init(uuidString:)))
    }
}
