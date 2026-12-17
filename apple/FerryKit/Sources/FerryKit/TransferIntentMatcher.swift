import Foundation

public enum TransferIntentMatcher {
    public static func matches(
        transfer: FileTransfer,
        request: CreateFileRequest
    ) -> Bool {
        transfer.direction == request.direction
            && transfer.name == request.name
            && transfer.mediaType == request.mediaType
            && transfer.length == request.length
            && abs(
                transfer.lastModifiedUtc.timeIntervalSince(
                    request.lastModifiedUtc
                )
            ) <= 0.002
            && transfer.sha256.lowercased() == request.sha256.lowercased()
            && transfer.chunkSize == request.chunkSize
            && transfer.chunkHashes.map { $0.lowercased() }
                == request.chunkHashes.map { $0.lowercased() }
    }

    public static func findUnclaimedMatch(
        request: CreateFileRequest,
        serverTransfers: [FileTransfer],
        claimedTransferIDs: Set<UUID>,
        intentCreatedAtUtc: Date,
        knownServerID: UUID? = nil
    ) -> FileTransfer? {
        let matching = serverTransfers
            .filter { transfer in
                !claimedTransferIDs.contains(transfer.id)
                    && matches(transfer: transfer, request: request)
            }
        if let knownServerID {
            return matching.first { $0.id == knownServerID }
        }
        return matching
            .filter { transfer in
                (transfer.state == .uploading || transfer.state == .ready)
                    && transfer.createdAtUtc >= intentCreatedAtUtc
            }
            .sorted { lhs, rhs in
                if lhs.createdAtUtc == rhs.createdAtUtc {
                    return lhs.id.uuidString > rhs.id.uuidString
                }
                return lhs.createdAtUtc > rhs.createdAtUtc
            }
            .first
    }
}
