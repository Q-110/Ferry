import CryptoKit
import Foundation

/**
 * 一次分享批次处理汇总
 */
public struct ShareUploadRunResult: Equatable, Sendable {
    public var completed: Int
    public var pending: Int
    public var failed: Int
    public var busy: Int
    public var unauthorized: Bool
    public var relayDenied: Bool

    public init(
        completed: Int = 0,
        pending: Int = 0,
        failed: Int = 0,
        busy: Int = 0,
        unauthorized: Bool = false,
        relayDenied: Bool = false
    ) {
        self.completed = completed
        self.pending = pending
        self.failed = failed
        self.busy = busy
        self.unauthorized = unauthorized
        self.relayDenied = relayDenied
    }

    mutating func add(_ other: ShareUploadRunResult) {
        completed += other.completed
        pending += other.pending
        failed += other.failed
        busy += other.busy
        unauthorized = unauthorized || other.unauthorized
        relayDenied = relayDenied || other.relayDenied
    }
}

private enum ShareUploadRunnerError: LocalizedError, Sendable {
    case leaseLost
    case relayDenied
    case unauthorized
    case itemRecoverable(String)
    case itemTerminal(String)

    var errorDescription: String? {
        switch self {
        case .leaseLost:
            return "分享任务已由其他进程接管"
        case .relayDenied:
            return "需要允许中继后继续发送"
        case .unauthorized:
            return "配对已失效"
        case let .itemRecoverable(message),
             let .itemTerminal(message):
            return message
        }
    }
}

/**
 * 分享批次租约心跳
 */
private final class ShareLeaseHeartbeat: @unchecked Sendable {
    private let lock = NSLock()
    private let batchURL: URL
    private let lease: SharedBatchLease
    private let duration: TimeInterval
    private let timer: DispatchSourceTimer
    private var stopped = false
    private var lost = false

    init(
        batchURL: URL,
        lease: SharedBatchLease,
        leaseDuration: TimeInterval
    ) {
        self.batchURL = batchURL
        self.lease = lease
        self.duration = leaseDuration
        let timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(
                label: "com.ferry.share.lease.\(lease.token.uuidString)"
            )
        )
        self.timer = timer
        let interval = DispatchTimeInterval.nanoseconds(
            max(
                1_000_000_000,
                Int((leaseDuration / 3) * 1_000_000_000)
            )
        )
        timer.schedule(
            deadline: .now() + interval,
            repeating: interval
        )
        timer.setEventHandler { [weak self] in
            self?.renew()
        }
        timer.resume()
    }

    var isLost: Bool {
        lock.lock()
        defer {
            lock.unlock()
        }
        return lost
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        timer.cancel()
    }

    private func renew() {
        lock.lock()
        let shouldRenew = !stopped && !lost
        lock.unlock()
        guard shouldRenew else {
            return
        }
        do {
            _ = try ShareBatchProgressStore.renew(
                batchURL: batchURL,
                lease: lease,
                leaseDuration: duration
            )
        } catch {
            lock.lock()
            lost = true
            lock.unlock()
        }
    }
}

/**
 * 扩展与主应用共用的分享发送器
 */
public actor ShareUploadRunner {
    public let containerURL: URL
    public let owner: String
    private let onProgress: @Sendable (ShareBatchProgress) -> Void
    private let leaseDuration: TimeInterval
    private let chunkBatchSize = 4

    public init(
        containerURL: URL,
        owner: String,
        leaseDuration: TimeInterval =
            ShareBatchProgressStore.defaultLeaseDuration,
        onProgress: @escaping @Sendable (ShareBatchProgress) -> Void = {
            _ in
        }
    ) {
        self.containerURL = containerURL
        self.owner = owner
        self.leaseDuration = leaseDuration
        self.onProgress = onProgress
    }

    public func processPendingBatches(
        allowRelay: @escaping @Sendable () async -> Bool
    ) async -> ShareUploadRunResult {
        let pendingRoot = SharedStaging.pendingRootURL(
            in: containerURL
        )
        let batches = (
            (try? FileManager.default.contentsOfDirectory(
                at: pendingRoot,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )) ?? []
        ).sorted { lhs, rhs in
            let left = (try? lhs.resourceValues(
                forKeys: [.contentModificationDateKey]
            ).contentModificationDate) ?? .distantPast
            let right = (try? rhs.resourceValues(
                forKeys: [.contentModificationDateKey]
            ).contentModificationDate) ?? .distantPast
            return left < right
        }
        var total = ShareUploadRunResult()
        for batchURL in batches {
            let result = await processBatch(
                at: batchURL,
                allowRelay: allowRelay
            )
            total.add(result)
            if result.unauthorized {
                break
            }
        }
        return total
    }

    public func processBatch(
        at batchURL: URL,
        allowRelay: @escaping @Sendable () async -> Bool
    ) async -> ShareUploadRunResult {
        guard let batch = loadBatch(from: batchURL) else {
            return ShareUploadRunResult()
        }
        let lease: SharedBatchLease
        do {
            guard let acquired = try ShareBatchProgressStore.tryAcquire(
                batchURL: batchURL,
                owner: owner,
                leaseDuration: leaseDuration
            ) else {
                let progress = ShareBatchProgressStore.read(
                    batchURL: batchURL,
                    batch: batch
                )
                onProgress(progress)
                return ShareUploadRunResult(busy: 1)
            }
            lease = acquired
        } catch {
            return loadBatch(from: batchURL) == nil
                ? ShareUploadRunResult()
                : ShareUploadRunResult(failed: 1)
        }

        let heartbeat = ShareLeaseHeartbeat(
            batchURL: batchURL,
            lease: lease,
            leaseDuration: leaseDuration
        )
        defer {
            heartbeat.stop()
            ShareBatchProgressStore.release(
                batchURL: batchURL,
                lease: lease
            )
        }

        _ = try? ShareBatchProgressStore.initialize(
            batchURL: batchURL,
            batch: batch,
            lease: lease,
            leaseDuration: leaseDuration
        )
        var progress = ShareBatchProgressStore.read(
            batchURL: batchURL,
            batch: batch
        )
        onProgress(progress)
        if progress.isComplete {
            removeCompletedBatch(batchURL)
            return ShareUploadRunResult(completed: progress.items.count)
        }

        let credentials: SharedPairingCredentials
        do {
            guard let loaded = try SharedCredentialStore.load(
                containerURL: containerURL
            ) else {
                progress = try markMissingCredentials(
                    batchURL: batchURL,
                    batch: batch,
                    lease: lease,
                    heartbeat: heartbeat
                )
                onProgress(progress)
                return ShareUploadRunResult(
                    pending: progress.failedOrPendingCount
                )
            }
            credentials = loaded
        } catch ShareUploadStoreError.leaseLost {
            return pendingResult(batchURL: batchURL, batch: batch)
        } catch {
            progress = (try? markMissingCredentials(
                batchURL: batchURL,
                batch: batch,
                lease: lease,
                heartbeat: heartbeat
            )) ?? progress
            onProgress(progress)
            return ShareUploadRunResult(
                pending: progress.failedOrPendingCount
            )
        }

        let client = FerryAPIClient(
            baseURL: credentials.baseURL,
            token: credentials.token
        )
        var result = ShareUploadRunResult()

        do {
            for item in batch.items {
                guard !heartbeat.isLost else {
                    throw ShareUploadRunnerError.leaseLost
                }
                let current = ShareBatchProgressStore.read(
                    batchURL: batchURL,
                    batch: batch
                )
                guard let state = current.items.first(
                    where: { $0.itemID == item.id }
                ) else {
                    continue
                }
                if state.phase == .completed || state.phase == .failed {
                    continue
                }
                do {
                    try await process(
                        item: item,
                        batch: batch,
                        batchURL: batchURL,
                        lease: lease,
                        heartbeat: heartbeat,
                        client: client,
                        allowRelay: allowRelay
                    )
                } catch ShareUploadRunnerError.relayDenied {
                    result.relayDenied = true
                    throw ShareUploadRunnerError.relayDenied
                } catch let error as FerryAPIError
                    where error == .unauthorized {
                    throw ShareUploadRunnerError.unauthorized
                } catch ShareUploadRunnerError.unauthorized {
                    throw ShareUploadRunnerError.unauthorized
                } catch ShareUploadRunnerError.leaseLost {
                    throw ShareUploadRunnerError.leaseLost
                } catch ShareUploadRunnerError.itemTerminal(let message) {
                    _ = try? updateItem(
                        batchURL: batchURL,
                        batch: batch,
                        lease: lease,
                        heartbeat: heartbeat,
                        itemID: item.id
                    ) { item in
                        item.phase = .failed
                        item.error = message
                    }
                } catch {
                    let message = error.localizedDescription
                    _ = try? updateItem(
                        batchURL: batchURL,
                        batch: batch,
                        lease: lease,
                        heartbeat: heartbeat,
                        itemID: item.id
                    ) { item in
                        if item.phase == .creating {
                            item.phase = .pending
                        }
                        item.error = message
                    }
                }
            }
        } catch ShareUploadRunnerError.unauthorized {
            SharedCredentialStore.clear(containerURL: containerURL)
            progress = (try? markUnauthorized(
                batchURL: batchURL,
                batch: batch,
                lease: lease,
                heartbeat: heartbeat
            )) ?? ShareBatchProgressStore.read(
                batchURL: batchURL,
                batch: batch
            )
            onProgress(progress)
            return ShareUploadRunResult(
                pending: progress.failedOrPendingCount,
                unauthorized: true
            )
        } catch ShareUploadRunnerError.relayDenied {
            progress = ShareBatchProgressStore.read(
                batchURL: batchURL,
                batch: batch
            )
            onProgress(progress)
            return ShareUploadRunResult(
                pending: progress.failedOrPendingCount,
                relayDenied: true
            )
        } catch ShareUploadRunnerError.leaseLost {
            return pendingResult(batchURL: batchURL, batch: batch)
        } catch {
            progress = ShareBatchProgressStore.read(
                batchURL: batchURL,
                batch: batch
            )
            onProgress(progress)
            return ShareUploadRunResult(
                pending: progress.failedOrPendingCount
            )
        }

        progress = ShareBatchProgressStore.read(
            batchURL: batchURL,
            batch: batch
        )
        onProgress(progress)
        result.completed = progress.completedCount
        result.pending = progress.items.filter {
            $0.phase != .completed && $0.phase != .failed
        }.count
        result.failed = progress.items.filter {
            $0.phase == .failed
        }.count
        if progress.isComplete {
            removeCompletedBatch(batchURL)
        }
        return result
    }

    private func process(
        item: ShareBatchItem,
        batch: ShareBatch,
        batchURL: URL,
        lease: SharedBatchLease,
        heartbeat: ShareLeaseHeartbeat,
        client: FerryAPIClient,
        allowRelay: @escaping @Sendable () async -> Bool
    ) async throws {
        switch item.kind {
        case .text:
            try await processText(
                item: item,
                batch: batch,
                batchURL: batchURL,
                lease: lease,
                heartbeat: heartbeat,
                client: client,
                allowRelay: allowRelay
            )
        case .image, .video, .file:
            try await processFile(
                item: item,
                batch: batch,
                batchURL: batchURL,
                lease: lease,
                heartbeat: heartbeat,
                client: client,
                allowRelay: allowRelay
            )
        }
    }

    private func processText(
        item: ShareBatchItem,
        batch: ShareBatch,
        batchURL: URL,
        lease: SharedBatchLease,
        heartbeat: ShareLeaseHeartbeat,
        client: FerryAPIClient,
        allowRelay: @escaping @Sendable () async -> Bool
    ) async throws {
        guard let text = item.text, !text.isEmpty,
              let data = text.data(using: .utf8) else {
            throw ShareUploadRunnerError.itemTerminal(
                "剪贴板文本不可用"
            )
        }
        let assetID = "text-plain"
        var state = try requireItem(
            batchURL: batchURL,
            batch: batch,
            itemID: item.id
        )
        let request = state.clipboardRequest ?? CreateClipboardRequest(
            origin: .iphone,
            createdAtUtc: batch.createdAtUtc,
            sourceFileName: nil,
            representations: [
                ClipboardRepresentation(
                    assetId: assetID,
                    mediaType: "text/plain",
                    length: Int64(data.count),
                    sha256: FileFingerprintBuilder.hex(
                        SHA256.hash(data: data)
                    )
                )
            ]
        )
        if state.clipboardRequest == nil {
            state = try updateItem(
                batchURL: batchURL,
                batch: batch,
                lease: lease,
                heartbeat: heartbeat,
                itemID: item.id
            ) {
                $0.clipboardRequest = request
                $0.phase = .pending
                $0.error = nil
            }
        }

        if state.clipboardID == nil {
            if let latest = try await recoverClipboard(
                request: request,
                batch: batch,
                client: client
            ) {
                state = try updateItem(
                    batchURL: batchURL,
                    batch: batch,
                    lease: lease,
                    heartbeat: heartbeat,
                    itemID: item.id
                ) {
                    $0.clipboardID = latest.id
                    $0.completedAssetIDs =
                        latest.complete
                            ? latest.representations.map(\.assetId)
                            : []
                    $0.phase = latest.complete
                        ? .completed
                        : .uploading
                    $0.error = nil
                }
                if latest.complete {
                    return
                }
            } else {
                _ = try updateItem(
                    batchURL: batchURL,
                    batch: batch,
                    lease: lease,
                    heartbeat: heartbeat,
                    itemID: item.id
                ) {
                    $0.phase = .creating
                    $0.error = nil
                }
                let created = try await withRelay(
                    batchURL: batchURL,
                    batch: batch,
                    lease: lease,
                    heartbeat: heartbeat,
                    itemID: item.id,
                    allowRelay: allowRelay
                ) { allow in
                    try await client.createClipboard(
                        request,
                        allowRelay: allow
                    )
                }
                try requireLease(heartbeat)
                state = try updateItem(
                    batchURL: batchURL,
                    batch: batch,
                    lease: lease,
                    heartbeat: heartbeat,
                    itemID: item.id
                ) {
                    $0.clipboardID = created.id
                    $0.phase = created.complete
                        ? .completed
                        : .uploading
                    $0.completedAssetIDs = created.complete
                        ? created.representations.map(\.assetId)
                        : []
                    $0.error = nil
                }
                if created.complete {
                    return
                }
            }
        }

        guard let clipboardID = state.clipboardID else {
            throw ShareUploadRunnerError.itemRecoverable(
                "剪贴板快照尚未创建"
            )
        }
        if state.completedAssetIDs.contains(assetID) {
            _ = try updateItem(
                batchURL: batchURL,
                batch: batch,
                lease: lease,
                heartbeat: heartbeat,
                itemID: item.id
            ) {
                $0.phase = .completed
                $0.error = nil
            }
            return
        }
        do {
            let snapshot = try await withRelay(
                batchURL: batchURL,
                batch: batch,
                lease: lease,
                heartbeat: heartbeat,
                itemID: item.id,
                allowRelay: allowRelay
            ) { allow in
                try await client.uploadClipboardAsset(
                    clipboardID: clipboardID,
                    assetID: assetID,
                    data: data,
                    allowRelay: allow
                )
            }
            try requireLease(heartbeat)
            _ = try updateItem(
                batchURL: batchURL,
                batch: batch,
                lease: lease,
                heartbeat: heartbeat,
                itemID: item.id
            ) {
                if !$0.completedAssetIDs.contains(assetID) {
                    $0.completedAssetIDs.append(assetID)
                }
                $0.phase = snapshot.complete
                    ? .completed
                    : .awaitingCompletion
                $0.error = nil
            }
        } catch FerryAPIError.http(let status, _, _) where status == 404 {
            _ = try updateItem(
                batchURL: batchURL,
                batch: batch,
                lease: lease,
                heartbeat: heartbeat,
                itemID: item.id
            ) {
                $0.clipboardID = nil
                $0.completedAssetIDs = []
                $0.phase = .pending
                $0.error = "剪贴板快照已被替换"
            }
            throw ShareUploadRunnerError.itemRecoverable(
                "剪贴板快照已被替换"
            )
        }
    }

    private func recoverClipboard(
        request: CreateClipboardRequest,
        batch: ShareBatch,
        client: FerryAPIClient
    ) async throws -> ClipboardSnapshot? {
        do {
            let latest = try await client.latestClipboard(
                origin: .iphone
            )
            guard latest.complete,
                  latest.createdAtUtc >= batch.createdAtUtc.addingTimeInterval(-60),
                  latest.representations.count
                    == request.representations.count else {
                return nil
            }
            let requested = Dictionary(
                uniqueKeysWithValues: request.representations.map {
                    ($0.assetId, $0)
                }
            )
            for representation in latest.representations {
                guard let expected = requested[representation.assetId],
                      expected.mediaType == representation.mediaType,
                      expected.length == representation.length,
                      expected.sha256.lowercased()
                        == representation.sha256.lowercased() else {
                    return nil
                }
            }
            return latest
        } catch FerryAPIError.unauthorized {
            throw FerryAPIError.unauthorized
        } catch {
            return nil
        }
    }

    private func processFile(
        item: ShareBatchItem,
        batch: ShareBatch,
        batchURL: URL,
        lease: SharedBatchLease,
        heartbeat: ShareLeaseHeartbeat,
        client: FerryAPIClient,
        allowRelay: @escaping @Sendable () async -> Bool
    ) async throws {
        let sourceURL = try resolveSourceURL(
            item: item,
            batchURL: batchURL
        )
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw ShareUploadRunnerError.itemTerminal(
                "原始附件已不可用"
            )
        }
        var state = try requireItem(
            batchURL: batchURL,
            batch: batch,
            itemID: item.id
        )
        let request: CreateFileRequest
        if let existing = state.fileRequest {
            request = existing
        } else {
            let fingerprint: FileFingerprint
            do {
                fingerprint = try FileFingerprintBuilder.fingerprint(
                    fileAt: sourceURL
                )
            } catch {
                throw ShareUploadRunnerError.itemTerminal(
                    "无法读取原始附件"
                )
            }
            let attributes = try FileManager.default.attributesOfItem(
                atPath: sourceURL.path
            )
            let modified = item.lastModifiedUtc
                ?? (attributes[.modificationDate] as? Date)
                ?? batch.createdAtUtc
            request = CreateFileRequest(
                direction: .toWindows,
                name: FilenamePlanner.sanitized(
                    item.fileName ?? sourceURL.lastPathComponent
                ),
                mediaType: item.mediaType ?? "application/octet-stream",
                length: fingerprint.length,
                lastModifiedUtc: modified,
                sha256: fingerprint.sha256,
                chunkSize: fingerprint.chunkSize,
                chunkHashes: fingerprint.chunkHashes
            )
            state = try updateItem(
                batchURL: batchURL,
                batch: batch,
                lease: lease,
                heartbeat: heartbeat,
                itemID: item.id
            ) {
                $0.fileRequest = request
                $0.phase = .pending
                $0.error = nil
            }
        }

        if state.fileTransferID == nil {
            if let matched = try await recoverFile(
                request: request,
                batch: batch,
                batchURL: batchURL,
                itemID: item.id,
                client: client
            ) {
                state = try updateItem(
                    batchURL: batchURL,
                    batch: batch,
                    lease: lease,
                    heartbeat: heartbeat,
                    itemID: item.id
                ) {
                    $0.fileTransferID = matched.id
                    $0.completedChunks = matched.completedChunks
                    $0.phase = matched.state == .completed
                        ? .completed
                        : .uploading
                    $0.error = nil
                }
                if matched.state == .completed {
                    return
                }
            } else {
                _ = try updateItem(
                    batchURL: batchURL,
                    batch: batch,
                    lease: lease,
                    heartbeat: heartbeat,
                    itemID: item.id
                ) {
                    $0.phase = .creating
                    $0.error = nil
                }
                let created = try await withRelay(
                    batchURL: batchURL,
                    batch: batch,
                    lease: lease,
                    heartbeat: heartbeat,
                    itemID: item.id,
                    allowRelay: allowRelay
                ) { allow in
                    try await client.createFile(
                        request,
                        allowRelay: allow
                    )
                }
                do {
                    try requireLease(heartbeat)
                    state = try updateItem(
                        batchURL: batchURL,
                        batch: batch,
                        lease: lease,
                        heartbeat: heartbeat,
                        itemID: item.id
                    ) {
                        $0.fileTransferID = created.id
                        $0.completedChunks = created.completedChunks
                        $0.phase = created.state == .completed
                            ? .completed
                            : .uploading
                        $0.error = nil
                    }
                } catch {
                    _ = try? await client.cancelFile(
                        id: created.id,
                        timeout: 5
                    )
                    if error is ShareUploadRunnerError {
                        throw error
                    }
                    throw ShareUploadRunnerError.itemRecoverable(
                        "无法保存传输状态"
                    )
                }
                if created.state == .completed {
                    return
                }
            }
        }

        guard let transferID = state.fileTransferID else {
            throw ShareUploadRunnerError.itemRecoverable(
                "文件传输尚未创建"
            )
        }
        do {
            let server = try await client.file(id: transferID)
            if server.state == .completed {
                _ = try updateItem(
                    batchURL: batchURL,
                    batch: batch,
                    lease: lease,
                    heartbeat: heartbeat,
                    itemID: item.id
                ) {
                    $0.completedChunks = Array(
                        Set($0.completedChunks)
                            .union(server.completedChunks)
                    ).sorted()
                    $0.phase = .completed
                    $0.error = nil
                }
                return
            }
            if server.state == .canceled || server.state == .failed {
                throw ShareUploadRunnerError.itemTerminal(
                    "Windows 已移除该传输"
                )
            }
            if server.completedChunks.count > state.completedChunks.count {
                state = try updateItem(
                    batchURL: batchURL,
                    batch: batch,
                    lease: lease,
                    heartbeat: heartbeat,
                    itemID: item.id
                ) {
                    $0.completedChunks = Array(
                        Set($0.completedChunks)
                            .union(server.completedChunks)
                    ).sorted()
                    $0.phase = .uploading
                    $0.error = nil
                }
            }
        } catch let error as FerryAPIError {
            if case let .http(status, _, _) = error, status == 404 {
                throw ShareUploadRunnerError.itemTerminal(
                    "Windows 已移除该传输"
                )
            }
            throw error
        }
        try await uploadMissingChunks(
            item: item,
            batch: batch,
            batchURL: batchURL,
            sourceURL: sourceURL,
            request: request,
            transferID: transferID,
            lease: lease,
            heartbeat: heartbeat,
            client: client,
            allowRelay: allowRelay
        )
    }

    private func recoverFile(
        request: CreateFileRequest,
        batch: ShareBatch,
        batchURL: URL,
        itemID: UUID,
        client: FerryAPIClient
    ) async throws -> FileTransfer? {
        let list = try await client.listFiles()
        let claimed = claimedTransferIDs(
            excluding: itemID,
            currentBatchURL: batchURL
        )
        return TransferIntentMatcher.findUnclaimedMatch(
            request: request,
            serverTransfers: list.transfers,
            claimedTransferIDs: claimed,
            intentCreatedAtUtc: batch.createdAtUtc
                .addingTimeInterval(-300)
        )
    }

    private func uploadMissingChunks(
        item: ShareBatchItem,
        batch: ShareBatch,
        batchURL: URL,
        sourceURL: URL,
        request: CreateFileRequest,
        transferID: UUID,
        lease: SharedBatchLease,
        heartbeat: ShareLeaseHeartbeat,
        client: FerryAPIClient,
        allowRelay: @escaping @Sendable () async -> Bool
    ) async throws {
        let ranges = try ChunkPlanner.ranges(
            length: request.length,
            chunkSize: request.chunkSize
        )
        var state = try requireItem(
            batchURL: batchURL,
            batch: batch,
            itemID: item.id
        )
        let missing = ranges.map(\.index).filter {
            !state.completedChunks.contains($0)
        }
        if !missing.isEmpty {
            let chunkRoot = batchURL
                .appendingPathComponent("Chunks", isDirectory: true)
                .appendingPathComponent(
                    item.id.uuidString,
                    isDirectory: true
                )
            try FileManager.default.createDirectory(
                at: chunkRoot,
                withIntermediateDirectories: true
            )
            defer {
                try? FileManager.default.removeItem(at: chunkRoot)
            }
            for start in stride(
                from: 0,
                to: missing.count,
                by: chunkBatchSize
            ) {
                try requireLease(heartbeat)
                let end = min(start + chunkBatchSize, missing.count)
                let indices = Array(missing[start..<end])
                let files = try makeChunkFiles(
                    indices: indices,
                    ranges: ranges,
                    sourceURL: sourceURL,
                    request: request,
                    chunkRoot: chunkRoot
                )
                let responses = try await uploadChunkBatch(
                    itemID: item.id,
                    indices: indices,
                    files: files,
                    transferID: transferID,
                    batchURL: batchURL,
                    batch: batch,
                    lease: lease,
                    heartbeat: heartbeat,
                    client: client,
                    allowRelay: allowRelay
                )
                var completed = Set(state.completedChunks)
                completed.formUnion(indices)
                for response in responses {
                    completed.formUnion(response.completedChunks)
                }
                state = try updateItem(
                    batchURL: batchURL,
                    batch: batch,
                    lease: lease,
                    heartbeat: heartbeat,
                    itemID: item.id
                ) {
                    $0.completedChunks = completed.sorted()
                    $0.phase = .uploading
                    $0.error = nil
                }
                for file in files.values {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }

        state = try updateItem(
            batchURL: batchURL,
            batch: batch,
            lease: lease,
            heartbeat: heartbeat,
            itemID: item.id
        ) {
            $0.phase = .awaitingCompletion
            $0.error = nil
        }
        let completed = try await withRelay(
            batchURL: batchURL,
            batch: batch,
            lease: lease,
            heartbeat: heartbeat,
            itemID: item.id,
            allowRelay: allowRelay
        ) { allow in
            try await client.completeFile(
                id: transferID,
                allowRelay: allow
            )
        }
        try requireLease(heartbeat)
        guard completed.state == .completed else {
            throw ShareUploadRunnerError.itemRecoverable(
                "服务端尚未完成整文件校验"
            )
        }
        _ = try updateItem(
            batchURL: batchURL,
            batch: batch,
            lease: lease,
            heartbeat: heartbeat,
            itemID: item.id
        ) {
            $0.phase = .completed
            $0.completedChunks = Array(
                Set($0.completedChunks).union(completed.completedChunks)
            ).sorted()
            $0.error = nil
        }
    }

    private func makeChunkFiles(
        indices: [Int],
        ranges: [ByteRange],
        sourceURL: URL,
        request: CreateFileRequest,
        chunkRoot: URL
    ) throws -> [Int: URL] {
        var result: [Int: URL] = [:]
        for index in indices {
            let range = ranges[index]
            let fileURL = chunkRoot.appendingPathComponent(
                "\(index).part"
            )
            try FileFingerprintBuilder.writeChunk(
                from: sourceURL,
                range: range,
                expectedSHA256: request.chunkHashes[index],
                to: fileURL
            )
            result[index] = fileURL
        }
        return result
    }

    private func uploadChunkBatch(
        itemID: UUID,
        indices: [Int],
        files: [Int: URL],
        transferID: UUID,
        batchURL: URL,
        batch: ShareBatch,
        lease: SharedBatchLease,
        heartbeat: ShareLeaseHeartbeat,
        client: FerryAPIClient,
        allowRelay: @escaping @Sendable () async -> Bool
    ) async throws -> [FileTransfer] {
        var allow = try requireItem(
            batchURL: batchURL,
            batch: batch,
            itemID: itemID
        ).allowRelay
        while true {
            try requireLease(heartbeat)
            do {
                let relayAllowed = allow
                let responses = try await withThrowingTaskGroup(
                    of: (Int, FileTransfer).self
                ) { group in
                    for index in indices {
                        guard let fileURL = files[index] else {
                            throw ShareUploadRunnerError.itemRecoverable(
                                "分块文件缺失"
                            )
                        }
                        group.addTask {
                            let response =
                                try await client.uploadFileChunk(
                                    id: transferID,
                                    index: index,
                                    fromFile: fileURL,
                                    allowRelay: relayAllowed
                                )
                            return (index, response)
                        }
                    }
                    var values: [FileTransfer] = []
                    for try await value in group {
                        values.append(value.1)
                    }
                    return values
                }
                return responses
            } catch FerryAPIError.relayRequired {
                if allow {
                    throw FerryAPIError.relayRequired
                }
                guard await allowRelay() else {
                    _ = try? await markRelayAwaitingHost(
                        batchURL: batchURL,
                        batch: batch,
                        lease: lease,
                        heartbeat: heartbeat,
                        itemID: itemID
                    )
                    throw ShareUploadRunnerError.relayDenied
                }
                allow = try await persistRelayPermission(
                    batchURL: batchURL,
                    batch: batch,
                    lease: lease,
                    heartbeat: heartbeat,
                    itemID: itemID
                )
            }
        }
    }

    private func withRelay<T>(
        batchURL: URL,
        batch: ShareBatch,
        lease: SharedBatchLease,
        heartbeat: ShareLeaseHeartbeat,
        itemID: UUID,
        allowRelay: @escaping @Sendable () async -> Bool,
        _ operation: (Bool) async throws -> T
    ) async throws -> T {
        var allow = try requireItem(
            batchURL: batchURL,
            batch: batch,
            itemID: itemID
        ).allowRelay
        while true {
            try requireLease(heartbeat)
            do {
                return try await operation(allow)
            } catch FerryAPIError.relayRequired {
                if allow {
                    throw FerryAPIError.relayRequired
                }
                guard await allowRelay() else {
                    _ = try? await markRelayAwaitingHost(
                        batchURL: batchURL,
                        batch: batch,
                        lease: lease,
                        heartbeat: heartbeat,
                        itemID: itemID
                    )
                    throw ShareUploadRunnerError.relayDenied
                }
                allow = try await persistRelayPermission(
                    batchURL: batchURL,
                    batch: batch,
                    lease: lease,
                    heartbeat: heartbeat,
                    itemID: itemID
                )
            }
        }
    }

    private func persistRelayPermission(
        batchURL: URL,
        batch: ShareBatch,
        lease: SharedBatchLease,
        heartbeat: ShareLeaseHeartbeat,
        itemID: UUID
    ) async throws -> Bool {
        let updated = try updateItem(
            batchURL: batchURL,
            batch: batch,
            lease: lease,
            heartbeat: heartbeat,
            itemID: itemID
        ) {
            $0.allowRelay = true
            $0.error = nil
            if $0.phase == .awaitingHost {
                $0.phase = .pending
            }
        }
        return updated.allowRelay
    }

    private func markRelayAwaitingHost(
        batchURL: URL,
        batch: ShareBatch,
        lease: SharedBatchLease,
        heartbeat: ShareLeaseHeartbeat,
        itemID: UUID
    ) async throws {
        _ = try updateItem(
            batchURL: batchURL,
            batch: batch,
            lease: lease,
            heartbeat: heartbeat,
            itemID: itemID
        ) {
            $0.phase = .awaitingHost
            $0.error = "需要打开 Ferry 允许中继"
        }
    }

    private func updateItem(
        batchURL: URL,
        batch: ShareBatch,
        lease: SharedBatchLease,
        heartbeat: ShareLeaseHeartbeat,
        itemID: UUID,
        transform: (inout ShareBatchItemProgress) throws -> Void
    ) throws -> ShareBatchItemProgress {
        try requireLease(heartbeat)
        let progress: ShareBatchProgress
        do {
            progress = try ShareBatchProgressStore.update(
                batchURL: batchURL,
                batch: batch,
                lease: lease,
                leaseDuration: leaseDuration
            ) { progress in
                guard let index = progress.items.firstIndex(
                    where: { $0.itemID == itemID }
                ) else {
                    throw ShareUploadStoreError.invalidManifest
                }
                try transform(&progress.items[index])
                progress.items[index].updatedAtUtc = Date()
            }
        } catch ShareUploadStoreError.leaseLost {
            throw ShareUploadRunnerError.leaseLost
        }
        onProgress(progress)
        guard let item = progress.items.first(
            where: { $0.itemID == itemID }
        ) else {
            throw ShareUploadStoreError.invalidManifest
        }
        return item
    }

    private func requireItem(
        batchURL: URL,
        batch: ShareBatch,
        itemID: UUID
    ) throws -> ShareBatchItemProgress {
        let progress = ShareBatchProgressStore.read(
            batchURL: batchURL,
            batch: batch
        )
        guard let item = progress.items.first(
            where: { $0.itemID == itemID }
        ) else {
            throw ShareUploadStoreError.invalidManifest
        }
        return item
    }

    private func markMissingCredentials(
        batchURL: URL,
        batch: ShareBatch,
        lease: SharedBatchLease,
        heartbeat: ShareLeaseHeartbeat
    ) throws -> ShareBatchProgress {
        try requireLease(heartbeat)
        let progress = try ShareBatchProgressStore.update(
            batchURL: batchURL,
            batch: batch,
            lease: lease,
            leaseDuration: leaseDuration
        ) { progress in
            for index in progress.items.indices
                where progress.items[index].phase != .completed {
                progress.items[index].phase = .pending
                progress.items[index].error =
                    "打开 Ferry 完成配对"
                progress.items[index].updatedAtUtc = Date()
            }
        }
        onProgress(progress)
        return progress
    }

    private func markUnauthorized(
        batchURL: URL,
        batch: ShareBatch,
        lease: SharedBatchLease,
        heartbeat: ShareLeaseHeartbeat
    ) throws -> ShareBatchProgress {
        try requireLease(heartbeat)
        let progress = try ShareBatchProgressStore.update(
            batchURL: batchURL,
            batch: batch,
            lease: lease,
            leaseDuration: leaseDuration
        ) { progress in
            for index in progress.items.indices
                where progress.items[index].phase != .completed {
                progress.items[index].phase = .pending
                progress.items[index].error =
                    "配对已失效，请打开 Ferry 重新配对"
                progress.items[index].updatedAtUtc = Date()
            }
        }
        onProgress(progress)
        return progress
    }

    private func resolveSourceURL(
        item: ShareBatchItem,
        batchURL: URL
    ) throws -> URL {
        guard let relativePath = item.relativePath else {
            throw ShareUploadRunnerError.itemTerminal(
                "附件路径缺失"
            )
        }
        let base = batchURL.standardizedFileURL
        let source = base.appendingPathComponent(relativePath)
            .standardizedFileURL
        guard source.path.hasPrefix(base.path + "/") else {
            throw ShareUploadRunnerError.itemTerminal(
                "附件路径无效"
            )
        }
        return source
    }

    private func claimedTransferIDs(
        excluding excludedItemID: UUID,
        currentBatchURL: URL
    ) -> Set<UUID> {
        var result = Set<UUID>()
        let pendingRoot = SharedStaging.pendingRootURL(
            in: containerURL
        )
        let urls = [
            currentBatchURL,
            pendingRoot
        ]
        for url in urls where url.path == pendingRoot.path {
            let batchURLs = (try? FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
            for batchURL in batchURLs {
                guard let batch = loadBatch(from: batchURL) else {
                    continue
                }
                let progress = ShareBatchProgressStore.read(
                    batchURL: batchURL,
                    batch: batch
                )
                for item in progress.items
                    where item.itemID != excludedItemID {
                    if let id = item.fileTransferID {
                        result.insert(id)
                    }
                }
            }
        }
        return result
    }

    private func requireLease(
        _ heartbeat: ShareLeaseHeartbeat
    ) throws {
        guard !heartbeat.isLost else {
            throw ShareUploadRunnerError.leaseLost
        }
    }

    private func loadBatch(
        from batchURL: URL
    ) -> ShareBatch? {
        guard let data = try? Data(
            contentsOf: SharedStaging.manifestURL(in: batchURL)
        ) else {
            return nil
        }
        return try? FerryJSON.decoder().decode(
            ShareBatch.self,
            from: data
        )
    }

    private func pendingResult(
        batchURL: URL,
        batch: ShareBatch
    ) -> ShareUploadRunResult {
        let progress = ShareBatchProgressStore.read(
            batchURL: batchURL,
            batch: batch
        )
        return ShareUploadRunResult(
            pending: progress.items.filter {
                $0.phase != .completed && $0.phase != .failed
            }.count,
            failed: progress.items.filter {
                $0.phase == .failed
            }.count
        )
    }

    private func removeCompletedBatch(_ batchURL: URL) {
        try? FileManager.default.removeItem(at: batchURL)
    }
}
