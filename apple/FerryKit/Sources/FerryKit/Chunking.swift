import CryptoKit
import Foundation

public struct ByteRange: Equatable, Sendable {
    public let index: Int
    public let offset: Int64
    public let length: Int

    public init(index: Int, offset: Int64, length: Int) {
        self.index = index
        self.offset = offset
        self.length = length
    }
}

public enum ChunkPlanner {
    public static let defaultChunkSize = 32 * 1024 * 1024
    public static let maxConcurrentChunks = 4

    public static func ranges(length: Int64, chunkSize: Int) throws -> [ByteRange] {
        guard length >= 0, chunkSize > 0, chunkSize <= 64 * 1024 * 1024 else {
            throw FerryFileError.invalidChunkPlan
        }
        guard length > 0 else {
            return []
        }

        var result: [ByteRange] = []
        var offset: Int64 = 0
        var index = 0
        while offset < length {
            let remaining = length - offset
            let count = Int(min(Int64(chunkSize), remaining))
            result.append(ByteRange(index: index, offset: offset, length: count))
            offset += Int64(count)
            index += 1
        }
        return result
    }
}

public struct FileFingerprint: Equatable, Sendable {
    public let length: Int64
    public let sha256: String
    public let chunkSize: Int
    public let chunkHashes: [String]

    public init(length: Int64, sha256: String, chunkSize: Int, chunkHashes: [String]) {
        self.length = length
        self.sha256 = sha256
        self.chunkSize = chunkSize
        self.chunkHashes = chunkHashes
    }
}

public enum FerryFileError: LocalizedError, Equatable {
    case invalidChunkPlan
    case unexpectedEndOfFile
    case digestMismatch
    case invalidChunkLength

    public var errorDescription: String? {
        switch self {
        case .invalidChunkPlan:
            return "文件分块参数无效"
        case .unexpectedEndOfFile:
            return "文件在读取过程中被截短"
        case .digestMismatch:
            return "文件摘要不匹配"
        case .invalidChunkLength:
            return "分块长度与清单不一致"
        }
    }
}

public enum FileFingerprintBuilder {
    public static func fingerprint(
        fileAt url: URL,
        chunkSize: Int = ChunkPlanner.defaultChunkSize
    ) throws -> FileFingerprint {
        let ranges = try ChunkPlanner.ranges(
            length: try fileLength(at: url),
            chunkSize: chunkSize
        )
        let handle = try FileHandle(forReadingFrom: url)
        defer {
            try? handle.close()
        }

        var wholeHasher = SHA256()
        var chunkHashes: [String] = []
        var total: Int64 = 0

        for range in ranges {
            var chunkHasher = SHA256()
            var remaining = range.length
            while remaining > 0 {
                let amount = min(remaining, 1024 * 1024)
                guard let data = try handle.read(upToCount: amount), !data.isEmpty else {
                    throw FerryFileError.unexpectedEndOfFile
                }
                chunkHasher.update(data: data)
                wholeHasher.update(data: data)
                remaining -= data.count
                total += Int64(data.count)
            }
            chunkHashes.append(hex(chunkHasher.finalize()))
        }

        if let extra = try handle.read(upToCount: 1), !extra.isEmpty {
            throw FerryFileError.digestMismatch
        }
        return FileFingerprint(
            length: total,
            sha256: hex(wholeHasher.finalize()),
            chunkSize: chunkSize,
            chunkHashes: chunkHashes
        )
    }

    public static func sha256(fileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer {
            try? handle.close()
        }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            hasher.update(data: data)
        }
        return hex(hasher.finalize())
    }

    public static func writeChunk(
        from sourceURL: URL,
        range: ByteRange,
        expectedSHA256: String,
        to destinationURL: URL
    ) throws {
        let source = try FileHandle(forReadingFrom: sourceURL)
        defer {
            try? source.close()
        }
        try source.seek(toOffset: UInt64(range.offset))
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let destination = try FileHandle(forWritingTo: destinationURL)
        defer {
            try? destination.close()
        }

        var hasher = SHA256()
        var remaining = range.length
        while remaining > 0 {
            let amount = min(remaining, 1024 * 1024)
            guard let data = try source.read(upToCount: amount), !data.isEmpty else {
                throw FerryFileError.unexpectedEndOfFile
            }
            hasher.update(data: data)
            try destination.write(contentsOf: data)
            remaining -= data.count
        }

        guard hex(hasher.finalize()) == expectedSHA256.lowercased() else {
            try? FileManager.default.removeItem(at: destinationURL)
            throw FerryFileError.digestMismatch
        }
    }

    public static func verify(
        fileAt url: URL,
        expectedLength: Int64,
        expectedSHA256: String
    ) throws {
        guard try fileLength(at: url) == expectedLength else {
            throw FerryFileError.invalidChunkLength
        }
        guard try sha256(fileAt: url) == expectedSHA256.lowercased() else {
            throw FerryFileError.digestMismatch
        }
    }

    public static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func fileLength(at url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }
}
