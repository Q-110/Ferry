import Foundation

/**
 * 收件目标的落盘阶段
 */
public enum ReceivedDeliveryState: String, Codable, Sendable {
    case planned
    case placed
}

/**
 * 收件目标名称与本地落盘状态
 */
public struct ReceivedDelivery: Codable, Equatable, Sendable {
    public let fileName: String
    public let state: ReceivedDeliveryState
    public let plannedAtUtc: Date
    public let deliveredAtUtc: Date?

    public init(
        fileName: String,
        state: ReceivedDeliveryState,
        plannedAtUtc: Date,
        deliveredAtUtc: Date?
    ) {
        self.fileName = fileName
        self.state = state
        self.plannedAtUtc = plannedAtUtc
        self.deliveredAtUtc = deliveredAtUtc
    }

    public init(
        fileName: String,
        deliveredAtUtc: Date
    ) {
        self.init(
            fileName: fileName,
            state: .placed,
            plannedAtUtc: deliveredAtUtc,
            deliveredAtUtc: deliveredAtUtc
        )
    }

    public init(
        fileName: String,
        plannedAtUtc: Date
    ) {
        self.init(
            fileName: fileName,
            state: .planned,
            plannedAtUtc: plannedAtUtc,
            deliveredAtUtc: nil
        )
    }

    public var isPlaced: Bool {
        state == .placed
    }

    public func placed(at deliveredAtUtc: Date) -> ReceivedDelivery {
        ReceivedDelivery(
            fileName: fileName,
            state: .placed,
            plannedAtUtc: plannedAtUtc,
            deliveredAtUtc: deliveredAtUtc
        )
    }

    private enum CodingKeys: String, CodingKey {
        case fileName
        case state
        case plannedAtUtc
        case deliveredAtUtc
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fileName = try container.decode(String.self, forKey: .fileName)
        let legacyDeliveredAt = try container.decodeIfPresent(
            Date.self,
            forKey: .deliveredAtUtc
        )
        state = try container.decodeIfPresent(
            ReceivedDeliveryState.self,
            forKey: .state
        ) ?? .placed
        plannedAtUtc = try container.decodeIfPresent(
            Date.self,
            forKey: .plannedAtUtc
        ) ?? legacyDeliveredAt ?? .distantPast
        deliveredAtUtc = legacyDeliveredAt
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fileName, forKey: .fileName)
        try container.encode(state, forKey: .state)
        try container.encode(plannedAtUtc, forKey: .plannedAtUtc)
        try container.encodeIfPresent(deliveredAtUtc, forKey: .deliveredAtUtc)
    }
}

/**
 * 收件落盘与完成确认的纯状态规则
 */
public enum ReceivedDeliveryPolicy {
    public enum Action: Equatable, Sendable {
        case downloadMissingChunks
        case planAndDeliver
        case assembleWithPlannedTarget
        case movePlannedAssembly
        case verifyPlannedTarget
        case acknowledgeDelivery
    }

    public static func requiresAcknowledgement(
        delivery: ReceivedDelivery?
    ) -> Bool {
        delivery?.isPlaced == true
    }

    public static func canRecover(
        delivery: ReceivedDelivery?,
        hasAssembledFile: Bool,
        hasDeliveryTarget: Bool
    ) -> Bool {
        delivery?.isPlaced == true
            || hasAssembledFile
            || hasDeliveryTarget
    }

    public static func shouldRemoveStaleCompleted(
        serverCompleted: Bool,
        hasAssembledFile: Bool,
        delivery: ReceivedDelivery?,
        hasDownloadedChunks: Bool
    ) -> Bool {
        serverCompleted
            && !hasAssembledFile
            && delivery == nil
            && !hasDownloadedChunks
    }

    public static func nextAction(
        delivery: ReceivedDelivery?,
        hasAssembledFile: Bool,
        hasDeliveryTarget: Bool,
        hasAllChunks: Bool
    ) -> Action {
        if let delivery {
            if delivery.isPlaced {
                return .acknowledgeDelivery
            }
            if hasDeliveryTarget {
                return .verifyPlannedTarget
            }
            if hasAssembledFile {
                return .movePlannedAssembly
            }
            if hasAllChunks {
                return .assembleWithPlannedTarget
            }
            return .downloadMissingChunks
        }
        if hasAssembledFile || hasAllChunks {
            return .planAndDeliver
        }
        return .downloadMissingChunks
    }
}

/**
 * 旧系统 Inbox 迁移的结果分类
 */
public enum ReceivedInboxMigrationResult: Equatable, Sendable {
    case noLegacyDirectory
    case completed(
        copied: [String],
        alreadyPresent: [String]
    )
    case incomplete(
        copied: [String],
        alreadyPresent: [String],
        failed: [String]
    )
    case unreadable
}

/**
 * 旧系统 Inbox 到 Ferry 自有 Received 目录的只读迁移
 */
public enum ReceivedInboxMigration {
    public static func copyRegularFiles(
        from legacyInbox: URL,
        to receivedInbox: URL,
        fileManager: FileManager = .default,
        copy: ((URL, URL) throws -> Void)? = nil
    ) -> ReceivedInboxMigrationResult {
        guard fileManager.fileExists(atPath: legacyInbox.path) else {
            return .noLegacyDirectory
        }
        let legacyItems: [URL]
        do {
            legacyItems = try fileManager.contentsOfDirectory(
                at: legacyInbox,
                includingPropertiesForKeys: [
                    .isRegularFileKey,
                    .isSymbolicLinkKey,
                    .fileSizeKey,
                    .contentModificationDateKey
                ],
                options: [.skipsHiddenFiles]
            )
        } catch {
            return .unreadable
        }
        do {
            if !fileManager.fileExists(atPath: receivedInbox.path) {
                try fileManager.createDirectory(
                    at: receivedInbox,
                    withIntermediateDirectories: true
                )
            }
        } catch {
            return .incomplete(
                copied: [],
                alreadyPresent: [],
                failed: legacyItems.map(\.lastPathComponent)
            )
        }

        var existingURLs =
            (try? fileManager.contentsOfDirectory(
                at: receivedInbox,
                includingPropertiesForKeys: [
                    .isRegularFileKey,
                    .fileSizeKey
                ],
                options: [.skipsHiddenFiles]
            )) ?? []
        var existingNames = Set(existingURLs.map(\.lastPathComponent))
        var copiedNames: [String] = []
        var alreadyPresentNames: [String] = []
        var failedNames: [String] = []
        let copyItem = copy ?? { source, destination in
            try fileManager.copyItem(at: source, to: destination)
        }

        for source in legacyItems.sorted(by: {
            $0.lastPathComponent < $1.lastPathComponent
        }) {
            let values = try? source.resourceValues(
                forKeys: [
                    .isRegularFileKey,
                    .isSymbolicLinkKey,
                    .fileSizeKey,
                    .contentModificationDateKey
                ]
            )
            guard
                values?.isRegularFile == true,
                values?.isSymbolicLink != true
            else {
                continue
            }
            let sourceName = FilenamePlanner.sanitized(
                source.lastPathComponent
            )
            guard
                let sourceSize = values?.fileSize,
                let sourceDigest = try? FileFingerprintBuilder.sha256(
                    fileAt: source
                )
            else {
                failedNames.append(sourceName)
                continue
            }

            var matchedName: String?
            for existing in existingURLs {
                guard
                    Self.isOriginalOrNumberedVariant(
                        existing.lastPathComponent,
                        of: sourceName
                    )
                else {
                    continue
                }
                let existingValues = try? existing.resourceValues(
                    forKeys: [.isRegularFileKey, .fileSizeKey]
                )
                guard
                    existingValues?.isRegularFile == true,
                    existingValues?.fileSize == sourceSize,
                    let existingDigest = try? FileFingerprintBuilder.sha256(
                        fileAt: existing
                    ),
                    existingDigest == sourceDigest
                else {
                    continue
                }
                matchedName = existing.lastPathComponent
                break
            }
            if let matchedName {
                alreadyPresentNames.append(matchedName)
                continue
            }

            let uniqueName = FilenamePlanner.uniqueName(
                sourceName,
                existing: existingNames
            )
            let destination = receivedInbox.appendingPathComponent(uniqueName)
            do {
                try copyItem(source, destination)
                if let modified = values?.contentModificationDate {
                    try? fileManager.setAttributes(
                        [.modificationDate: modified],
                        ofItemAtPath: destination.path
                    )
                }
                existingNames.insert(uniqueName)
                existingURLs.append(destination)
                copiedNames.append(uniqueName)
            } catch {
                try? fileManager.removeItem(at: destination)
                failedNames.append(sourceName)
            }
        }

        if failedNames.isEmpty {
            return .completed(
                copied: copiedNames,
                alreadyPresent: alreadyPresentNames
            )
        }
        return .incomplete(
            copied: copiedNames,
            alreadyPresent: alreadyPresentNames,
            failed: failedNames
        )
    }

    private static func isOriginalOrNumberedVariant(
        _ candidate: String,
        of original: String
    ) -> Bool {
        if candidate == original {
            return true
        }
        let originalParts = splitExtension(original)
        let candidateParts = splitExtension(candidate)
        guard candidateParts.suffix == originalParts.suffix else {
            return false
        }
        let prefix = originalParts.stem + " ("
        guard
            candidateParts.stem.hasPrefix(prefix),
            candidateParts.stem.hasSuffix(")")
        else {
            return false
        }
        let number = candidateParts.stem.dropFirst(prefix.count).dropLast()
        return !number.isEmpty && number.allSatisfy { $0.isNumber }
    }

    private static func splitExtension(
        _ name: String
    ) -> (stem: String, suffix: String) {
        guard
            let dotIndex = name.lastIndex(of: "."),
            dotIndex != name.startIndex
        else {
            return (name, "")
        }
        return (
            String(name[..<dotIndex]),
            String(name[dotIndex...])
        )
    }
}
