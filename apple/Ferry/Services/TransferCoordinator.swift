import Combine
import FerryKit
import Foundation

enum TransferOperationError: LocalizedError {
    case missingClient
    case sourceUnavailable
    case relayPending
    case relayDenied
    case invalidState

    var errorDescription: String? {
        switch self {
        case .missingClient:
            return "尚未配对"
        case .sourceUnavailable:
            return "原始文件已不可用"
        case .relayPending:
            return "等待中继许可"
        case .relayDenied:
            return "未允许中继"
        case .invalidState:
            return "传输状态无效"
        }
    }
}

@MainActor
final class TransferCoordinator: ObservableObject {
    @Published private(set) var transfers: [FileTransfer] = []
    @Published private(set) var progress: [UUID: Double] = [:]
    @Published private(set) var inboxRevision = UUID()

    var onRelayConsent: (() async -> Bool)?
    var onTransferCompleted: ((String, Bool) -> Void)?
    var isForeground = false

    private var client: FerryAPIClient?
    private var baseURL: URL?
    private var token: String?
    private var records: [UUID: LocalTransferRecord] = [:]
    private var pendingIntents: [UUID: PendingUploadIntent] = [:]
    private var inFlightIntentIDs = Set<UUID>()
    private var isReconcilingIntents = false
    private var serverTransfers: [UUID: FileTransfer] = [:]
    private var activeProgress: [String: Double] = [:]
    private var activeTasks: [String: ChunkTaskDescriptor] = [:]
    private var preparingKeys = Set<String>()
    private var pendingRelayIDs = Set<UUID>()
    private var storageBlockedIDs = Set<UUID>()
    private var finishingIDs = Set<UUID>()
    private var cancelingIDs = Set<UUID>()
    private var isScheduling = false
    private var scheduleRequested = false
    private var presentingRelay = false
    private var didLoadRecords = false
    private var isShuttingDown = false
    private var sessionReady = false
    private var readinessWaiters: [CheckedContinuation<Void, Never>] = []

    init() {
        BackgroundTransferManager.shared.setOutcomeHandler { [weak self] outcome in
            Task { @MainActor in
                guard let self else {
                    return
                }
                await self.waitForSessionReadiness()
                if self.isShuttingDown
                    || self.cancelingIDs.contains(outcome.descriptor.transferID) {
                    return
                }
                await self.handleOutcome(outcome)
            }
        }
        BackgroundTransferManager.shared.setProgressHandler { [weak self] key, sent, expected in
            Task { @MainActor in
                self?.updateProgress(key: key, sent: sent, expected: expected)
            }
        }
    }

    func configure(client: FerryAPIClient, baseURL: URL, token: String) async throws {
        sessionReady = false
        BackgroundTransferManager.shared.closeBackgroundProcessingGate()
        BackgroundTransferManager.shared.allowNewTasks()
        self.client = client
        self.baseURL = baseURL
        self.token = token
        if !didLoadRecords {
            records = TransferStorage.loadRecords()
            pendingIntents = TransferStorage.loadIntents()
            didLoadRecords = true
        }
        StagingCleanupService.cleanup(records: records, intents: pendingIntents)
        _ = await BackgroundTransferManager.shared.loadExistingTasks()
        do {
            try await refresh()
        } catch {
            markSessionReady()
            BackgroundTransferManager.shared.markBackgroundProcessingReady()
            BackgroundTransferManager.shared.openBackgroundProcessingGate()
            throw error
        }
        markSessionReady()
        BackgroundTransferManager.shared.markBackgroundProcessingReady()
        BackgroundTransferManager.shared.openBackgroundProcessingGate()
    }

    func prepareWithoutCredentials() async {
        sessionReady = false
        BackgroundTransferManager.shared.closeBackgroundProcessingGate()
        if !didLoadRecords {
            records = TransferStorage.loadRecords()
            pendingIntents = TransferStorage.loadIntents()
            didLoadRecords = true
        }
        _ = await BackgroundTransferManager.shared.loadExistingTasks()
        markSessionReady()
        BackgroundTransferManager.shared.markBackgroundProcessingReady()
        BackgroundTransferManager.shared.openBackgroundProcessingGate()
    }

    func reset() async {
        sessionReady = false
        BackgroundTransferManager.shared.closeBackgroundProcessingGate()
        isShuttingDown = true
        cancelingIDs.formUnion(records.keys)
        cancelingIDs.formUnion(pendingIntents.keys)
        await BackgroundTransferManager.shared.cancelAllAndWait()
        for record in records.values {
            TransferStorage.cleanup(
                transferID: record.transfer.id,
                sourceIntentID: record.sourceIntentID
            )
        }
        for intentID in pendingIntents.keys {
            TransferStorage.cleanupIntent(id: intentID)
        }
        StagingCleanupService.cleanup(records: [:], intents: [:])
        records.removeAll()
        pendingIntents.removeAll()
        serverTransfers.removeAll()
        activeProgress.removeAll()
        activeTasks.removeAll()
        preparingKeys.removeAll()
        pendingRelayIDs.removeAll()
        storageBlockedIDs.removeAll()
        finishingIDs.removeAll()
        cancelingIDs.removeAll()
        inFlightIntentIDs.removeAll()
        transfers = []
        progress = [:]
        TransferStorage.saveRecords([:])
        TransferStorage.saveIntents([:])
        client = nil
        baseURL = nil
        token = nil
        didLoadRecords = true
        isShuttingDown = false
        markSessionReady()
        BackgroundTransferManager.shared.markBackgroundProcessingReady()
        BackgroundTransferManager.shared.openBackgroundProcessingGate()
    }

    private func waitForSessionReadiness() async {
        if sessionReady {
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if sessionReady {
                continuation.resume()
            } else {
                readinessWaiters.append(continuation)
            }
        }
    }

    private func markSessionReady() {
        sessionReady = true
        let waiters = readinessWaiters
        readinessWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func shouldRetainIntent(after error: Error) -> Bool {
        if error is URLError {
            return true
        }
        if let operationError = error as? TransferOperationError {
            switch operationError {
            case .relayPending, .invalidState:
                return true
            default:
                return false
            }
        }
        guard let apiError = error as? FerryAPIError else {
            return false
        }
        switch apiError {
        case .relayRequired, .invalidResponse:
            return true
        case let .http(status, _, _):
            return (status >= 500 && status != 507)
                || status == 408
                || status == 429
        case .unauthorized, .missingCredentials:
            return false
        }
    }

    private func adopt(
        intent: PendingUploadIntent,
        transfer: FileTransfer
    ) -> Bool {
        guard
            transfer.state == .uploading
                || transfer.state == .ready
                || transfer.state == .completed,
            TransferIntentMatcher.matches(
                transfer: transfer,
                request: intent.request
            )
        else {
            return false
        }
        let record = LocalTransferRecord(
            transfer: transfer,
            sourceFileName: intent.request.name,
            sourceIntentID: intent.id,
            allowRelay: intent.allowRelay,
            error: nil
        )
        let previous = records[transfer.id]
        records[transfer.id] = record
        do {
            try TransferStorage.writeRecords(records)
        } catch {
            if let previous {
                records[transfer.id] = previous
            } else {
                records.removeValue(forKey: transfer.id)
            }
            return false
        }
        pendingIntents.removeValue(forKey: intent.id)
        TransferStorage.saveIntents(pendingIntents)
        serverTransfers[transfer.id] = transfer
        publish()
        return true
    }

    private func removeIntent(id: UUID, deleteDirectory: Bool) {
        pendingIntents.removeValue(forKey: id)
        TransferStorage.saveIntents(pendingIntents)
        if deleteDirectory {
            TransferStorage.cleanupIntent(id: id)
        }
    }

    private func isIntentExpired(_ intent: PendingUploadIntent) -> Bool {
        Date().timeIntervalSince(intent.createdAtUtc) >= SharedStaging.retentionInterval
    }

    private func reconcilePendingIntents() async {
        guard let client,
              !isReconcilingIntents,
              !isShuttingDown,
              token != nil else {
            return
        }
        isReconcilingIntents = true
        defer {
            isReconcilingIntents = false
        }
        let intents = pendingIntents.values.sorted {
            $0.createdAtUtc < $1.createdAtUtc
        }
        var claimed = Set(records.keys)

        for intent in intents {
            guard !isShuttingDown, token != nil else {
                return
            }
            guard !inFlightIntentIDs.contains(intent.id) else {
                continue
            }
            if let record = records.values.first(where: {
                $0.sourceIntentID == intent.id
            }) {
                removeIntent(id: intent.id, deleteDirectory: false)
                if record.transfer.state != .completed,
                   let sourceURL = TransferStorage.sourceFile(for: record),
                   !FileManager.default.fileExists(atPath: sourceURL.path) {
                    _ = try? await client.cancelFile(id: record.transfer.id)
                    TransferStorage.cleanup(
                        transferID: record.transfer.id,
                        sourceIntentID: record.sourceIntentID
                    )
                    records.removeValue(forKey: record.transfer.id)
                    saveRecords()
                    publish()
                }
                continue
            }
            let sourceURL = TransferStorage.sourceFile(for: intent)
            guard FileManager.default.fileExists(atPath: sourceURL.path) else {
                var orphanServerID = intent.knownServerID
                if orphanServerID == nil {
                    orphanServerID = TransferIntentMatcher.findUnclaimedMatch(
                        request: intent.request,
                        serverTransfers: Array(serverTransfers.values),
                        claimedTransferIDs: claimed,
                        intentCreatedAtUtc: intent.createdAtUtc,
                        knownServerID: intent.knownServerID
                    )?.id
                }
                if let orphanServerID {
                    _ = try? await client.cancelFile(id: orphanServerID)
                }
                removeIntent(id: intent.id, deleteDirectory: true)
                continue
            }

            var matched: FileTransfer?
            var knownMismatch = false
            if let knownServerID = intent.knownServerID,
               claimed.contains(knownServerID) {
                removeIntent(id: intent.id, deleteDirectory: true)
                continue
            }
            if let knownServerID = intent.knownServerID,
               let server = serverTransfers[knownServerID] {
                if TransferIntentMatcher.matches(
                    transfer: server,
                    request: intent.request
                ) {
                    matched = server
                } else {
                    knownMismatch = true
                }
            }
            if matched == nil, !knownMismatch {
                matched = TransferIntentMatcher.findUnclaimedMatch(
                    request: intent.request,
                    serverTransfers: Array(serverTransfers.values),
                    claimedTransferIDs: claimed,
                    intentCreatedAtUtc: intent.createdAtUtc,
                    knownServerID: intent.knownServerID
                )
            }

            if let matched {
                if matched.state == .canceled || matched.state == .failed {
                    removeIntent(id: intent.id, deleteDirectory: true)
                    continue
                }
                claimed.insert(matched.id)
                if !adopt(intent: intent, transfer: matched), isIntentExpired(intent) {
                    _ = try? await client.cancelFile(id: matched.id)
                    removeIntent(id: intent.id, deleteDirectory: true)
                }
                continue
            }

            if knownMismatch {
                if isIntentExpired(intent), let knownServerID = intent.knownServerID {
                    _ = try? await client.cancelFile(id: knownServerID)
                    removeIntent(id: intent.id, deleteDirectory: true)
                }
                continue
            }

            do {
                let created = try await withRelayConsent(
                    transferID: nil,
                    alreadyAllowed: intent.allowRelay
                ) { allowRelay in
                    try await client.createFile(
                        intent.request,
                        allowRelay: allowRelay
                    )
                }
                guard !isShuttingDown, token != nil else {
                    _ = try? await client.cancelFile(id: created.value.id)
                    removeIntent(id: intent.id, deleteDirectory: true)
                    return
                }
                var updated = intent
                updated.allowRelay = created.allowRelay
                updated.knownServerID = created.value.id
                pendingIntents[intent.id] = updated
                try? TransferStorage.writeIntents(pendingIntents)
                claimed.insert(created.value.id)
                _ = adopt(intent: updated, transfer: created.value)
            } catch TransferOperationError.relayDenied {
                removeIntent(id: intent.id, deleteDirectory: true)
            } catch {
                if isIntentExpired(intent) {
                    if let knownServerID = intent.knownServerID {
                        _ = try? await client.cancelFile(id: knownServerID)
                    }
                    removeIntent(id: intent.id, deleteDirectory: true)
                } else if !shouldRetainIntent(after: error) {
                    removeIntent(id: intent.id, deleteDirectory: true)
                }
            }
        }
    }

    func refresh() async throws {
        guard let client else {
            throw TransferOperationError.missingClient
        }
        let list = try await client.listFiles()
        guard !isShuttingDown, token != nil else {
            return
        }
        serverTransfers = Dictionary(uniqueKeysWithValues: list.transfers.map { ($0.id, $0) })

        for transfer in list.transfers {
            if records[transfer.id] != nil {
                records[transfer.id]?.transfer = transfer
            } else if !Self.isTerminal(transfer.state), transfer.direction == .toiPhone {
                records[transfer.id] = LocalTransferRecord(
                    transfer: transfer,
                    sourceFileName: nil,
                    allowRelay: false,
                    error: nil
                )
            }
        }
        let acknowledgedDeliveryIDs = records.values
            .filter {
                $0.delivery?.isPlaced == true &&
                $0.transfer.state == .completed
            }
            .map { $0.transfer.id }
        for transferID in acknowledgedDeliveryIDs {
            storageBlockedIDs.remove(transferID)
            pendingRelayIDs.remove(transferID)
            if let record = records.removeValue(forKey: transferID) {
                TransferStorage.cleanup(
                    transferID: transferID,
                    sourceIntentID: record.sourceIntentID
                )
            }
        }
        for transfer in list.transfers where transfer.state == .canceled {
            storageBlockedIDs.remove(transfer.id)
            pendingRelayIDs.remove(transfer.id)
            if let record = records.removeValue(forKey: transfer.id) {
                TransferStorage.cleanup(
                    transferID: transfer.id,
                    sourceIntentID: record.sourceIntentID
                )
            }
        }
        let staleCompleted = records.values.filter { record in
            guard record.transfer.direction == .toiPhone else {
                return false
            }
            return ReceivedDeliveryPolicy.shouldRemoveStaleCompleted(
                serverCompleted: record.transfer.state == .completed,
                hasAssembledFile: hasAssembledFile(record.transfer.id),
                delivery: record.delivery,
                hasDownloadedChunks: !TransferStorage.downloadedChunkIndices(
                    transferID: record.transfer.id,
                    chunkCount: record.transfer.chunkCount
                ).isEmpty
            )
        }.map { $0.transfer.id }
        for transferID in staleCompleted {
            if let record = records.removeValue(forKey: transferID) {
                storageBlockedIDs.remove(transferID)
                TransferStorage.cleanup(
                    transferID: transferID,
                    sourceIntentID: record.sourceIntentID
                )
            }
        }
        let serverIDs = Set(list.transfers.map(\.id))
        let missingRecordIDs = records.values
            .filter { !serverIDs.contains($0.transfer.id) }
            .map { $0.transfer.id }
        for transferID in missingRecordIDs {
            cancelingIDs.insert(transferID)
            await BackgroundTransferManager.shared.cancelTransferAndWait(
                id: transferID
            )
            pendingRelayIDs.remove(transferID)
            storageBlockedIDs.remove(transferID)
            activeTasks = activeTasks.filter {
                $0.value.transferID != transferID
            }
            activeProgress = activeProgress.filter {
                !$0.key.contains(transferID.uuidString)
            }
            if let record = records.removeValue(forKey: transferID) {
                TransferStorage.cleanup(
                    transferID: transferID,
                    sourceIntentID: record.sourceIntentID
                )
            }
            cancelingIDs.remove(transferID)
        }

        await reconcilePendingIntents()
        guard !isShuttingDown, token != nil else {
            return
        }
        preflightIncomingTransfers()
        saveRecords()
        publish()
        await finishReadyRecords()
        await scheduleAvailable()
    }

    func send(stagedFile: StagedFile) async throws {
        guard let client, baseURL != nil, token != nil else {
            TransferStorage.cleanupImport(staged: stagedFile)
            throw TransferOperationError.missingClient
        }
        let fingerprint: FileFingerprint
        do {
            fingerprint = try await Task.detached(priority: .userInitiated) {
                try FileFingerprintBuilder.fingerprint(fileAt: stagedFile.url)
            }.value
        } catch {
            TransferStorage.cleanupImport(staged: stagedFile)
            throw error
        }
        guard !isShuttingDown, token != nil else {
            TransferStorage.cleanupImport(staged: stagedFile)
            throw TransferOperationError.missingClient
        }
        let request = CreateFileRequest(
            direction: .toWindows,
            name: stagedFile.name,
            mediaType: stagedFile.mediaType,
            length: fingerprint.length,
            lastModifiedUtc: stagedFile.lastModifiedUtc,
            sha256: fingerprint.sha256,
            chunkSize: fingerprint.chunkSize,
            chunkHashes: fingerprint.chunkHashes
        )
        let intentID = UUID()
        let sourceDirectory = AppPaths.uploadIntentSourceDirectory(intentID)
        let destination = sourceDirectory.appendingPathComponent(stagedFile.name)
        do {
            try FileManager.default.createDirectory(
                at: sourceDirectory,
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: stagedFile.url, to: destination)
            TransferStorage.cleanupImport(staged: stagedFile)
        } catch {
            TransferStorage.cleanupImport(staged: stagedFile)
            TransferStorage.cleanupIntent(id: intentID)
            throw error
        }

        var intent = PendingUploadIntent(
            id: intentID,
            request: request,
            allowRelay: false,
            knownServerID: nil,
            createdAtUtc: Date()
        )
        pendingIntents[intentID] = intent
        do {
            try TransferStorage.writeIntents(pendingIntents)
        } catch {
            pendingIntents.removeValue(forKey: intentID)
            TransferStorage.cleanupIntent(id: intentID)
            throw error
        }

        inFlightIntentIDs.insert(intentID)
        defer {
            inFlightIntentIDs.remove(intentID)
        }
        do {
            let created = try await withRelayConsent(transferID: nil) { allowRelay in
                try await client.createFile(request, allowRelay: allowRelay)
            }
            guard !isShuttingDown, token != nil else {
                _ = try? await client.cancelFile(id: created.value.id)
                throw TransferOperationError.missingClient
            }
            intent.allowRelay = created.allowRelay
            intent.knownServerID = created.value.id
            pendingIntents[intentID] = intent
            try? TransferStorage.writeIntents(pendingIntents)
            guard adopt(intent: intent, transfer: created.value) else {
                throw TransferOperationError.invalidState
            }
        } catch {
            if !shouldRetainIntent(after: error) {
                pendingIntents.removeValue(forKey: intentID)
                TransferStorage.saveIntents(pendingIntents)
                TransferStorage.cleanupIntent(id: intentID)
            }
            throw error
        }

        await finishReadyRecords()
        await scheduleAvailable()
    }

    func retry(transferID: UUID) async {
        guard records[transferID] != nil else {
            return
        }
        pendingRelayIDs.remove(transferID)
        records[transferID]?.error = nil
        preflightIncomingTransfers()
        saveRecords()
        publish()
        await finishReadyRecords()
        await scheduleAvailable()
    }

    func cancel(transferID: UUID) async {
        if records[transferID]?.delivery?.isPlaced == true {
            return
        }
        cancelingIDs.insert(transferID)
        let sourceIntentID = records[transferID]?.sourceIntentID
        await BackgroundTransferManager.shared.cancelTransferAndWait(id: transferID)
        pendingRelayIDs.remove(transferID)
        storageBlockedIDs.remove(transferID)
        activeTasks = activeTasks.filter { $0.value.transferID != transferID }
        activeProgress = activeProgress.filter { !$0.key.contains(transferID.uuidString) }
        TransferStorage.cleanup(
            transferID: transferID,
            sourceIntentID: sourceIntentID
        )
        records.removeValue(forKey: transferID)
        if let current = serverTransfers[transferID] {
            serverTransfers[transferID] = Self.updated(
                current,
                state: .canceled,
                completedChunks: current.completedChunks,
                error: nil
            )
        }
        saveRecords()
        publish()
        cancelingIDs.remove(transferID)
        if let client {
            _ = try? await client.cancelFile(id: transferID, timeout: 5)
        }
        preflightIncomingTransfers()
        await finishReadyRecords()
        await scheduleAvailable()
    }

    func setForeground(_ foreground: Bool) async {
        isForeground = foreground
        if foreground {
            var clearedRelayDenial = false
            for (transferID, record) in records {
                guard
                    record.error == TransferOperationError.relayDenied.localizedDescription,
                    ReceivedDeliveryPolicy.canRecover(
                        delivery: record.delivery,
                        hasAssembledFile: hasAssembledFile(transferID),
                        hasDeliveryTarget: hasDeliveryTarget(
                            record.delivery
                        )
                    )
                else {
                    continue
                }
                records[transferID]?.error = nil
                clearedRelayDenial = true
            }
            if clearedRelayDenial {
                saveRecords()
                publish()
            }
            await presentPendingRelayIfNeeded()
            if !pendingIntents.isEmpty {
                await reconcilePendingIntents()
                preflightIncomingTransfers()
                saveRecords()
                publish()
            }
            await finishReadyRecords()
            await scheduleAvailable()
        }
    }

    func reconcilePendingUploadsIfNeeded() async {
        guard !pendingIntents.isEmpty, !isShuttingDown, token != nil else {
            return
        }
        do {
            try await refresh()
        } catch {
            return
        }
    }

    func presentPendingRelayIfNeeded() async {
        guard isForeground, !presentingRelay, let onRelayConsent else {
            return
        }
        presentingRelay = true
        defer {
            presentingRelay = false
        }

        while let transferID = pendingRelayIDs.first {
            guard records[transferID] != nil else {
                pendingRelayIDs.remove(transferID)
                continue
            }
            let allowed = await onRelayConsent()
            pendingRelayIDs.remove(transferID)
            if allowed {
                records[transferID]?.allowRelay = true
                records[transferID]?.error = nil
                saveRecords()
                publish()
                await finishReadyRecords()
                await scheduleAvailable()
            } else {
                records[transferID]?.error = TransferOperationError.relayDenied.localizedDescription
                saveRecords()
                publish()
            }
        }
    }

    private func scheduleAvailable() async {
        if isScheduling {
            scheduleRequested = true
            return
        }
        guard client != nil, baseURL != nil, token != nil else {
            return
        }

        isScheduling = true
        _ = await BackgroundTransferManager.shared.loadExistingTasks()

        while (BackgroundTransferManager.shared.activeKeys.count + preparingKeys.count)
            < ChunkPlanner.maxConcurrentChunks {
            guard let candidate = nextCandidate() else {
                break
            }
            await schedule(
                record: candidate.record,
                chunkIndex: candidate.index
            )
        }

        isScheduling = false
        if scheduleRequested {
            scheduleRequested = false
            await scheduleAvailable()
        }
    }

    private func nextCandidate() -> (record: LocalTransferRecord, index: Int)? {
        let active = BackgroundTransferManager.shared.activeKeys.union(preparingKeys)
        let sortedRecords = records.values.sorted {
            $0.transfer.createdAtUtc < $1.transfer.createdAtUtc
        }
        for record in sortedRecords {
            let transferID = record.transfer.id
            guard record.delivery?.isPlaced != true,
                  !hasDeliveryTarget(record.delivery),
                  record.error == nil,
                  record.transfer.state == .uploading || record.transfer.state == .ready,
                  !pendingRelayIDs.contains(transferID) else {
                continue
            }
            let ranges = (try? ChunkPlanner.ranges(
                length: record.transfer.length,
                chunkSize: record.transfer.chunkSize
            )) ?? []
            let completed: Set<Int>
            if record.transfer.direction == .toWindows {
                completed = Set(record.transfer.completedChunks)
            } else {
                if hasAssembledFile(transferID) {
                    continue
                }
                completed = TransferStorage.downloadedChunkIndices(
                    transferID: transferID,
                    chunkCount: ranges.count
                )
            }
            for range in ranges where !completed.contains(range.index) {
                let key = ChunkTaskDescriptor(
                    direction: record.transfer.direction,
                    transferID: transferID,
                    chunkIndex: range.index
                ).key
                if !active.contains(key) {
                    return (record, range.index)
                }
            }
        }
        return nil
    }

    private func schedule(record: LocalTransferRecord, chunkIndex: Int) async {
        guard let baseURL, let token else {
            return
        }
        let descriptor = ChunkTaskDescriptor(
            direction: record.transfer.direction,
            transferID: record.transfer.id,
            chunkIndex: chunkIndex
        )
        do {
            let request = try makeChunkRequest(
                baseURL: baseURL,
                token: token,
                record: record,
                chunkIndex: chunkIndex
            )
            if record.transfer.direction == .toWindows {
                guard let sourceURL = TransferStorage.sourceFile(for: record) else {
                    setError(record.transfer.id, TransferOperationError.sourceUnavailable.localizedDescription)
                    return
                }
                guard FileManager.default.fileExists(atPath: sourceURL.path) else {
                    setError(record.transfer.id, TransferOperationError.sourceUnavailable.localizedDescription)
                    return
                }
                let ranges = try ChunkPlanner.ranges(
                    length: record.transfer.length,
                    chunkSize: record.transfer.chunkSize
                )
                guard chunkIndex < ranges.count else {
                    throw TransferOperationError.invalidState
                }
                preparingKeys.insert(descriptor.key)
                defer {
                    preparingKeys.remove(descriptor.key)
                }
                let chunkURL = AppPaths.chunkFile(record.transfer.id, index: chunkIndex)
                let range = ranges[chunkIndex]
                let expectedHash = record.transfer.chunkHashes[chunkIndex]
                try await Task.detached(priority: .userInitiated) {
                    try FileFingerprintBuilder.writeChunk(
                        from: sourceURL,
                        range: range,
                        expectedSHA256: expectedHash,
                        to: chunkURL
                    )
                }.value
                guard !isShuttingDown,
                      !cancelingIDs.contains(record.transfer.id),
                      records[record.transfer.id] != nil else {
                    try? FileManager.default.removeItem(at: chunkURL)
                    if records[record.transfer.id] == nil {
                        TransferStorage.cleanup(
                            transferID: record.transfer.id,
                            sourceIntentID: record.sourceIntentID
                        )
                    }
                    return
                }
                if BackgroundTransferManager.shared.scheduleUpload(
                    request: request,
                    fromFile: chunkURL,
                    descriptor: descriptor
                ) {
                    activeTasks[descriptor.key] = descriptor
                }
            } else if BackgroundTransferManager.shared.scheduleDownload(
                request: request,
                descriptor: descriptor
            ) {
                activeTasks[descriptor.key] = descriptor
            }
        } catch {
            if isShuttingDown
                || cancelingIDs.contains(record.transfer.id)
                || records[record.transfer.id] == nil {
                TransferStorage.cleanup(
                    transferID: record.transfer.id,
                    sourceIntentID: record.sourceIntentID
                )
            } else {
                setError(record.transfer.id, error.localizedDescription)
            }
        }
    }

    private func makeChunkRequest(
        baseURL: URL,
        token: String,
        record: LocalTransferRecord,
        chunkIndex: Int
    ) throws -> URLRequest {
        let transfer = record.transfer
        let isUpload = transfer.direction == .toWindows
        return try FerryRequestFactory.makeRequest(
            baseURL: baseURL,
            token: token,
            path: "files/\(transfer.id.uuidString)/chunks/\(chunkIndex)",
            method: isUpload ? "PUT" : "GET",
            query: FerryRequestFactory.allowRelayQuery(record.allowRelay),
            accept: isUpload ? "application/json" : "application/octet-stream",
            contentType: isUpload ? "application/octet-stream" : nil,
            timeout: 3_600
        )
    }

    private func handleOutcome(_ outcome: ChunkTaskOutcome) async {
        activeTasks.removeValue(forKey: outcome.descriptor.key)
        activeProgress.removeValue(forKey: outcome.descriptor.key)
        _ = await BackgroundTransferManager.shared.loadExistingTasks()
        let transferID = outcome.descriptor.transferID
        guard !isShuttingDown, !cancelingIDs.contains(transferID) else {
            return
        }
        guard records[transferID] != nil else {
            scheduleRequested = true
            await scheduleAvailable()
            return
        }

        if outcome.success {
            if outcome.descriptor.direction == .toWindows {
                let chunkURL = AppPaths.chunkFile(
                    transferID,
                    index: outcome.descriptor.chunkIndex
                )
                try? FileManager.default.removeItem(at: chunkURL)
                await refreshSingleTransfer(transferID)
            } else {
                guard let record = records[transferID] else {
                    return
                }
                if isShuttingDown || cancelingIDs.contains(transferID) {
                    TransferStorage.cleanup(
                        transferID: transferID,
                        sourceIntentID: record.sourceIntentID
                    )
                    return
                }
                let validated = await installDownloadedChunk(
                    record: record,
                    chunkIndex: outcome.descriptor.chunkIndex
                )
                if isShuttingDown
                    || cancelingIDs.contains(transferID)
                    || records[transferID] == nil {
                    if let sourceIntentID = record.sourceIntentID {
                        TransferStorage.cleanup(
                            transferID: transferID,
                            sourceIntentID: sourceIntentID
                        )
                    } else {
                        TransferStorage.cleanup(transferID: transferID)
                    }
                    return
                }
                guard validated else {
                    setError(transferID, "下载分块校验失败")
                    await scheduleAvailable()
                    await finishReadyRecords()
                    return
                }
                let chunkCount = record.transfer.chunkCount
                let local = TransferStorage.downloadedChunkIndices(
                    transferID: transferID,
                    chunkCount: chunkCount
                )
                records[transferID]?.transfer = Self.updated(
                    record.transfer,
                    state: record.transfer.state,
                    completedChunks: local.sorted(),
                    error: nil
                )
                saveRecords()
                publish()
            }
        } else if outcome.relayRequired {
            markRelayPending(transferID)
        } else {
            setError(
                transferID,
                outcome.errorMessage ?? "传输失败"
            )
        }

        await finishReadyRecords()
        await scheduleAvailable()
        if isForeground {
            await presentPendingRelayIfNeeded()
        }
    }

    private func installDownloadedChunk(
        record: LocalTransferRecord,
        chunkIndex: Int
    ) async -> Bool {
        let transfer = record.transfer
        do {
            let ranges = try ChunkPlanner.ranges(
                length: transfer.length,
                chunkSize: transfer.chunkSize
            )
            guard chunkIndex < ranges.count,
                  chunkIndex < transfer.chunkHashes.count else {
                throw TransferOperationError.invalidState
            }
            let incoming = AppPaths.incomingChunkFile(transfer.id, index: chunkIndex)
            let destination = AppPaths.chunkFile(transfer.id, index: chunkIndex)
            let range = ranges[chunkIndex]
            let expectedHash = transfer.chunkHashes[chunkIndex]
            if !FileManager.default.fileExists(atPath: incoming.path),
               FileManager.default.fileExists(atPath: destination.path) {
                try await Task.detached(priority: .userInitiated) {
                    try FileFingerprintBuilder.verify(
                        fileAt: destination,
                        expectedLength: Int64(range.length),
                        expectedSHA256: expectedHash
                    )
                }.value
                return true
            }
            try await Task.detached(priority: .userInitiated) {
                try IncomingChunkValidator.validateAndInstall(
                    incoming: incoming,
                    destination: destination,
                    expectedLength: range.length,
                    expectedSHA256: expectedHash
                )
            }.value
            return true
        } catch {
            let incoming = AppPaths.incomingChunkFile(transfer.id, index: chunkIndex)
            let destination = AppPaths.chunkFile(transfer.id, index: chunkIndex)
            try? FileManager.default.removeItem(at: incoming)
            try? FileManager.default.removeItem(at: destination)
            return false
        }
    }

    private func updateProgress(key: String, sent: Int64, expected: Int64) {
        guard let descriptor = activeTasks[key] else {
            return
        }
        if expected > 0 {
            activeProgress[key] = min(1, max(0, Double(sent) / Double(expected)))
        }
        recomputeProgress()
    }

    private func finishReadyRecords() async {
        let candidates = records.values.sorted {
            $0.transfer.createdAtUtc < $1.transfer.createdAtUtc
        }
        for record in candidates {
            let transferID = record.transfer.id
            let currentState = records[transferID]?.transfer.state
            let assembled = hasAssembledFile(transferID)
            let hasTarget = hasDeliveryTarget(record.delivery)
            let canRecover = ReceivedDeliveryPolicy.canRecover(
                delivery: record.delivery,
                hasAssembledFile: assembled,
                hasDeliveryTarget: hasTarget
            ) && record.error != TransferOperationError.relayDenied.localizedDescription
            guard records[transferID] != nil,
                  records[transferID]?.error == nil || canRecover,
                  currentState == .uploading
                    || currentState == .ready
                    || currentState == .completed,
                  !pendingRelayIDs.contains(transferID) else {
                continue
            }
            if record.transfer.direction == .toWindows {
                if Set(record.transfer.completedChunks).count == record.transfer.chunkCount {
                    await finishRecord(transferID)
                }
            } else {
                let local = TransferStorage.downloadedChunkIndices(
                    transferID: transferID,
                    chunkCount: record.transfer.chunkCount
                )
                let action = ReceivedDeliveryPolicy.nextAction(
                    delivery: record.delivery,
                    hasAssembledFile: assembled,
                    hasDeliveryTarget: hasTarget,
                    hasAllChunks: local.count == record.transfer.chunkCount
                )
                if action != .downloadMissingChunks {
                    await finishRecord(transferID)
                }
            }
        }
    }

    private func finishRecord(_ transferID: UUID) async {
        guard finishingIDs.insert(transferID).inserted else {
            return
        }
        defer {
            finishingIDs.remove(transferID)
        }
        guard let record = records[transferID] else {
            return
        }

        if record.transfer.direction == .toWindows {
            await finishUpload(record)
        } else {
            await finishDownload(record)
        }
    }

    private func finishUpload(_ record: LocalTransferRecord) async {
        guard let client else {
            return
        }
        do {
            let result = try await withRelayConsent(
                transferID: record.transfer.id,
                alreadyAllowed: record.allowRelay
            ) { allowRelay in
                try await client.completeFile(id: record.transfer.id, allowRelay: allowRelay)
            }
            guard result.value.state == .completed else {
                throw TransferOperationError.invalidState
            }
            guard !isShuttingDown,
                  !cancelingIDs.contains(record.transfer.id),
                  records[record.transfer.id] != nil else {
                TransferStorage.cleanup(
                    transferID: record.transfer.id,
                    sourceIntentID: record.sourceIntentID
                )
                return
            }
            serverTransfers[record.transfer.id] = result.value
            records.removeValue(forKey: record.transfer.id)
            TransferStorage.cleanup(
                transferID: record.transfer.id,
                sourceIntentID: record.sourceIntentID
            )
            saveRecords()
            publish()
            onTransferCompleted?(record.transfer.name, false)
        } catch TransferOperationError.relayPending {
            return
        } catch TransferOperationError.relayDenied {
            return
        } catch {
            setError(record.transfer.id, error.localizedDescription)
        }
    }

    private func finishDownload(_ record: LocalTransferRecord) async {
        guard let client else {
            return
        }
        let transferID = record.transfer.id
        if let delivery = record.delivery, delivery.isPlaced {
            await acknowledgeDelivered(
                record,
                delivery: delivery
            )
            return
        }
        guard
            !isShuttingDown,
            !cancelingIDs.contains(transferID),
            records[transferID] != nil
        else {
            return
        }
        var working = records[transferID] ?? record

        if let planned = working.delivery {
            let target = TransferStorage.receivedFile(
                named: planned.fileName
            )
            if FileManager.default.fileExists(atPath: target.path) {
                let matches = await receivedTargetMatches(
                    planned,
                    record: working
                )
                guard
                    !isShuttingDown,
                    !cancelingIDs.contains(transferID),
                    records[transferID] != nil
                else {
                    return
                }
                if matches {
                    let placed = planned.placed(at: Date())
                    var updated = records[transferID] ?? working
                    updated.delivery = placed
                    updated.error = nil
                    do {
                        try persistRecord(updated)
                    } catch {
                        setError(
                            transferID,
                            "无法保存收件状态：" + error.localizedDescription
                        )
                        return
                    }
                    inboxRevision = UUID()
                    publish()
                    await acknowledgeDelivered(
                        updated,
                        delivery: placed
                    )
                    return
                }
                do {
                    working = try planReceivedTarget(for: working)
                } catch {
                    setError(
                        transferID,
                        "无法保存收件计划：" + error.localizedDescription
                    )
                    return
                }
            }
        }

        let assembledURL = AppPaths.transferDirectory(transferID)
            .appendingPathComponent("assembled.tmp")

        do {
            let existing = FileManager.default.fileExists(atPath: assembledURL.path)
            if existing {
                do {
                    _ = try await Task.detached(priority: .userInitiated) {
                        try FileFingerprintBuilder.verify(
                            fileAt: assembledURL,
                            expectedLength: record.transfer.length,
                            expectedSHA256: record.transfer.sha256
                        )
                    }.value
                } catch {
                    try? FileManager.default.removeItem(at: assembledURL)
                    try await FileAssembler.assemble(record: record, destination: assembledURL)
                }
            } else {
                try await FileAssembler.assemble(record: record, destination: assembledURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: assembledURL)
            try? FileManager.default.removeItem(at: AppPaths.chunksDirectory(transferID))
            setError(transferID, "文件拼装失败")
            return
        }
        guard !isShuttingDown,
              !cancelingIDs.contains(transferID),
              records[transferID] != nil else {
            return
        }
        working = records[transferID] ?? working

        for _ in 0..<4 {
            if working.delivery == nil {
                do {
                    working = try planReceivedTarget(for: working)
                } catch {
                    setError(
                        transferID,
                        "无法保存收件计划：" + error.localizedDescription
                    )
                    return
                }
            }
            guard let planned = working.delivery else {
                setError(transferID, "无法保存收件计划")
                return
            }
            let target = TransferStorage.receivedFile(
                named: planned.fileName
            )
            if FileManager.default.fileExists(atPath: target.path) {
                let matches = await receivedTargetMatches(
                    planned,
                    record: working
                )
                guard
                    !isShuttingDown,
                    !cancelingIDs.contains(transferID),
                    records[transferID] != nil
                else {
                    return
                }
                if matches {
                    let placed = planned.placed(at: Date())
                    var updated = records[transferID] ?? working
                    updated.delivery = placed
                    updated.error = nil
                    do {
                        try persistRecord(updated)
                    } catch {
                        setError(
                            transferID,
                            "无法保存收件状态：" + error.localizedDescription
                        )
                        return
                    }
                    inboxRevision = UUID()
                    publish()
                    await acknowledgeDelivered(
                        updated,
                        delivery: placed
                    )
                    return
                }
                do {
                    working = try planReceivedTarget(for: working)
                } catch {
                    setError(
                        transferID,
                        "无法保存收件计划：" + error.localizedDescription
                    )
                    return
                }
                continue
            }

            do {
                _ = try TransferStorage.moveIntoReceived(
                    assembledURL: assembledURL,
                    fileName: planned.fileName,
                    modifiedAt: working.transfer.lastModifiedUtc
                )
            } catch {
                if FileManager.default.fileExists(atPath: target.path) {
                    continue
                }
                setError(transferID, error.localizedDescription)
                return
            }

            let placedDelivery = planned.placed(at: Date())
            var placedRecord = working
            placedRecord.delivery = placedDelivery
            placedRecord.error = nil
            do {
                try persistRecord(placedRecord)
            } catch {
                setError(
                    transferID,
                    "无法保存收件状态：" + error.localizedDescription
                )
                return
            }
            inboxRevision = UUID()
            publish()
            await acknowledgeDelivered(
                placedRecord,
                delivery: placedDelivery
            )
            return
        }
        setError(transferID, "无法确定收件文件名")
    }

    private func acknowledgeDelivered(
        _ record: LocalTransferRecord,
        delivery: ReceivedDelivery
    ) async {
        guard let client else {
            return
        }
        guard delivery.isPlaced else {
            return
        }
        let transferID = record.transfer.id
        do {
            let result = try await withRelayConsent(
                transferID: transferID,
                alreadyAllowed: record.allowRelay
            ) { allowRelay in
                try await client.completeFile(
                    id: transferID,
                    allowRelay: allowRelay
                )
            }
            guard result.value.state == .completed else {
                throw TransferOperationError.invalidState
            }
            guard !isShuttingDown,
                  !cancelingIDs.contains(transferID),
                  records[transferID] != nil else {
                TransferStorage.cleanup(
                    transferID: transferID,
                    sourceIntentID: record.sourceIntentID
                )
                return
            }
            serverTransfers[transferID] = result.value
            records.removeValue(forKey: transferID)
            TransferStorage.cleanup(
                transferID: transferID,
                sourceIntentID: record.sourceIntentID
            )
            saveRecords()
            inboxRevision = UUID()
            publish()
            onTransferCompleted?(delivery.fileName, true)
            preflightIncomingTransfers()
            await scheduleAvailable()
        } catch TransferOperationError.relayPending {
            return
        } catch TransferOperationError.relayDenied {
            return
        } catch {
            if isShuttingDown || cancelingIDs.contains(transferID) {
                TransferStorage.cleanup(
                    transferID: transferID,
                    sourceIntentID: record.sourceIntentID
                )
                return
            }
            guard records[transferID] != nil else {
                TransferStorage.cleanup(
                    transferID: transferID,
                    sourceIntentID: record.sourceIntentID
                )
                return
            }
            records[transferID]?.delivery = delivery
            records[transferID]?.error = "文件已接收，等待与 Windows 同步"
            saveRecords()
            publish()
        }
    }

    private func refreshSingleTransfer(_ transferID: UUID) async {
        guard let client else {
            return
        }
        do {
            let transfer = try await client.file(id: transferID)
            guard !isShuttingDown, token != nil else {
                return
            }
            serverTransfers[transferID] = transfer
            if records[transferID] != nil {
                records[transferID]?.transfer = transfer
            }
            saveRecords()
            publish()
        } catch {
            setError(transferID, error.localizedDescription)
        }
    }

    private func withRelayConsent<T>(
        transferID: UUID?,
        alreadyAllowed: Bool = false,
        _ operation: (Bool) async throws -> T
    ) async throws -> (value: T, allowRelay: Bool) {
        do {
            return (try await operation(alreadyAllowed), alreadyAllowed)
        } catch FerryAPIError.relayRequired {
            guard isForeground, let onRelayConsent else {
                if let transferID {
                    markRelayPending(transferID)
                }
                throw TransferOperationError.relayPending
            }
            let allowed = await onRelayConsent()
            guard allowed else {
                if let transferID {
                    records[transferID]?.error =
                        TransferOperationError.relayDenied.localizedDescription
                    saveRecords()
                    publish()
                }
                throw TransferOperationError.relayDenied
            }
            if let transferID {
                pendingRelayIDs.remove(transferID)
                records[transferID]?.allowRelay = true
                records[transferID]?.error = nil
                saveRecords()
                publish()
            }
            return (try await operation(true), true)
        }
    }

    private func markRelayPending(_ transferID: UUID) {
        pendingRelayIDs.insert(transferID)
        records[transferID]?.error = TransferOperationError.relayPending.localizedDescription
        saveRecords()
        publish()
    }

    private func setError(_ transferID: UUID, _ message: String) {
        records[transferID]?.error = message
        saveRecords()
        publish()
    }

    private func preflightIncomingTransfers() {
        var available = DeviceStorage.availableBytes(at: AppPaths.transfers)
            - DeviceStorage.reserveBytes
        var changed = false
        let incoming = records.values
            .filter {
                $0.transfer.direction == .toiPhone
                    && $0.delivery?.isPlaced != true
                    && !hasDeliveryTarget($0.delivery)
                    && ($0.transfer.state == .uploading || $0.transfer.state == .ready)
            }
            .sorted { $0.transfer.createdAtUtc < $1.transfer.createdAtUtc }

        for record in incoming {
            let transferID = record.transfer.id
            let storageMessage = DeviceStorageError.insufficientSpace.localizedDescription
            let wasBlocked = storageBlockedIDs.contains(transferID)
                || record.error == storageMessage
            guard record.error == nil || wasBlocked else {
                continue
            }
            let alreadyAssembled = hasAssembledFile(transferID)
            let missingBytes = missingDownloadBytes(for: record)
            if alreadyAssembled || missingBytes <= available {
                if !alreadyAssembled {
                    available -= missingBytes
                }
                if wasBlocked {
                    storageBlockedIDs.remove(transferID)
                    records[transferID]?.error = nil
                    changed = true
                }
            } else {
                storageBlockedIDs.insert(transferID)
                let message = storageMessage
                if records[transferID]?.error != message {
                    records[transferID]?.error = message
                    changed = true
                }
            }
        }
        if changed {
            saveRecords()
            publish()
        }
    }

    private func missingDownloadBytes(for record: LocalTransferRecord) -> Int64 {
        if hasAssembledFile(record.transfer.id) {
            return 0
        }
        let ranges = (try? ChunkPlanner.ranges(
            length: record.transfer.length,
            chunkSize: record.transfer.chunkSize
        )) ?? []
        let local = TransferStorage.downloadedChunkIndices(
            transferID: record.transfer.id,
            chunkCount: ranges.count
        )
        return ranges.reduce(Int64(0)) { partial, range in
            local.contains(range.index) ? partial : partial + Int64(range.length)
        }
    }

    private func hasAssembledFile(_ transferID: UUID) -> Bool {
        FileManager.default.fileExists(
            atPath: AppPaths.transferDirectory(transferID)
                .appendingPathComponent("assembled.tmp")
                .path
        )
    }

    private func hasDeliveryTarget(
        _ delivery: ReceivedDelivery?
    ) -> Bool {
        guard let delivery else {
            return false
        }
        return FileManager.default.fileExists(
            atPath: TransferStorage.receivedFile(
                named: delivery.fileName
            ).path
        )
    }

    private func receivedTargetMatches(
        _ delivery: ReceivedDelivery,
        record: LocalTransferRecord
    ) async -> Bool {
        let target = TransferStorage.receivedFile(
            named: delivery.fileName
        )
        guard FileManager.default.fileExists(atPath: target.path) else {
            return false
        }
        do {
            try await Task.detached(priority: .userInitiated) {
                try FileFingerprintBuilder.verify(
                    fileAt: target,
                    expectedLength: record.transfer.length,
                    expectedSHA256: record.transfer.sha256
                )
            }.value
            return true
        } catch {
            return false
        }
    }

    private func persistRecord(
        _ record: LocalTransferRecord
    ) throws {
        var updated = records
        updated[record.transfer.id] = record
        try TransferStorage.writeRecords(updated)
        records = updated
    }

    private func planReceivedTarget(
        for record: LocalTransferRecord
    ) throws -> LocalTransferRecord {
        let fileName = TransferStorage.uniqueReceivedFileName(
            preferredName: record.transfer.name
        )
        let delivery = ReceivedDelivery(
            fileName: fileName,
            plannedAtUtc: Date()
        )
        var planned = records[record.transfer.id] ?? record
        planned.delivery = delivery
        planned.error = nil
        try persistRecord(planned)
        return planned
    }

    private func saveRecords() {
        TransferStorage.saveRecords(records)
    }

    private func publish() {
        var merged = serverTransfers
        for record in records.values {
            var transfer = record.transfer
            if record.delivery?.isPlaced == true {
                transfer = Self.updated(
                    transfer,
                    state: .completed,
                    completedChunks: transfer.completedChunks,
                    error: nil
                )
            } else if let error = record.error {
                transfer = Self.updated(
                    transfer,
                    state: .failed,
                    completedChunks: transfer.completedChunks,
                    error: error
                )
            }
            merged[transfer.id] = transfer
        }
        transfers = merged.values.sorted {
            $0.createdAtUtc > $1.createdAtUtc
        }
        recomputeProgress()
    }

    private func recomputeProgress() {
        var updated: [UUID: Double] = [:]
        for record in records.values {
            let transfer = record.transfer
            let total = max(transfer.chunkCount, 1)
            let completed: Int
            if transfer.direction == .toWindows {
                completed = min(Set(transfer.completedChunks).count, transfer.chunkCount)
            } else {
                completed = TransferStorage.downloadedChunkIndices(
                    transferID: transfer.id,
                    chunkCount: transfer.chunkCount
                ).count
            }
            let activeFraction = activeTasks.values
                .filter { $0.transferID == transfer.id }
                .reduce(0.0) { partial, descriptor in
                    partial + (activeProgress[descriptor.key] ?? 0)
                }
            updated[transfer.id] = min(
                1,
                (Double(completed) + activeFraction) / Double(total)
            )
        }
        progress = updated
    }

    private static func updated(
        _ transfer: FileTransfer,
        state: TransferState,
        completedChunks: [Int],
        error: String?
    ) -> FileTransfer {
        FileTransfer(
            id: transfer.id,
            direction: transfer.direction,
            state: state,
            name: transfer.name,
            mediaType: transfer.mediaType,
            length: transfer.length,
            lastModifiedUtc: transfer.lastModifiedUtc,
            sha256: transfer.sha256,
            chunkSize: transfer.chunkSize,
            chunkHashes: transfer.chunkHashes,
            completedChunks: completedChunks,
            createdAtUtc: transfer.createdAtUtc,
            error: error
        )
    }

    private static func isTerminal(_ state: TransferState) -> Bool {
        state == .completed || state == .canceled || state == .failed
    }
}
