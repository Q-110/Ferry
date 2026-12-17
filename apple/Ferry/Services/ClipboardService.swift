import CryptoKit
import FerryKit
import Foundation
import UIKit
import UniformTypeIdentifiers

struct ClipboardAssetPayload: Sendable {
    let assetId: String
    let mediaType: String
    let data: Data

    var representation: ClipboardRepresentation {
        ClipboardRepresentation(
            assetId: assetId,
            mediaType: mediaType,
            length: Int64(data.count),
            sha256: FileFingerprintBuilder.hex(SHA256.hash(data: data))
        )
    }
}

struct ClipboardExtraction: Sendable {
    var assets: [ClipboardAssetPayload] = []
    var files: [StagedFile] = []
}

enum ClipboardExtractor {
    static func extract(from providers: [NSItemProvider]) async throws -> ClipboardExtraction {
        var extraction = ClipboardExtraction()
        var seenAssetIDs = Set<String>()

        for provider in providers {
            let identifiers = provider.registeredTypeIdentifiers
            if let fileType = fileTypeIdentifier(in: identifiers) {
                if let staged = await stageFile(provider: provider, typeIdentifier: fileType) {
                    extraction.files.append(staged)
                }
                continue
            }
            var originalImageStaged = false
            if let imageType = originalImageTypeIdentifier(in: identifiers),
               let staged = await stageFile(
                   provider: provider,
                   typeIdentifier: imageType
               ) {
                extraction.files.append(staged)
                originalImageStaged = true
            }

            if identifiers.contains(where: { UTType($0)?.conforms(to: .plainText) == true }) {
                if let text = await loadPlainText(provider: provider, identifiers: identifiers) {
                    appendAsset(
                        ClipboardAssetPayload(
                            assetId: "text-plain",
                            mediaType: "text/plain",
                            data: Data(text.utf8)
                        ),
                        to: &extraction,
                        seen: &seenAssetIDs
                    )
                }
            }

            if identifiers.contains(where: { UTType($0)?.conforms(to: .html) == true }) {
                if let html = await loadStringRepresentation(
                    provider: provider,
                    identifiers: identifiers,
                    targetType: .html
                ), let data = html.data(using: .utf8) {
                    appendAsset(
                        ClipboardAssetPayload(
                            assetId: "text-html",
                            mediaType: "text/html",
                            data: data
                        ),
                        to: &extraction,
                        seen: &seenAssetIDs
                    )
                }
            }

            if identifiers.contains(where: { UTType($0)?.conforms(to: .rtf) == true }) {
                if let type = identifiers.first(where: { UTType($0)?.conforms(to: .rtf) == true }),
                   let data = await loadData(provider: provider, typeIdentifier: type) {
                    appendAsset(
                        ClipboardAssetPayload(
                            assetId: "text-rtf",
                            mediaType: "text/rtf",
                            data: data
                        ),
                        to: &extraction,
                        seen: &seenAssetIDs
                    )
                }
            }

            if !originalImageStaged,
               identifiers.contains(where: { UTType($0)?.conforms(to: .image) == true }) {
                if let png = await loadPNG(provider: provider, identifiers: identifiers) {
                    appendAsset(
                        ClipboardAssetPayload(
                            assetId: "image-png",
                            mediaType: "image/png",
                            data: png
                        ),
                        to: &extraction,
                        seen: &seenAssetIDs
                    )
                }
            }

            if !seenAssetIDs.contains("text-plain"),
               let urlType = identifiers.first(where: {
                   guard let type = UTType($0) else {
                       return false
                   }
                   return type.conforms(to: .url) && !type.conforms(to: .fileURL)
               }),
               let url = await loadURL(provider: provider, typeIdentifier: urlType) {
                appendAsset(
                    ClipboardAssetPayload(
                        assetId: "text-plain",
                        mediaType: "text/plain",
                        data: Data(url.absoluteString.utf8)
                    ),
                    to: &extraction,
                    seen: &seenAssetIDs
                )
            }
        }
        return extraction
    }

    private static func appendAsset(
        _ asset: ClipboardAssetPayload,
        to extraction: inout ClipboardExtraction,
        seen: inout Set<String>
    ) {
        guard !asset.data.isEmpty, seen.insert(asset.assetId).inserted else {
            return
        }
        extraction.assets.append(asset)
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
        return identifiers.first(where: { identifier in
            guard let type = UTType(identifier) else {
                return false
            }
            return type.conforms(to: .data)
                && !type.conforms(to: .text)
                && !type.conforms(to: .image)
                && !type.conforms(to: .url)
        })
    }

    private static func originalImageTypeIdentifier(
        in identifiers: [String]
    ) -> String? {
        let abstractIdentifiers: Set<String> = [
            UTType.item.identifier,
            UTType.data.identifier,
            UTType.image.identifier
        ]
        return identifiers.first { identifier in
            guard !abstractIdentifiers.contains(identifier),
                  let type = UTType(identifier) else {
                return false
            }
            return type.conforms(to: .image)
        }
    }

    private static func loadPlainText(
        provider: NSItemProvider,
        identifiers: [String]
    ) async -> String? {
        if let plain = identifiers.first(where: { UTType($0)?.conforms(to: .plainText) == true }),
           let data = await loadData(provider: provider, typeIdentifier: plain),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return await withCheckedContinuation { continuation in
            provider.loadObject(ofClass: NSString.self) { object, _ in
                continuation.resume(returning: object as? String)
            }
        }
    }

    private static func loadStringRepresentation(
        provider: NSItemProvider,
        identifiers: [String],
        targetType: UTType
    ) async -> String? {
        guard let type = identifiers.first(where: {
            UTType($0)?.conforms(to: targetType) == true
        }) else {
            return nil
        }
        if let data = await loadData(provider: provider, typeIdentifier: type) {
            return String(data: data, encoding: .utf8)
        }
        return await withCheckedContinuation { continuation in
            provider.loadObject(ofClass: NSString.self) { object, _ in
                continuation.resume(returning: object as? String)
            }
        }
    }

    private static func loadPNG(
        provider: NSItemProvider,
        identifiers: [String]
    ) async -> Data? {
        if let pngType = identifiers.first(where: { UTType($0)?.conforms(to: .png) == true }),
           let data = await loadData(provider: provider, typeIdentifier: pngType) {
            return data
        }
        guard let imageType = identifiers.first(where: {
            UTType($0)?.conforms(to: .image) == true
        }), let source = await loadData(provider: provider, typeIdentifier: imageType),
        let image = UIImage(data: source) else {
            return nil
        }
        return image.pngData()
    }

    private static func loadData(
        provider: NSItemProvider,
        typeIdentifier: String
    ) async -> Data? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }

    private static func loadURL(
        provider: NSItemProvider,
        typeIdentifier: String
    ) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: typeIdentifier) { item, _ in
                let url = (item as? URL)
                    ?? (item as? NSURL).map { $0 as URL }
                    ?? (item as? String).flatMap { URL(string: $0) }
                continuation.resume(returning: url)
            }
        }
    }

    private static func stageFile(
        provider: NSItemProvider,
        typeIdentifier: String
    ) async -> StagedFile? {
        try? AppPaths.ensureDirectories()
        if UTType(typeIdentifier)?.conforms(to: .fileURL) == true {
            return await stageFileURL(
                provider: provider,
                typeIdentifier: typeIdentifier
            )
        }

        let staged: StagedFile? = await withCheckedContinuation { (continuation: CheckedContinuation<StagedFile?, Never>) in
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
                    let name = suggestedFileName(
                        provider: provider,
                        sourceURL: url,
                        typeIdentifier: typeIdentifier
                    )
                    let access = url.startAccessingSecurityScopedResource()
                    defer {
                        if access {
                            url.stopAccessingSecurityScopedResource()
                        }
                    }
                    let size = try? url.resourceValues(forKeys: [.fileSizeKey])
                    if let fileSize = size?.fileSize {
                        try DeviceStorage.ensureSpace(
                            for: Int64(fileSize),
                            at: AppPaths.imports
                        )
                    }
                    let destination = try AppPaths.stagedImportURL(fileName: name)
                    do {
                        try FileManager.default.copyItem(at: url, to: destination)
                    } catch {
                        try? FileManager.default.removeItem(at: destination.deletingLastPathComponent())
                        throw error
                    }
                    let resourceValues = try? url.resourceValues(
                        forKeys: [.contentModificationDateKey]
                    )
                    let modified =
                        resourceValues?.contentModificationDate ?? Date()
                    continuation.resume(returning: StagedFile(
                        url: destination,
                        name: name,
                        mediaType: UTType(typeIdentifier)?.preferredMIMEType ?? "application/octet-stream",
                        lastModifiedUtc: modified
                    ))
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
        return staged
    }

    private static func stageFileURL(
        provider: NSItemProvider,
        typeIdentifier: String
    ) async -> StagedFile? {
        await withCheckedContinuation { (continuation: CheckedContinuation<StagedFile?, Never>) in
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
                let access = url.startAccessingSecurityScopedResource()
                defer {
                    if access {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                do {
                    let name = FilenamePlanner.sanitized(url.lastPathComponent)
                    let size = try? url.resourceValues(forKeys: [.fileSizeKey])
                    if let fileSize = size?.fileSize {
                        try DeviceStorage.ensureSpace(
                            for: Int64(fileSize),
                            at: AppPaths.imports
                        )
                    }
                    let destination = try AppPaths.stagedImportURL(fileName: name)
                    do {
                        try FileManager.default.copyItem(at: url, to: destination)
                    } catch {
                        try? FileManager.default.removeItem(at: destination.deletingLastPathComponent())
                        throw error
                    }
                    let resourceValues = try? url.resourceValues(
                        forKeys: [.contentModificationDateKey]
                    )
                    let modified =
                        resourceValues?.contentModificationDate ?? Date()
                    continuation.resume(returning: StagedFile(
                        url: destination,
                        name: name,
                        mediaType: FileStagingService.resolveMediaType(fileName: name),
                        lastModifiedUtc: modified
                    ))
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func suggestedFileName(
        provider: NSItemProvider,
        sourceURL: URL,
        typeIdentifier: String
    ) -> String {
        let proposed = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = (proposed?.isEmpty == false ? proposed! : sourceURL.lastPathComponent)
        let extensionName = UTType(typeIdentifier)?.preferredFilenameExtension
        let withExtension: String
        if URL(fileURLWithPath: raw).pathExtension.isEmpty, let extensionName {
            withExtension = "\(raw).\(extensionName)"
        } else {
            withExtension = raw
        }
        return FilenamePlanner.sanitized(withExtension)
    }
}

@MainActor
enum ClipboardApplyService {
    static func apply(snapshot: ClipboardSnapshot, assets: [String: Data]) throws {
        var item: [String: Any] = [:]
        for representation in snapshot.representations {
            guard let data = assets[representation.assetId] else {
                continue
            }
            switch representation.mediaType {
            case "text/plain":
                if let value = String(data: data, encoding: .utf8) {
                    item[UTType.plainText.identifier] = value
                }
            case "text/html":
                if let value = String(data: data, encoding: .utf8) {
                    item[UTType.html.identifier] = value
                }
            case "text/rtf":
                item[UTType.rtf.identifier] = data
            case "image/png":
                item[UTType.png.identifier] = data
            default:
                continue
            }
        }
        guard !item.isEmpty else {
            throw ClipboardApplyError.emptyContent
        }
        UIPasteboard.general.items = [item]
    }
}

enum ClipboardApplyError: LocalizedError {
    case emptyContent

    var errorDescription: String? {
        "剪贴板没有可写入的内容"
    }
}
