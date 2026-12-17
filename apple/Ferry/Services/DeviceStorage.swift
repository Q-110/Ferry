import FerryKit
import Foundation

enum DeviceStorageError: LocalizedError, Equatable {
    case insufficientSpace

    var errorDescription: String? {
        "iPhone 可用空间不足"
    }
}

enum DeviceStorage {
    static let reserveBytes: Int64 =
        Int64(ChunkPlanner.maxConcurrentChunks * ChunkPlanner.defaultChunkSize)
        + 64 * 1024 * 1024

    static func availableBytes(at url: URL = AppPaths.documents) -> Int64 {
        guard let values = try? url.resourceValues(
            forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey
            ]
        ) else {
            return Int64.max / 4
        }
        if let important = values.volumeAvailableCapacityForImportantUsage {
            return max(0, Int64(important))
        }
        if let capacity = values.volumeAvailableCapacity {
            return max(0, Int64(capacity))
        }
        return Int64.max / 4
    }

    static func ensureSpace(for bytes: Int64, at url: URL) throws {
        guard bytes >= 0 else {
            return
        }
        guard availableBytes(at: url) >= bytes + reserveBytes else {
            throw DeviceStorageError.insufficientSpace
        }
    }
}
