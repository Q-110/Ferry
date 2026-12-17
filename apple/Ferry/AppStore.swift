import Combine
import CryptoKit
import FerryKit
import Foundation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum ConnectionPhase: Equatable {
    case unpaired
    case connecting
    case online
    case offline
}

struct RelayPrompt: Identifiable, Equatable {
    let id = UUID()
    let message: String
}

enum StoreOperationError: LocalizedError {
    case relayDenied
    case noClipboardContent
    case invalidClipboardAsset
    case missingClient
    case busy

    var errorDescription: String? {
        switch self {
        case .relayDenied:
            return "未允许中继"
        case .noClipboardContent:
            return "剪贴板没有可发送的内容"
        case .invalidClipboardAsset:
            return "剪贴板内容校验失败"
        case .missingClient:
            return "尚未配对"
        case .busy:
            return "正在发送其他内容"
        }
    }
}

@MainActor
final class AppStore: ObservableObject {
    static let shared = AppStore()

    @Published private(set) var phase: ConnectionPhase = .unpaired
    @Published private(set) var isPaired = false
    @Published private(set) var pathInfo: PathInfo?
    @Published private(set) var serverName = ""
    @Published private(set) var serverURL: URL?
    @Published private(set) var windowsClipboard: ClipboardSnapshot?
    @Published private(set) var windowsClipboardHistory: [ClipboardHistoryItem] = []
    @Published private(set) var inboxItems: [URL] = []
    @Published private(set) var isSendingClipboard = false
    @Published private(set) var isApplyingClipboard = false
    @Published private(set) var isClearingClipboardHistory = false
    @Published private(set) var isSendingFiles = false
    @Published private(set) var notificationsEnabled: Bool
    @Published private(set) var operationMessage: String?
    @Published var relayPrompt: RelayPrompt?

    let coordinator = TransferCoordinator()
    var isSendingInput: Bool {
        isSendingClipboard || isSendingFiles
    }

    private let defaults = UserDefaults.standard
    private var client: FerryAPIClient?
    private var token: String?
    private var eventTask: Task<Void, Never>?
    private var inboxCancellable: AnyCancellable?
    private var relayQueue: [RelayPrompt] = []
    private var relayContinuations: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var cursor: Int64 = 0
    private var isActive = false
    private var isStarting = false
    private var isProcessingSharedImports = false
    private var pendingOpenURLs: [URL] = []
    private var clipboardCardState = WindowsClipboardCardState()
    private var pathProbeRevision: UInt64 = 0

    init() {
        notificationsEnabled = UserDefaults.standard.bool(forKey: "notificationsEnabled")
        try? AppPaths.ensureDirectories()
        AppPaths.migrateLegacySystemInboxIfNeeded()
        StagingCleanupService.cleanupTransient()
        cursor = (defaults.object(forKey: "eventCursor") as? NSNumber)?.int64Value ?? 0
        serverName = defaults.string(forKey: "serverName") ?? ""
        serverURL = defaults.string(forKey: "serverURL").flatMap { URL(string: $0) }
        let persistedStaleID = defaults
            .string(forKey: "staleWindowsClipboardID")
            .flatMap { UUID(uuidString: $0) }
        clipboardCardState = WindowsClipboardCardState(staleID: persistedStaleID)
        coordinator.onRelayConsent = { [weak self] in
            guard let self else {
                return false
            }
            return await self.requestRelayConsent()
        }
        coordinator.onTransferCompleted = { [weak self] name, received in
            guard let self else {
                return
            }
            self.operationMessage = received ? "已接收 \(name)" : "已发送 \(name)"
            if self.notificationsEnabled {
                LocalNotificationService.notifyTransferCompleted(
                    name: name,
                    received: received
                )
            }
        }
        inboxCancellable = coordinator.$inboxRevision
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.refreshInbox()
                }
            }
    }

    func start() async {
        if client != nil, token != nil {
            return
        }
        if isStarting {
            return
        }
        isStarting = true
        defer {
            isStarting = false
        }

        let storedURL = serverURL
            ?? defaults.string(forKey: "serverURL").flatMap { URL(string: $0) }
        serverURL = storedURL
        switch KeychainStore.readTokenResult() {
        case let .found(storedToken):
            guard let storedURL else {
                isPaired = false
                phase = .unpaired
                operationMessage = "缺少 Windows 配对地址"
                await coordinator.prepareWithoutCredentials()
                return
            }
            isPaired = true
            token = storedToken
            operationMessage = nil
            await activatePairing(baseURL: storedURL, token: storedToken)
        case .notFound:
            isPaired = false
            phase = .unpaired
            token = nil
            if operationMessage == "暂时无法读取配对凭据" {
                operationMessage = nil
            }
            await coordinator.prepareWithoutCredentials()
        case .failure(_):
            isPaired = false
            phase = .unpaired
            token = nil
            operationMessage = "暂时无法读取配对凭据"
            await coordinator.prepareWithoutCredentials()
        }
    }

    func pair(with link: PairingLink) async {
        let deviceID = storedDeviceID()
        let request = PairRequest(
            code: link.code,
            deviceId: deviceID,
            deviceName: String(UIDevice.current.name.prefix(80))
        )
        phase = .connecting
        operationMessage = nil
        eventTask?.cancel()
        eventTask = nil
        do {
            let pairingClient = FerryAPIClient(baseURL: link.serverURL, token: nil)
            let response = try await pairingClient.pair(request)
            try KeychainStore.saveToken(response.token)
            defaults.set(link.serverURL.absoluteString, forKey: "serverURL")
            defaults.set(response.serverName, forKey: "serverName")
            defaults.set(Int64(0), forKey: "eventCursor")
            cursor = 0
            clipboardCardState = WindowsClipboardCardState()
            persistClipboardCardState()
            serverURL = link.serverURL
            serverName = response.serverName
            token = response.token
            isPaired = true
            await coordinator.reset()
            await activatePairing(baseURL: link.serverURL, token: response.token)
        } catch {
            phase = .unpaired
            operationMessage = error.localizedDescription
        }
    }

    func unpair() async {
        let remoteTask: Task<Bool, Never>? = client.map { activeClient in
            Task {
                do {
                    try await activeClient.unpair()
                    return true
                } catch {
                    return false
                }
            }
        }
        let localMessage = "仅本机已解除配对，请在 Windows 端撤销 Ferry 配对"
        await clearPairing(message: localMessage)
        let remoteSucceeded = (await remoteTask?.value) ?? false
        if remoteSucceeded, operationMessage == localMessage {
            operationMessage = nil
        }
    }

    func didBecomeActive() async {
        isActive = true
        await start()
        AppPaths.migrateLegacySystemInboxIfNeeded()
        guard token != nil else {
            refreshInbox()
            return
        }
        let activeToken = token
        await coordinator.setForeground(true)
        await refreshPath()
        await refreshWindowsClipboard()
        do {
            try await coordinator.refresh()
            await noteSuccessfulRequest()
        } catch {
            await handleRefreshError(
                error,
                expectedToken: activeToken
            )
        }
        refreshInbox()
        startEventLoop()
        await processSharedImports()
        await flushPendingOpenURLs()
    }

    func didBecomeInactive() async {
        isActive = false
        eventTask?.cancel()
        eventTask = nil
        await coordinator.setForeground(false)
    }

    @discardableResult
    func refreshPath() async -> ConnectionPathProbeApplication {
        guard let client, let activeToken = token else {
            return .discardSuperseded
        }
        pathProbeRevision &+= 1
        let revision = pathProbeRevision
        do {
            let path = try await client.path()
            let application = ConnectionHealthPolicy.pathProbeApplication(
                isLatest: revision == pathProbeRevision &&
                    token == activeToken,
                succeeded: true
            )
            guard application == .applyOnline else {
                return application
            }
            pathInfo = path
            phase = .online
            if serverName.isEmpty {
                serverName = defaults.string(forKey: "serverName") ?? ""
            }
            return application
        } catch {
            let isLatest = revision == pathProbeRevision &&
                token == activeToken
            if (error as? FerryAPIError) == .unauthorized {
                if isLatest {
                    await clearPairing(message: "配对已失效")
                }
                return .discardSuperseded
            }
            let application =
                ConnectionHealthPolicy.pathProbeApplication(
                    isLatest: isLatest,
                    succeeded: false
                )
            if application == .applyOffline {
                phase = .offline
                pathInfo = nil
            }
            return application
        }
    }

    func refreshFiles() async {
        let activeToken = token
        do {
            try await coordinator.refresh()
            await noteSuccessfulRequest()
        } catch {
            await handleRefreshError(
                error,
                expectedToken: activeToken
            )
        }
    }

    func refreshInbox() {
        try? AppPaths.ensureDirectories()
        inboxItems = AppPaths.inboxItems()
    }

    func sendClipboard(providers: [NSItemProvider]) async {
        guard !isSendingInput else {
            return
        }
        isSendingClipboard = true
        operationMessage = nil
        defer {
            isSendingClipboard = false
        }

        do {
            let extraction = try await ClipboardExtractor.extract(from: providers)
            guard !extraction.assets.isEmpty || !extraction.files.isEmpty else {
                throw StoreOperationError.noClipboardContent
            }
            do {
                if !extraction.assets.isEmpty {
                    try await uploadClipboard(assets: extraction.assets)
                }
                for file in extraction.files {
                    try await coordinator.send(stagedFile: file)
                }
                guard token != nil else {
                    return
                }
                await noteSuccessfulRequest()
                operationMessage = extraction.assets.isEmpty ? "文件已加入传输" : "剪贴板已发送"
            } catch {
                extraction.files.forEach(TransferStorage.cleanupImport)
                throw error
            }
        } catch {
            if token != nil {
                operationMessage = error.localizedDescription
            }
        }
    }

    func sendPhotoItems(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty, !isSendingInput else {
            return
        }
        isSendingFiles = true
        operationMessage = nil
        defer {
            isSendingFiles = false
        }

        var failure: Error?
        var succeeded = false
        for item in items {
            do {
                guard let picked = try await item.loadTransferable(type: OriginalPhotoFile.self) else {
                    continue
                }
                defer {
                    try? FileManager.default.removeItem(at: picked.url.deletingLastPathComponent())
                }
                let chosenType = item.supportedContentTypes.first {
                    $0.conforms(to: .image) || $0.conforms(to: .movie)
                }
                let mediaType = chosenType?.preferredMIMEType
                    ?? FileStagingService.resolveMediaType(fileName: picked.fileName)
                var fileName = picked.fileName
                if URL(fileURLWithPath: fileName).pathExtension.isEmpty,
                   let extensionName = chosenType?.preferredFilenameExtension {
                    fileName = "\(fileName).\(extensionName)"
                }
                let staged = try await FileStagingService.stage(
                    sourceURL: picked.url,
                    name: fileName,
                    mediaType: mediaType
                )
                try await coordinator.send(stagedFile: staged)
                succeeded = true
            } catch {
                failure = error
            }
        }
        if succeeded {
            await noteSuccessfulRequest()
        }
        guard token != nil else {
            return
        }
        if let failure {
            operationMessage = failure.localizedDescription
        } else {
            operationMessage = "文件已加入传输"
        }
    }

    func sendFileURLs(_ urls: [URL]) async {
        guard !urls.isEmpty, !isSendingInput else {
            return
        }
        isSendingFiles = true
        operationMessage = nil
        defer {
            isSendingFiles = false
        }

        var failure: Error?
        var succeeded = false
        for url in urls {
            do {
                let staged = try await FileStagingService.stage(sourceURL: url)
                try await coordinator.send(stagedFile: staged)
                succeeded = true
            } catch {
                failure = error
            }
        }
        if succeeded {
            await noteSuccessfulRequest()
        }
        guard token != nil else {
            return
        }
        if let failure {
            operationMessage = failure.localizedDescription
        } else {
            operationMessage = "文件已加入传输"
        }
    }

    func applyWindowsClipboard() async {
        guard let snapshot = windowsClipboard, let client else {
            return
        }
        guard !isApplyingClipboard, !isSendingInput else {
            return
        }
        isApplyingClipboard = true
        operationMessage = nil
        defer {
            isApplyingClipboard = false
        }

        do {
            var allowRelay = false
            var assets: [String: Data] = [:]
            for representation in snapshot.representations {
                let result = try await withRelayConsent(alreadyAllowed: allowRelay) { allow in
                    try await client.downloadClipboardAsset(
                        clipboardID: snapshot.id,
                        assetID: representation.assetId,
                        allowRelay: allow
                    )
                }
                allowRelay = result.allowRelay
                let data = result.value
                let digest = FileFingerprintBuilder.hex(SHA256.hash(data: data))
                guard Int64(data.count) == representation.length,
                      digest == representation.sha256.lowercased() else {
                    throw StoreOperationError.invalidClipboardAsset
                }
                assets[representation.assetId] = data
            }
            try ClipboardApplyService.apply(snapshot: snapshot, assets: assets)
            await noteSuccessfulRequest()
            operationMessage = "已写入 iPhone 剪贴板"
        } catch {
            operationMessage = error.localizedDescription
        }
    }

    func sendTextClipboard(_ text: String) async throws {
        guard let data = text.data(using: .utf8), !data.isEmpty else {
            return
        }
        guard !isSendingInput else {
            throw StoreOperationError.busy
        }
        isSendingClipboard = true
        defer {
            isSendingClipboard = false
        }
        let asset = ClipboardAssetPayload(
            assetId: "text-plain",
            mediaType: "text/plain",
            data: data
        )
        try await uploadClipboard(assets: [asset])
        guard token != nil else {
            return
        }
        operationMessage = "剪贴板已发送"
    }

    func retryTransfer(_ transferID: UUID) async {
        operationMessage = nil
        await coordinator.retry(transferID: transferID)
    }

    func cancelTransfer(_ transferID: UUID) async {
        operationMessage = nil
        await coordinator.cancel(transferID: transferID)
    }

    func deleteInboxItem(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
            refreshInbox()
        } catch {
            operationMessage = error.localizedDescription
        }
    }

    func saveInboxItemToPhotos(_ url: URL) async {
        do {
            try await PhotoLibrarySaver.saveToPhotos(fileURL: url)
            operationMessage = "已保存到照片"
        } catch {
            operationMessage = error.localizedDescription
        }
    }

    func setNotificationsEnabled(_ enabled: Bool) async {
        if enabled {
            let granted = await LocalNotificationService.requestAuthorization()
            notificationsEnabled = granted
            defaults.set(granted, forKey: "notificationsEnabled")
            if !granted {
                operationMessage = "未获得通知权限"
            }
        } else {
            notificationsEnabled = false
            defaults.set(false, forKey: "notificationsEnabled")
        }
    }

    func report(_ error: Error) {
        let cocoaError = error as NSError
        if cocoaError.domain == NSCocoaErrorDomain, cocoaError.code == NSUserCancelledError {
            return
        }
        operationMessage = error.localizedDescription
    }

    func handleOpenedFileURLs(_ urls: [URL]) async {
        pendingOpenURLs.append(contentsOf: urls.filter(\.isFileURL))
        await flushPendingOpenURLs()
    }

    func respondToRelayPrompt(allow: Bool) {
        guard let prompt = relayPrompt else {
            return
        }
        relayPrompt = nil
        relayContinuations.removeValue(forKey: prompt.id)?.resume(returning: allow)
        showNextRelayPrompt()
    }

    private func activatePairing(baseURL: URL, token: String) async {
        pathProbeRevision &+= 1
        phase = .connecting
        let apiClient = FerryAPIClient(baseURL: baseURL, token: token)
        client = apiClient
        persistSharedCredentials(
            baseURL: baseURL,
            token: token
        )
        do {
            try await coordinator.configure(
                client: apiClient,
                baseURL: baseURL,
                token: token
            )
            phase = .online
            await refreshPath()
            await refreshWindowsClipboard()
            refreshInbox()
            if isActive {
                await coordinator.setForeground(true)
                startEventLoop()
                await flushPendingOpenURLs()
                Task {
                    await self.processSharedImports()
                }
            }
        } catch {
            await handleRefreshError(
                error,
                expectedToken: token
            )
            if self.token != nil {
                if pathInfo == nil {
                    _ = await refreshPath()
                } else {
                    phase = .online
                }
            }
            if isActive, self.token != nil {
                startEventLoop()
            }
        }
    }

    private func startEventLoop() {
        guard eventTask == nil, isActive, token != nil else {
            return
        }
        eventTask = Task { [weak self] in
            await self?.runEventLoop()
        }
    }

    private func runEventLoop() async {
        while !Task.isCancelled, isActive, token != nil, let client {
            let activeToken = token
            do {
                let response = try await client.events(
                    after: cursor,
                    waitMilliseconds: 25_000
                )
                guard !Task.isCancelled, token == activeToken else {
                    break
                }
                if response.cursor > cursor {
                    cursor = response.cursor
                    defaults.set(cursor, forKey: "eventCursor")
                }
                for event in response.events {
                    await handle(event: event)
                }
                await refreshPath()
                await coordinator.reconcilePendingUploadsIfNeeded()
            } catch {
                if Task.isCancelled {
                    break
                }
                let effect = ConnectionHealthPolicy.eventStreamFailed(
                    isUnauthorized: (error as? FerryAPIError) == .unauthorized
                )
                if effect == .clearPairing {
                    if token == activeToken {
                        await clearPairing(message: "配对已失效")
                    }
                    break
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, token == activeToken else {
                    break
                }
                let outcome = await refreshPath()
                if outcome != .applyOnline {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
                await coordinator.reconcilePendingUploadsIfNeeded()
            }
        }
    }

    private func handle(event: Event) async {
        switch event.type {
        case .clipboard:
            await refreshWindowsClipboard()
        case .file:
            await refreshFiles()
        }
    }

    func refreshWindowsClipboard() async {
        guard let client else {
            return
        }
        let activeToken = token
        do {
            let snapshot = try await client.latestClipboard(origin: .windows)
            await refreshWindowsClipboardHistory()
            _ = clipboardCardState.observe(latestWindowsSnapshotID: snapshot.id)
            let visibleID = clipboardCardState.visibleID
            persistClipboardCardState()
            windowsClipboard = visibleID == snapshot.id ? snapshot : nil
            await noteSuccessfulRequest()
        } catch FerryAPIError.http(let status, _, _) where status == 404 {
            await refreshWindowsClipboardHistory()
            _ = clipboardCardState.observe(latestWindowsSnapshotID: nil)
            persistClipboardCardState()
            windowsClipboard = nil
            await noteSuccessfulRequest()
        } catch {
            await handleRefreshError(
                error,
                expectedToken: activeToken
            )
        }
    }

    func refreshWindowsClipboardHistory() async {
        guard let client else {
            return
        }
        do {
            let response = try await client.clipboardHistory(
                origin: .windows,
                limit: 10
            )
            windowsClipboardHistory = response.items
        } catch {
            return
        }
    }

    func applyWindowsClipboardHistoryItem(
        _ item: ClipboardHistoryItem
    ) async {
        guard let client else {
            return
        }
        guard !isApplyingClipboard, !isSendingInput else {
            return
        }
        isApplyingClipboard = true
        operationMessage = nil
        defer {
            isApplyingClipboard = false
        }
        let snapshot = ClipboardSnapshot(
            id: item.id,
            origin: item.origin,
            createdAtUtc: item.createdAtUtc,
            complete: item.complete,
            sourceFileName: item.sourceFileName,
            representations: item.representations
        )
        do {
            var allowRelay = false
            var assets: [String: Data] = [:]
            for representation in snapshot.representations {
                let result = try await withRelayConsent(alreadyAllowed: allowRelay) { allow in
                    try await client.downloadClipboardAsset(
                        clipboardID: snapshot.id,
                        assetID: representation.assetId,
                        allowRelay: allow
                    )
                }
                allowRelay = result.allowRelay
                let data = result.value
                let digest = FileFingerprintBuilder.hex(SHA256.hash(data: data))
                guard Int64(data.count) == representation.length,
                      digest == representation.sha256.lowercased() else {
                    throw StoreOperationError.invalidClipboardAsset
                }
                assets[representation.assetId] = data
            }
            try ClipboardApplyService.apply(snapshot: snapshot, assets: assets)
            await noteSuccessfulRequest()
            operationMessage = "已复制到 iPhone 剪贴板"
        } catch {
            operationMessage = error.localizedDescription
        }
    }

    func deleteWindowsClipboardHistoryItem(_ item: ClipboardHistoryItem) async {
        guard let client else {
            return
        }
        do {
            try await client.deleteClipboard(id: item.id)
            windowsClipboardHistory.removeAll { $0.id == item.id }
            if windowsClipboard?.id == item.id {
                windowsClipboard = nil
            }
            await noteSuccessfulRequest()
        } catch {
            operationMessage = error.localizedDescription
        }
    }

    func clearWindowsClipboardHistory() async {
        guard let client, !isClearingClipboardHistory else {
            return
        }
        isClearingClipboardHistory = true
        defer {
            isClearingClipboardHistory = false
        }
        var failure: Error?
        for item in windowsClipboardHistory {
            do {
                try await client.deleteClipboard(id: item.id)
            } catch {
                failure = error
                break
            }
        }
        if failure == nil {
            windowsClipboardHistory = []
            windowsClipboard = nil
            await noteSuccessfulRequest()
            operationMessage = "已清空 Windows 剪贴板历史"
        } else if let failure {
            operationMessage = failure.localizedDescription
        }
        await refreshWindowsClipboardHistory()
    }

    private func uploadClipboard(assets: [ClipboardAssetPayload]) async throws {
        guard let client else {
            throw StoreOperationError.missingClient
        }
        let previousClipboard = windowsClipboard
        clipboardCardState.beginUpload()
        persistClipboardCardState()
        if windowsClipboard?.id != clipboardCardState.visibleID {
            windowsClipboard = nil
        }
        do {
            let representations = assets.map(\.representation)
            let request = CreateClipboardRequest(
                origin: .iphone,
                createdAtUtc: Date(),
                sourceFileName: nil,
                representations: representations
            )
            let created = try await withRelayConsent(alreadyAllowed: false) { allow in
                try await client.createClipboard(request, allowRelay: allow)
            }
            var allowRelay = created.allowRelay
            for asset in assets {
                let uploaded = try await withRelayConsent(alreadyAllowed: allowRelay) { allow in
                    try await client.uploadClipboardAsset(
                        clipboardID: created.value.id,
                        assetID: asset.assetId,
                        data: asset.data,
                        allowRelay: allow
                    )
                }
                allowRelay = uploaded.allowRelay
            }
            guard token != nil else {
                return
            }
            await noteSuccessfulRequest()
            clipboardCardState.completeUpload()
            persistClipboardCardState()
            if windowsClipboard?.id != clipboardCardState.visibleID {
                windowsClipboard = nil
            }
            await refreshWindowsClipboard()
        } catch {
            if token != nil {
                clipboardCardState.failUpload()
                persistClipboardCardState()
                if windowsClipboard?.id != clipboardCardState.visibleID {
                    windowsClipboard = clipboardCardState.visibleID == previousClipboard?.id
                        ? previousClipboard
                        : nil
                    if windowsClipboard == nil, clipboardCardState.visibleID != nil {
                        await refreshWindowsClipboard()
                    }
                }
            }
            throw error
        }
    }

    private func withRelayConsent<T>(
        alreadyAllowed: Bool,
        _ operation: (Bool) async throws -> T
    ) async throws -> (value: T, allowRelay: Bool) {
        do {
            return (try await operation(alreadyAllowed), alreadyAllowed)
        } catch FerryAPIError.relayRequired {
            guard await requestRelayConsent() else {
                throw StoreOperationError.relayDenied
            }
            return (try await operation(true), true)
        }
    }

    private func requestRelayConsent() async -> Bool {
        let prompt = RelayPrompt(message: relayPromptMessage())
        return await withCheckedContinuation { continuation in
            relayContinuations[prompt.id] = continuation
            relayQueue.append(prompt)
            showNextRelayPrompt()
        }
    }

    private func showNextRelayPrompt() {
        guard relayPrompt == nil, !relayQueue.isEmpty else {
            return
        }
        relayPrompt = relayQueue.removeFirst()
    }

    private func relayPromptMessage() -> String {
        switch pathInfo?.kind {
        case .derp:
            return "当前连接经由 DERP 中继，是否允许本次传输继续？"
        case .peerRelay:
            return "当前连接经由 Peer Relay，是否允许本次传输继续？"
        default:
            return "当前无法确认 Tailscale 直连，是否允许本次传输继续？"
        }
    }

    private func processSharedImports() async {
        guard !isProcessingSharedImports,
              let container = SharedStaging.containerURL() else {
            return
        }
        isProcessingSharedImports = true
        defer {
            isProcessingSharedImports = false
        }
        StagingCleanupService.cleanupTransient()

        let pendingRoot = SharedStaging.pendingRootURL(in: container)
        try? FileManager.default.createDirectory(
            at: pendingRoot,
            withIntermediateDirectories: true
        )
        let localBatches = (try? FileManager.default.contentsOfDirectory(
            at: AppPaths.sharedImports,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        for localBatch in localBatches {
            do {
                let pendingBatch = pendingRoot.appendingPathComponent(
                    localBatch.lastPathComponent,
                    isDirectory: true
                )
                if FileManager.default.fileExists(atPath: pendingBatch.path) {
                    try? FileManager.default.removeItem(at: localBatch)
                } else {
                    try moveDirectory(
                        from: localBatch,
                        to: pendingBatch
                    )
                }
            } catch {
                if token != nil {
                    operationMessage = error.localizedDescription
                }
            }
        }
        guard token != nil, client != nil else {
            return
        }
        let runner = ShareUploadRunner(
            containerURL: container,
            owner: "host-\(UUID().uuidString)"
        )
        let consent: @Sendable () async -> Bool = { [weak self] in
            let task = Task { @MainActor [weak self] in
                guard let self else {
                    return false
                }
                return await self.requestRelayConsent()
            }
            return await task.value
        }
        var result = await runner.processPendingBatches(
            allowRelay: consent
        )
        var takeoverAttempts = 0
        while result.busy > 0,
              isActive,
              token != nil,
              takeoverAttempts < 12 {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard isActive, token != nil else {
                return
            }
            takeoverAttempts += 1
            result = await runner.processPendingBatches(
                allowRelay: consent
            )
        }
        if result.unauthorized {
            await clearPairing(message: "配对已失效")
        } else if result.completed > 0 || result.pending > 0 || result.failed > 0 {
            await noteSuccessfulRequest()
            if result.relayDenied {
                operationMessage = "分享内容已保留，允许中继后继续发送"
            }
        }
    }

    private func flushPendingOpenURLs() async {
        while isActive, token != nil, !pendingOpenURLs.isEmpty, !isSendingInput {
            let urls = pendingOpenURLs
            pendingOpenURLs.removeAll()
            await sendFileURLs(urls)
        }
    }

    private func moveDirectory(from source: URL, to destination: URL) throws {
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        do {
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            try FileManager.default.copyItem(at: source, to: destination)
            try FileManager.default.removeItem(at: source)
        }
    }

    private func handleRefreshError(
        _ error: Error,
        expectedToken: String?
    ) async {
        let effect = ConnectionHealthPolicy.requestFailed(
            isUnauthorized: (error as? FerryAPIError) == .unauthorized
        )
        guard effect == .clearPairing, token == expectedToken else {
            return
        }
        await clearPairing(message: "配对已失效")
    }

    private func noteSuccessfulRequest() async {
        guard token != nil, client != nil else {
            return
        }
        pathProbeRevision &+= 1
        let effects = ConnectionHealthPolicy.requestSucceeded(
            hasConfirmedPath: pathInfo != nil
        )
        for effect in effects {
            switch effect {
            case .markOnline:
                phase = .online
            case .probePath:
                _ = await refreshPath()
            default:
                continue
            }
        }
    }

    private func clearPairing(message: String?) async {
        pathProbeRevision &+= 1
        eventTask?.cancel()
        eventTask = nil
        await coordinator.reset()
        if let container = SharedStaging.containerURL() {
            SharedCredentialStore.clear(containerURL: container)
            clearUnclaimedShareBatches(in: container)
        }
        KeychainStore.deleteToken()
        defaults.removeObject(forKey: "serverURL")
        defaults.removeObject(forKey: "serverName")
        defaults.set(Int64(0), forKey: "eventCursor")
        client = nil
        token = nil
        serverURL = nil
        serverName = ""
        windowsClipboard = nil
        clipboardCardState = WindowsClipboardCardState()
        persistClipboardCardState()
        pathInfo = nil
        cursor = 0
        phase = .unpaired
        isPaired = false
        operationMessage = message
        relayQueue.removeAll()
        relayPrompt = nil
        let waiters = relayContinuations
        relayContinuations.removeAll()
        waiters.values.forEach { $0.resume(returning: false) }
    }

    private func persistSharedCredentials(
        baseURL: URL,
        token: String
    ) {
        guard let container = SharedStaging.containerURL() else {
            return
        }
        let name = serverName.isEmpty
            ? (defaults.string(forKey: "serverName") ?? "")
            : serverName
        try? SharedCredentialStore.save(
            SharedPairingCredentials(
                baseURL: baseURL,
                serverName: name,
                token: token
            ),
            containerURL: container
        )
    }

    private func clearUnclaimedShareBatches(in container: URL) {
        let pendingRoot = SharedStaging.pendingRootURL(in: container)
        let batches = (try? FileManager.default.contentsOfDirectory(
            at: pendingRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        for batchURL in batches {
            guard let lease = try? ShareBatchProgressStore.tryAcquire(
                batchURL: batchURL,
                owner: "unpair-\(UUID().uuidString)"
            ) else {
                continue
            }
            try? FileManager.default.removeItem(at: batchURL)
            ShareBatchProgressStore.release(
                batchURL: batchURL,
                lease: lease
            )
        }
    }

    private func persistClipboardCardState() {
        if let staleID = clipboardCardState.staleID {
            defaults.set(staleID.uuidString, forKey: "staleWindowsClipboardID")
        } else {
            defaults.removeObject(forKey: "staleWindowsClipboardID")
        }
    }

    private func storedDeviceID() -> UUID {
        if let value = defaults.string(forKey: "deviceID"), let id = UUID(uuidString: value) {
            return id
        }
        let id = UUID()
        defaults.set(id.uuidString, forKey: "deviceID")
        return id
    }
}
