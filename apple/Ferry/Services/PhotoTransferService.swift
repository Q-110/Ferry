import CoreTransferable
import FerryKit
import Foundation
import Photos
import SwiftUI
import UniformTypeIdentifiers

struct OriginalPhotoFile: Transferable {
    let url: URL
    let fileName: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            try copy(received.file)
        }
        FileRepresentation(importedContentType: .movie) { received in
            try copy(received.file)
        }
        FileRepresentation(importedContentType: .data) { received in
            try copy(received.file)
        }
    }

    private static func copy(_ source: URL) throws -> OriginalPhotoFile {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FerryPhoto-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = FilenamePlanner.sanitized(source.lastPathComponent)
        let destination = directory.appendingPathComponent(name)
        let access = source.startAccessingSecurityScopedResource()
        defer {
            if access {
                source.stopAccessingSecurityScopedResource()
            }
        }
        try FileManager.default.copyItem(at: source, to: destination)
        return OriginalPhotoFile(url: destination, fileName: name)
    }
}

enum PhotoLibrarySaver {
    static func saveToPhotos(fileURL: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw PhotoSaveError.permissionDenied
        }
        let mediaType = FileStagingService.resolveMediaType(fileName: fileURL.lastPathComponent)
        let result: Void = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                if mediaType.hasPrefix("video/") {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
                } else {
                    PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: fileURL)
                }
            }, completionHandler: { success, error in
                if success {
                    continuation.resume(returning: Void())
                } else {
                    continuation.resume(throwing: error ?? PhotoSaveError.saveFailed)
                }
            })
        }
        _ = result
    }
}

enum PhotoSaveError: LocalizedError {
    case permissionDenied
    case saveFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未获得照片图库写入权限"
        case .saveFailed:
            return "保存到照片失败"
        }
    }
}
