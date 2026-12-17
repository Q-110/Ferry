import FerryKit
import Foundation

struct LocalTransferRecord: Codable, Equatable, Sendable {
    var transfer: FileTransfer
    var sourceFileName: String?
    var sourceIntentID: UUID? = nil
    var allowRelay: Bool
    var error: String?
    var delivery: ReceivedDelivery? = nil
}

struct PendingUploadIntent: Codable, Equatable, Sendable {
    var id: UUID
    var request: CreateFileRequest
    var allowRelay: Bool
    var knownServerID: UUID?
    var createdAtUtc: Date
}

enum TransferStorage {
    static func loadRecords() -> [UUID: LocalTransferRecord] {
        guard let data = try? Data(contentsOf: AppPaths.recordsFile),
              let records = try? FerryJSON.decoder().decode([LocalTransferRecord].self, from: data) else {
            return [:]
        }
        return Dictionary(uniqueKeysWithValues: records.map { ($0.transfer.id, $0) })
    }

    static func saveRecords(_ records: [UUID: LocalTransferRecord]) {
        try? writeRecords(records)
    }

    static func writeRecords(_ records: [UUID: LocalTransferRecord]) throws {
        try AppPaths.ensureDirectories()
        let values = records.values.sorted {
            $0.transfer.createdAtUtc < $1.transfer.createdAtUtc
        }
        let data = try FerryJSON.encoder().encode(values)
        try data.write(to: AppPaths.recordsFile, options: .atomic)
    }

    static func loadIntents() -> [UUID: PendingUploadIntent] {
        guard let data = try? Data(contentsOf: AppPaths.pendingIntentsFile),
              let values = try? FerryJSON.decoder().decode([PendingUploadIntent].self, from: data) else {
            return [:]
        }
        return Dictionary(uniqueKeysWithValues: values.map { ($0.id, $0) })
    }

    static func saveIntents(_ intents: [UUID: PendingUploadIntent]) {
        try? writeIntents(intents)
    }

    static func writeIntents(_ intents: [UUID: PendingUploadIntent]) throws {
        try AppPaths.ensureDirectories()
        let values = intents.values.sorted {
            $0.createdAtUtc < $1.createdAtUtc
        }
        let data = try FerryJSON.encoder().encode(values)
        try data.write(to: AppPaths.pendingIntentsFile, options: .atomic)
    }

    static func sourceFile(for intent: PendingUploadIntent) -> URL {
        AppPaths.uploadIntentSourceDirectory(intent.id)
            .appendingPathComponent(intent.request.name)
    }

    static func sourceFile(for record: LocalTransferRecord) -> URL? {
        guard let sourceFileName = record.sourceFileName else {
            return nil
        }
        if let sourceIntentID = record.sourceIntentID {
            return AppPaths.uploadIntentSourceDirectory(sourceIntentID)
                .appendingPathComponent(sourceFileName)
        }
        return AppPaths.sourceDirectory(record.transfer.id)
            .appendingPathComponent(sourceFileName)
    }

    static func cleanup(transferID: UUID, sourceIntentID: UUID? = nil) {
        try? FileManager.default.removeItem(at: AppPaths.transferDirectory(transferID))
        if let sourceIntentID {
            try? FileManager.default.removeItem(
                at: AppPaths.uploadIntentDirectory(sourceIntentID)
            )
        }
    }

    static func cleanupIntent(id: UUID) {
        try? FileManager.default.removeItem(at: AppPaths.uploadIntentDirectory(id))
    }

    static func cleanupImport(staged: StagedFile) {
        let parent = staged.url.deletingLastPathComponent()
        if parent.standardizedFileURL.path.hasPrefix(AppPaths.imports.standardizedFileURL.path) {
            try? FileManager.default.removeItem(at: parent)
        }
    }

    static func downloadedChunkIndices(transferID: UUID, chunkCount: Int) -> Set<Int> {
        Set((0..<chunkCount).filter {
            FileManager.default.fileExists(
                atPath: AppPaths.chunkFile(transferID, index: $0).path
            )
        })
    }

    static func uniqueReceivedFileName(
        preferredName: String
    ) -> String {
        let existing = Set(AppPaths.inboxItems().map(\.lastPathComponent))
        return FilenamePlanner.uniqueName(
            preferredName,
            existing: existing
        )
    }

    static func receivedFile(
        named fileName: String
    ) -> URL {
        AppPaths.received.appendingPathComponent(fileName)
    }

    static func moveIntoReceived(
        assembledURL: URL,
        fileName: String,
        modifiedAt: Date
    ) throws -> URL {
        try FileManager.default.createDirectory(at: AppPaths.received, withIntermediateDirectories: true)
        let destination = receivedFile(named: fileName)
        try FileManager.default.moveItem(at: assembledURL, to: destination)
        try? FileManager.default.setAttributes(
            [.modificationDate: modifiedAt],
            ofItemAtPath: destination.path
        )
        return destination
    }
}

enum FileAssembler {
    static func assemble(record: LocalTransferRecord, destination: URL) async throws {
        let transfer = record.transfer
        let chunkDirectory = AppPaths.chunksDirectory(transfer.id)
        let ranges = try ChunkPlanner.ranges(
            length: transfer.length,
            chunkSize: transfer.chunkSize
        )
        guard ranges.count == transfer.chunkHashes.count else {
            throw FerryFileError.invalidChunkPlan
        }

        try await Task.detached(priority: .userInitiated) {
            try ChunkAssembly.assemble(
                ranges: ranges,
                chunkDirectory: chunkDirectory,
                expectedHashes: transfer.chunkHashes,
                expectedLength: transfer.length,
                expectedSHA256: transfer.sha256,
                destination: destination,
                removeConsumedChunks: true
            )
        }.value
    }
}
