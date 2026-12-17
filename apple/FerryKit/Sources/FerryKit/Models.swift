import Foundation

public enum PathKind: String, Codable, Sendable {
    case direct
    case derp
    case peerRelay
    case unknown
}

public struct PathInfo: Codable, Equatable, Sendable {
    public let kind: PathKind
    public let relay: String?
    public let checkedAtUtc: Date

    public init(kind: PathKind, relay: String?, checkedAtUtc: Date) {
        self.kind = kind
        self.relay = relay
        self.checkedAtUtc = checkedAtUtc
    }
}

public struct HealthResponse: Codable, Equatable, Sendable {
    public let status: String
    public let serverName: String
    public let version: String

    public init(status: String, serverName: String, version: String) {
        self.status = status
        self.serverName = serverName
        self.version = version
    }
}

public struct PairRequest: Codable, Equatable, Sendable {
    public let code: String
    public let deviceId: UUID
    public let deviceName: String

    public init(code: String, deviceId: UUID, deviceName: String) {
        self.code = code
        self.deviceId = deviceId
        self.deviceName = deviceName
    }
}

public struct PairResponse: Codable, Equatable, Sendable {
    public let token: String
    public let serverId: UUID
    public let serverName: String
    public let pairedAtUtc: Date

    public init(token: String, serverId: UUID, serverName: String, pairedAtUtc: Date) {
        self.token = token
        self.serverId = serverId
        self.serverName = serverName
        self.pairedAtUtc = pairedAtUtc
    }
}

public struct ApiError: Codable, Equatable, Error, Sendable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

public enum ClipboardOrigin: String, Codable, Sendable {
    case windows
    case iphone
}

public struct ClipboardRepresentation: Codable, Equatable, Sendable {
    public let assetId: String
    public let mediaType: String
    public let length: Int64
    public let sha256: String

    public init(assetId: String, mediaType: String, length: Int64, sha256: String) {
        self.assetId = assetId
        self.mediaType = mediaType
        self.length = length
        self.sha256 = sha256
    }
}

public struct CreateClipboardRequest: Codable, Equatable, Sendable {
    public let origin: ClipboardOrigin
    public let createdAtUtc: Date
    public let sourceFileName: String?
    public let representations: [ClipboardRepresentation]

    public init(
        origin: ClipboardOrigin,
        createdAtUtc: Date,
        sourceFileName: String?,
        representations: [ClipboardRepresentation]
    ) {
        self.origin = origin
        self.createdAtUtc = createdAtUtc
        self.sourceFileName = sourceFileName
        self.representations = representations
    }
}

public struct ClipboardSnapshot: Codable, Equatable, Sendable {
    public let id: UUID
    public let origin: ClipboardOrigin
    public let createdAtUtc: Date
    public let complete: Bool
    public let sourceFileName: String?
    public let representations: [ClipboardRepresentation]

    public init(
        id: UUID,
        origin: ClipboardOrigin,
        createdAtUtc: Date,
        complete: Bool,
        sourceFileName: String?,
        representations: [ClipboardRepresentation]
    ) {
        self.id = id
        self.origin = origin
        self.createdAtUtc = createdAtUtc
        self.complete = complete
        self.sourceFileName = sourceFileName
        self.representations = representations
    }
}

public struct ClipboardHistoryItem: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let origin: ClipboardOrigin
    public let createdAtUtc: Date
    public let complete: Bool
    public let sourceFileName: String?
    public let representations: [ClipboardRepresentation]
    public let previewText: String?

    public init(
        id: UUID,
        origin: ClipboardOrigin,
        createdAtUtc: Date,
        complete: Bool,
        sourceFileName: String?,
        representations: [ClipboardRepresentation],
        previewText: String?
    ) {
        self.id = id
        self.origin = origin
        self.createdAtUtc = createdAtUtc
        self.complete = complete
        self.sourceFileName = sourceFileName
        self.representations = representations
        self.previewText = previewText
    }
}

public struct ClipboardHistoryResponse: Codable, Equatable, Sendable {
    public let items: [ClipboardHistoryItem]

    public init(items: [ClipboardHistoryItem]) {
        self.items = items
    }
}

public enum EventType: String, Codable, Sendable {
    case clipboard
    case file
}

public struct Event: Codable, Equatable, Identifiable, Sendable {
    public let id: Int64
    public let type: EventType
    public let entityId: UUID
    public let createdAtUtc: Date

    public init(id: Int64, type: EventType, entityId: UUID, createdAtUtc: Date) {
        self.id = id
        self.type = type
        self.entityId = entityId
        self.createdAtUtc = createdAtUtc
    }
}

public struct EventsResponse: Codable, Equatable, Sendable {
    public let cursor: Int64
    public let events: [Event]

    public init(cursor: Int64, events: [Event]) {
        self.cursor = cursor
        self.events = events
    }
}

public enum TransferDirection: String, Codable, Sendable {
    case toWindows
    case toiPhone
}

public enum TransferState: String, Codable, Sendable {
    case uploading
    case ready
    case completed
    case canceled
    case failed
}

public struct CreateFileRequest: Codable, Equatable, Sendable {
    public let direction: TransferDirection
    public let name: String
    public let mediaType: String
    public let length: Int64
    public let lastModifiedUtc: Date
    public let sha256: String
    public let chunkSize: Int
    public let chunkHashes: [String]

    public init(
        direction: TransferDirection,
        name: String,
        mediaType: String,
        length: Int64,
        lastModifiedUtc: Date,
        sha256: String,
        chunkSize: Int,
        chunkHashes: [String]
    ) {
        self.direction = direction
        self.name = name
        self.mediaType = mediaType
        self.length = length
        self.lastModifiedUtc = lastModifiedUtc
        self.sha256 = sha256
        self.chunkSize = chunkSize
        self.chunkHashes = chunkHashes
    }
}

public struct FileTransfer: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let direction: TransferDirection
    public let state: TransferState
    public let name: String
    public let mediaType: String
    public let length: Int64
    public let lastModifiedUtc: Date
    public let sha256: String
    public let chunkSize: Int
    public let chunkHashes: [String]
    public let completedChunks: [Int]
    public let createdAtUtc: Date
    public let error: String?

    public init(
        id: UUID,
        direction: TransferDirection,
        state: TransferState,
        name: String,
        mediaType: String,
        length: Int64,
        lastModifiedUtc: Date,
        sha256: String,
        chunkSize: Int,
        chunkHashes: [String],
        completedChunks: [Int],
        createdAtUtc: Date,
        error: String?
    ) {
        self.id = id
        self.direction = direction
        self.state = state
        self.name = name
        self.mediaType = mediaType
        self.length = length
        self.lastModifiedUtc = lastModifiedUtc
        self.sha256 = sha256
        self.chunkSize = chunkSize
        self.chunkHashes = chunkHashes
        self.completedChunks = completedChunks
        self.createdAtUtc = createdAtUtc
        self.error = error
    }

    public var chunkCount: Int {
        chunkHashes.count
    }
}

public struct FileListResponse: Codable, Equatable, Sendable {
    public let transfers: [FileTransfer]

    public init(transfers: [FileTransfer]) {
        self.transfers = transfers
    }
}
