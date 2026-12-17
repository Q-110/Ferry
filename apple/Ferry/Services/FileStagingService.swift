import FerryKit
import Foundation
import UniformTypeIdentifiers

struct StagedFile: Sendable {
    let url: URL
    let name: String
    let mediaType: String
    let lastModifiedUtc: Date
}

enum FileStagingService {
    static func stage(
        sourceURL: URL,
        name: String? = nil,
        mediaType: String? = nil
    ) async throws -> StagedFile {
        try AppPaths.ensureDirectories()
        let source = sourceURL
        let fileName = FilenamePlanner.sanitized(
            name ?? source.lastPathComponent
        )

        let accessGranted = source.startAccessingSecurityScopedResource()
        defer {
            if accessGranted {
                source.stopAccessingSecurityScopedResource()
            }
        }
        let sourceSize = try? source.resourceValues(forKeys: [.fileSizeKey])
        if let fileSize = sourceSize?.fileSize {
            try DeviceStorage.ensureSpace(
                for: Int64(fileSize),
                at: AppPaths.imports
            )
        }
        let destination = try AppPaths.stagedImportURL(fileName: fileName)

        do {
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.copyItem(at: source, to: destination)
            }.value
        } catch {
            try? FileManager.default.removeItem(at: destination.deletingLastPathComponent())
            throw error
        }

        let values = try? source.resourceValues(forKeys: [.contentModificationDateKey])
        let modified = values?.contentModificationDate ?? Date()
        return StagedFile(
            url: destination,
            name: fileName,
            mediaType: mediaType ?? resolveMediaType(fileName: fileName),
            lastModifiedUtc: modified
        )
    }

    static func resolveMediaType(fileName: String) -> String {
        let extensionName = URL(fileURLWithPath: fileName).pathExtension
        if !extensionName.isEmpty,
           let type = UTType(filenameExtension: extensionName),
           let mediaType = type.preferredMIMEType {
            return mediaType
        }
        let lower = fileName.lowercased()
        if lower.hasSuffix(".heic") || lower.hasSuffix(".heif") {
            return "image/heic"
        }
        if lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") {
            return "image/jpeg"
        }
        if lower.hasSuffix(".png") {
            return "image/png"
        }
        if lower.hasSuffix(".mov") {
            return "video/quicktime"
        }
        if lower.hasSuffix(".mp4") {
            return "video/mp4"
        }
        if lower.hasSuffix(".pdf") {
            return "application/pdf"
        }
        return "application/octet-stream"
    }
}
