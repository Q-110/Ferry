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

struct StagedShareFile {
    let relativePath: String
    let fileName: String
    let mediaType: String
    let kind: ShareBatchItem.Kind
}

@MainActor
enum ShareStager {
    static func stage(
        providers: [NSItemProvider],
        fallbackTexts: [String]
    ) async throws -> UUID {
        guard let container = SharedStaging.containerURL() else {
            throw ShareStageError.missingContainer
        }
        SharedStaging.cleanupExpired(in: container)
        let batchID = UUID()
        let stagingRoot = container
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("ShareStaging", isDirectory: true)
            .appendingPathComponent("staging", isDirectory: true)
        let stagingURL = stagingRoot.appendingPathComponent(batchID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stagingURL, withIntermediateDirectories: true)

        do {
            var items: [ShareBatchItem] = []
            for provider in providers {
                if let item = await stage(provider: provider, in: stagingURL) {
                    items.append(item)
                } else {
                    throw ShareStageError.cannotReadAttachment
                }
            }
            for text in fallbackTexts {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    items.append(ShareBatchItem(
                        id: UUID(),
                        kind: .text,
                        text: trimmed,
                        fileName: nil,
                        relativePath: nil,
                        mediaType: "text/plain"
                    ))
                }
            }
            guard !items.isEmpty else {
                throw ShareStageError.emptyContent
            }

            let batch = ShareBatch(id: batchID, createdAtUtc: Date(), items: items)
            let manifest = try FerryJSON.encoder().encode(batch)
            try manifest.write(
                to: SharedStaging.manifestURL(in: stagingURL),
                options: .atomic
            )

            let pendingRoot = SharedStaging.pendingRootURL(in: container)
            try FileManager.default.createDirectory(at: pendingRoot, withIntermediateDirectories: true)
            var excludedRoot = container
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("ShareStaging", isDirectory: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? excludedRoot.setResourceValues(values)
            let destination = pendingRoot.appendingPathComponent(batchID.uuidString, isDirectory: true)
            try FileManager.default.moveItem(at: stagingURL, to: destination)
            return batchID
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
            return ShareBatchItem(
                id: UUID(),
                kind: staged.kind,
                text: nil,
                fileName: staged.fileName,
                relativePath: staged.relativePath,
                mediaType: staged.mediaType
            )
        }

        if let urlType = identifiers.first(where: {
            guard let type = UTType($0) else {
                return false
            }
            return type.conforms(to: .url) && !type.conforms(to: .fileURL)
        }) {
            if let value = await loadItem(provider: provider, typeIdentifier: urlType) {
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
        }

        if let fileType = fileTypeIdentifier(in: identifiers),
           let staged = await loadFile(
               provider: provider,
               typeIdentifier: fileType,
               batchURL: batchURL
           ) {
            return ShareBatchItem(
                id: UUID(),
                kind: staged.kind,
                text: nil,
                fileName: staged.fileName,
                relativePath: staged.relativePath,
                mediaType: staged.mediaType
            )
        }

        if identifiers.contains(where: { UTType($0)?.conforms(to: .plainText) == true }) {
            if let text = await loadText(provider: provider), !text.isEmpty {
                return ShareBatchItem(
                    id: UUID(),
                    kind: .text,
                    text: text,
                    fileName: nil,
                    relativePath: nil,
                    mediaType: "text/plain"
                )
            }
        }
        return nil
    }

    private static func fileTypeIdentifier(in identifiers: [String]) -> String? {
        if let fileURL = identifiers.first(where: {
            UTType($0)?.conforms(to: .fileURL) == true
        }) {
            return fileURL
        }
        if let movie = identifiers.first(where: { UTType($0)?.conforms(to: .movie) == true }) {
            return movie
        }
        if let image = identifiers.first(where: { UTType($0)?.conforms(to: .image) == true }) {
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
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    continuation.resume(returning: nil)
                    return
                }
                do {
                    let access = url.startAccessingSecurityScopedResource()
                    defer {
                        if access {
                            url.stopAccessingSecurityScopedResource()
                        }
                    }
                    let sourceExtension = url.pathExtension
                    let typeExtension = providerType?.preferredFilenameExtension
                    let extensionName = (sourceExtension.isEmpty ? typeExtension : sourceExtension) ?? ""
                    let rawName = provider.suggestedName
                        ?? url.lastPathComponent
                    let baseName = FilenamePlanner.sanitized(rawName)
                    let fileName: String
                    if URL(fileURLWithPath: baseName).pathExtension.isEmpty, !extensionName.isEmpty {
                        fileName = "\(baseName).\(extensionName)"
                    } else {
                        fileName = baseName
                    }

                    let relativePath = "Files/\(UUID().uuidString)"
                        + (extensionName.isEmpty ? "" : ".\(extensionName)")
                    let destination = batchURL.appendingPathComponent(relativePath)
                    try FileManager.default.createDirectory(
                        at: destination.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try FileManager.default.copyItem(at: url, to: destination)
                    continuation.resume(returning: StagedShareFile(
                        relativePath: relativePath,
                        fileName: fileName,
                        mediaType: providerType?.preferredMIMEType ?? "application/octet-stream",
                        kind: kind
                    ))
                } catch {
                    continuation.resume(returning: nil)
                }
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
                let url = (item as? URL) ?? (item as? NSURL).map { $0 as URL }
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    continuation.resume(returning: nil)
                    return
                }
                do {
                    let access = url.startAccessingSecurityScopedResource()
                    defer {
                        if access {
                            url.stopAccessingSecurityScopedResource()
                        }
                    }
                    let fileType = UTType(filenameExtension: url.pathExtension)
                    let extensionName = url.pathExtension
                        .isEmpty ? (fileType?.preferredFilenameExtension ?? "") : url.pathExtension
                    let rawName = provider.suggestedName ?? url.lastPathComponent
                    let baseName = FilenamePlanner.sanitized(rawName)
                    let fileName = URL(fileURLWithPath: baseName).pathExtension.isEmpty
                        && !extensionName.isEmpty
                        ? "\(baseName).\(extensionName)"
                        : baseName
                    let relativePath = "Files/\(UUID().uuidString)"
                        + (extensionName.isEmpty ? "" : ".\(extensionName)")
                    let destination = batchURL.appendingPathComponent(relativePath)
                    try FileManager.default.createDirectory(
                        at: destination.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try FileManager.default.copyItem(at: url, to: destination)

                    let kind: ShareBatchItem.Kind
                    if fileType?.conforms(to: .movie) == true {
                        kind = .video
                    } else if fileType?.conforms(to: .image) == true {
                        kind = .image
                    } else {
                        kind = .file
                    }
                    continuation.resume(returning: StagedShareFile(
                        relativePath: relativePath,
                        fileName: fileName,
                        mediaType: fileType?.preferredMIMEType ?? "application/octet-stream",
                        kind: kind
                    ))
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func loadText(provider: NSItemProvider) async -> String? {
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
