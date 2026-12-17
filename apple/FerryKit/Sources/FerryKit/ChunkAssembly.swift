import CryptoKit
import Foundation

public enum ChunkAssembly {
    public static func assemble(
        ranges: [ByteRange],
        chunkDirectory: URL,
        expectedHashes: [String],
        expectedLength: Int64,
        expectedSHA256: String,
        destination: URL,
        removeConsumedChunks: Bool = false
    ) throws {
        guard ranges.count == expectedHashes.count else {
            throw FerryFileError.invalidChunkPlan
        }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output: FileHandle
        do {
            output = try FileHandle(forWritingTo: destination)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        var completed = false
        defer {
            try? output.close()
            if !completed {
                try? FileManager.default.removeItem(at: destination)
            }
        }

        var wholeHasher = SHA256()
        var written: Int64 = 0
        for (index, range) in ranges.enumerated() {
            let chunkURL = chunkDirectory.appendingPathComponent("\(index).part")
            let input = try FileHandle(forReadingFrom: chunkURL)
            do {
                var chunkHasher = SHA256()
                var remaining = range.length
                while remaining > 0 {
                    let amount = min(remaining, 1024 * 1024)
                    guard let data = try input.read(upToCount: amount), !data.isEmpty else {
                        try? FileManager.default.removeItem(at: destination)
                        throw FerryFileError.invalidChunkLength
                    }
                    chunkHasher.update(data: data)
                    wholeHasher.update(data: data)
                    try output.write(contentsOf: data)
                    remaining -= data.count
                    written += Int64(data.count)
                }
                if let extra = try input.read(upToCount: 1), !extra.isEmpty {
                    try? FileManager.default.removeItem(at: destination)
                    throw FerryFileError.invalidChunkLength
                }
                guard FileFingerprintBuilder.hex(chunkHasher.finalize())
                    == expectedHashes[index].lowercased() else {
                    try? FileManager.default.removeItem(at: destination)
                    throw FerryFileError.digestMismatch
                }
            } catch {
                try? input.close()
                throw error
            }
            try? input.close()
            if removeConsumedChunks {
                try? FileManager.default.removeItem(at: chunkURL)
            }
        }

        guard written == expectedLength else {
            try? FileManager.default.removeItem(at: destination)
            throw FerryFileError.invalidChunkLength
        }
        guard FileFingerprintBuilder.hex(wholeHasher.finalize())
            == expectedSHA256.lowercased() else {
            try? FileManager.default.removeItem(at: destination)
            throw FerryFileError.digestMismatch
        }
        completed = true
    }
}
