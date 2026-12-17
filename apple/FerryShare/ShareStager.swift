import FerryKit
import Foundation
import UniformTypeIdentifiers

enum ShareStageError: LocalizedError {
    case missingContainer
    case emptyContent
    case cannotReadAttachment

    var errorDescription: String? {
        switch self {
        case .missingContainer:
            return "无法访问 Ferry 共享目录"
        case .emptyContent:
            return "没有可发送的内容"
        case .cannotReadAttachment:
            return "无法读取所选内容"
        }
    }
}

struct StagedShareBatch: Sendable {
    let id: UUID
    let manifest: ShareBatch
    let batchURL: URL
}

struct StagedShareFile {
    let relativePath: String
    let fileName: String
    let mediaType: String
    let kind: ShareBatchItem.Kind
    let fileSize: Int64
    let lastModifiedUtc: Date
}

enum ShareStager {
    static func stage(
        providers: [NSItemProvider],
        fallbackTexts: [String]
    ) async throws -> StagedShareBatch {
        guard let container = SharedStaging.containerURL() else {
            throw ShareStageError.missingContainer
        }
        SharedStaging.cleanupExpired(in: container)
        let batchID = UUID()
        let stagingURL = container
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("ShareStaging", isDirectory: true)
            .appendingPathComponent("staging", isDirectory: true)
            .appendingPathComponent(batchID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: stagingURL,
            withIntermediateDirectories: true
        )
        do {
            var items: [ShareBatchItem] = []
            for provider in providers {
                guard let item = await stage(
                    provider: provider,
                    in: stagingURL
                ) else {
                    throw ShareStageError.cannotReadAttachment
                }
                items.append(item)
            }
            for text in fallbackTexts {
                let trimmed = text.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                guard !trimmed.isEmpty else {
                    continue
                }
                items.append(ShareBatchItem(
                    id: UUID(),
                    kind: .text,
                    text: trimmed,
                    fileName: nil,
                    relativePath: nil,
                    mediaType: "text/plain"
                ))
            }
            guard !items.isEmpty else {
                throw ShareStageError.emptyContent
            }

            let batch = ShareBatch(
                id: batchID,
                createdAtUtc: Date(),
                items: items
            )
            try FerryJSON.encoder().encode(batch).write(
                to: SharedStaging.manifestURL(in: stagingURL),
                options: .atomic
            )
            let pendingRoot = SharedStaging.pendingRootURL(in: container)
            try FileManager.default.createDirectory(
                at: pendingRoot,
                withIntermediateDirectories: true
            )
            var excluded = container
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("ShareStaging", isDirectory: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? excluded.setResourceValues(values)
            let destination = pendingRoot.appendingPathComponent(
                batchID.uuidString,
                isDirectory: true
            )
            try FileManager.default.moveItem(
                at: stagingURL,
                to: destination
            )
            return StagedShareBatch(
                id: batchID,
                manifest: batch,
                batchURL: destination
            )
        } catch {
            try? FileManager.default.removeItem(at: stagingURL)
            throw error
        }
    }

    private static func stage(
        provider: NSItemProvider,
        in batchURL: URL
    ) async -> ShareBatchItem? {
        let identifiers = provider.registeredTypeIdentifiers
        if let fileURLType = identifiers.first(where: {
            UTType($0)?.conforms(to: .fileURL) == true
        }), let staged = await loadFileURL(
            provider: provider,
            typeIdentifier: fileURLType,
            batchURL: batchURL
        ) {
            return item(from: staged)
        }

        if let urlType = identifiers.first(where: {
            guard let type = UTType($0) else {
                return false
            }
            return type.conforms(to: .url)
                && !type.conforms(to: .fileURL)
        }), let value = await loadItem(
            provider: provider,
            typeIdentifier: urlType
        ) {
            let url = (value as? URL)
                ?? (value as? NSURL).map { $0 as URL }
                ?? (value as? String).flatMap { URL(string: $0) }
            if let url, !url.absoluteString.isEmpty {
                return ShareBatchItem(
                    id: UUID(),
                    kind: .text,
                    text: url.absoluteString,
                    fileName: nil,
                    relativePath: nil,
                    mediaType: "text/plain"
                )
            }
        }

        if let fileType = fileTypeIdentifier(in: identifiers),
           let staged = await loadFile(
               provider: provider,
               typeIdentifier: fileType,
               batchURL: batchURL
           ) {
            return item(from: staged)
        }

        if identifiers.contains(where: {
            UTType($0)?.conforms(to: .plainText) == true
        }), let text = await loadText(provider: provider), !text.isEmpty {
            return ShareBatchItem(
                id: UUID(),
                kind: .text,
                text: text,
                fileName: nil,
                relativePath: nil,
                mediaType: "text/plain"
            )
        }
        return nil
    }

    private static func item(from staged: StagedShareFile) -> ShareBatchItem {
        ShareBatchItem(
            id: UUID(),
            kind: staged.kind,
            text: nil,
            fileName: staged.fileName,
            relativePath: staged.relativePath,
            mediaType: staged.mediaType,
            fileSize: staged.fileSize,
            lastModifiedUtc: staged.lastModifiedUtc
        )
    }

    private static func fileTypeIdentifier(
        in identifiers: [String]
    ) -> String? {
        if let movie = identifiers.first(where: {
            UTType($0)?.conforms(to: .movie) == true
        }) {
            return movie
        }
        if let image = identifiers.first(where: {
            UTType($0)?.conforms(to: .image) == true
        }) {
            return image
        }
        return identifiers.first(where: { identifier in
            guard let type = UTType(identifier) else {
                return false
            }
            return type.conforms(to: .data)
                && !type.conforms(to: .text)
                && !type.conforms(to: .url)
                && !type.conforms(to: .html)
                && !type.conforms(to: .rtf)
        })
    }

    private static func loadFile(
        provider: NSItemProvider,
        typeIdentifier: String,
        batchURL: URL
    ) async -> StagedShareFile? {
        let providerType = UTType(typeIdentifier)
        let kind: ShareBatchItem.Kind
        if providerType?.conforms(to: .movie) == true {
            kind = .video
        } else if providerType?.conforms(to: .image) == true {
            kind = .image
        } else {
            kind = .file
        }
        return await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(
                forTypeIdentifier: typeIdentifier
            ) { url, _ in
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                let staged = copyStagedFile(
                    source: url,
                    suggestedName: provider.suggestedName,
                    type: providerType,
                    kind: kind,
                    batchURL: batchURL
                )
                continuation.resume(returning: staged)
            }
        }
    }

    private static func loadFileURL(
        provider: NSItemProvider,
        typeIdentifier: String,
        batchURL: URL
    ) async -> StagedShareFile? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: typeIdentifier) { item, _ in
                let url = (item as? URL)
                    ?? (item as? NSURL).map { $0 as URL }
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                let type = UTType(filenameExtension: url.pathExtension)
                let kind: ShareBatchItem.Kind
                if type?.conforms(to: .movie) == true {
                    kind = .video
                } else if type?.conforms(to: .image) == true {
                    kind = .image
                } else {
                    kind = .file
                }
                let staged = copyStagedFile(
                    source: url,
                    suggestedName: provider.suggestedName,
                    type: type,
                    kind: kind,
                    batchURL: batchURL
                )
                continuation.resume(returning: staged)
            }
        }
    }

    private static func copyStagedFile(
        source: URL,
        suggestedName: String?,
        type: UTType?,
        kind: ShareBatchItem.Kind,
        batchURL: URL
    ) -> StagedShareFile? {
        let resourceKeys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .fileSizeKey,
            .contentModificationDateKey
        ]
        guard
            let values = try? source.resourceValues(forKeys: resourceKeys),
            values.isDirectory != true
        else {
            return nil
        }
        let access = source.startAccessingSecurityScopedResource()
        defer {
            if access {
                source.stopAccessingSecurityScopedResource()
            }
        }
        let extensionName = source.pathExtension.isEmpty
            ? (type?.preferredFilenameExtension ?? "")
            : source.pathExtension
        let rawName = suggestedName ?? source.lastPathComponent
        let baseName = FilenamePlanner.sanitized(rawName)
        let fileName = URL(fileURLWithPath: baseName).pathExtension.isEmpty
            && !extensionName.isEmpty
            ? "\(baseName).\(extensionName)"
            : baseName
        let relativePath = "Files/\(UUID().uuidString)"
            + (extensionName.isEmpty ? "" : ".\(extensionName)")
        let destination = batchURL.appendingPathComponent(relativePath)
        do {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.copyItem(at: source, to: destination)
            return StagedShareFile(
                relativePath: relativePath,
                fileName: fileName,
                mediaType: type?.preferredMIMEType
                    ?? "application/octet-stream",
                kind: kind,
                fileSize: Int64(values.fileSize ?? 0),
                lastModifiedUtc: values.contentModificationDate ?? Date()
            )
        } catch {
            try? FileManager.default.removeItem(at: destination)
            return nil
        }
    }

    private static func loadText(
        provider: NSItemProvider
    ) async -> String? {
        await withCheckedContinuation { continuation in
            provider.loadObject(ofClass: NSString.self) { object, _ in
                continuation.resume(returning: object as? String)
            }
        }
    }

    private static func loadItem(
        provider: NSItemProvider,
        typeIdentifier: String
    ) async -> NSSecureCoding? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: typeIdentifier) { item, _ in
                continuation.resume(returning: item)
            }
        }
    }
}
