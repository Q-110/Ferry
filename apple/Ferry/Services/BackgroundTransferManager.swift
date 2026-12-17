import FerryKit
import Foundation

struct ChunkTaskDescriptor: Equatable, Sendable {
    let direction: TransferDirection
    let transferID: UUID
    let chunkIndex: Int

    init(direction: TransferDirection, transferID: UUID, chunkIndex: Int) {
        self.direction = direction
        self.transferID = transferID
        self.chunkIndex = chunkIndex
    }

    init?(taskDescription: String) {
        let parts = taskDescription.split(separator: "|", omittingEmptySubsequences: false)
        guard
            parts.count == 4,
            parts[0] == "FerryChunk",
            let direction = TransferDirection(rawValue: String(parts[1])),
            let id = UUID(uuidString: String(parts[2])),
            let index = Int(parts[3]),
            index >= 0
        else {
            return nil
        }
        self.init(direction: direction, transferID: id, chunkIndex: index)
    }

    var taskDescription: String {
        "FerryChunk|\(direction.rawValue)|\(transferID.uuidString)|\(chunkIndex)"
    }

    var key: String {
        "\(direction.rawValue)|\(transferID.uuidString)|\(chunkIndex)"
    }
}

struct ChunkTaskOutcome: Sendable {
    let descriptor: ChunkTaskDescriptor
    let success: Bool
    let relayRequired: Bool
    let errorMessage: String?
}

private final class CompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false

    func markCompleted() {
        lock.lock()
        completed = true
        lock.unlock()
    }

    var isCompleted: Bool {
        lock.lock()
        defer {
            lock.unlock()
        }
        return completed
    }
}

final class BackgroundTransferManager: NSObject {
    static let shared = BackgroundTransferManager()
    static let sessionIdentifier = "com.ferry.ios.transfer"

    private var session: URLSession!
    private let delegateQueue: OperationQueue
    private let stateLock = NSLock()
    private var activeDescriptions = Set<String>()
    private var activeVersions: [String: UUID] = [:]
    private var activeTaskIDByKey: [String: Int] = [:]
    private var keyByTaskIdentifier: [Int: String] = [:]
    private var finishedTaskIdentifiers = Set<Int>()
    private var outcomeHandler: ((ChunkTaskOutcome) -> Task<Void, Never>)?
    private var progressHandler: ((String, Int64, Int64) -> Void)?
    private var pendingOutcomes: [ChunkTaskOutcome] = []
    private var pendingProcessingCount = 0
    private var pendingCompletion: (() -> Void)?
    private var didFinishEvents = false
    private var backgroundProcessingReady = false
    private var backgroundProcessingGateOpen = false
    private var cancelsAllTasks = false
    private var canceledTransferIDs = Set<UUID>()
    private var downloadErrors: [Int: String] = [:]

    private override init() {
        let queue = OperationQueue()
        queue.name = "com.ferry.ios.background-delegate"
        queue.maxConcurrentOperationCount = 1
        self.delegateQueue = queue
        super.init()
        let configuration = URLSessionConfiguration.background(
            withIdentifier: Self.sessionIdentifier
        )
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        configuration.allowsCellularAccess = true

        session = URLSession(
            configuration: configuration,
            delegate: self,
            delegateQueue: delegateQueue
        )
    }

    var activeKeys: Set<String> {
        stateLock.lock()
        defer {
            stateLock.unlock()
        }
        return activeDescriptions
    }

    func setOutcomeHandler(_ handler: @escaping (ChunkTaskOutcome) -> Task<Void, Never>) {
        stateLock.lock()
        outcomeHandler = handler
        let queued = pendingOutcomes
        pendingOutcomes.removeAll()
        pendingProcessingCount += queued.count
        let completion = takeCompletionIfAllowedLocked()
        stateLock.unlock()

        for outcome in queued {
            DispatchQueue.main.async {
                let task = handler(outcome)
                Task {
                    _ = await task.value
                    self.outcomeTaskFinished()
                }
            }
        }
        if let completion {
            DispatchQueue.main.async {
                completion()
            }
        }
    }

    func setProgressHandler(_ handler: @escaping (String, Int64, Int64) -> Void) {
        stateLock.lock()
        progressHandler = handler
        stateLock.unlock()
    }

    func openBackgroundProcessingGate() {
        stateLock.lock()
        backgroundProcessingGateOpen = true
        let completion = takeCompletionIfAllowedLocked()
        stateLock.unlock()

        if let completion {
            DispatchQueue.main.async {
                completion()
            }
        }
    }

    func closeBackgroundProcessingGate() {
        stateLock.lock()
        backgroundProcessingGateOpen = false
        backgroundProcessingReady = false
        stateLock.unlock()
    }

    func markBackgroundProcessingReady() {
        stateLock.lock()
        backgroundProcessingReady = true
        let completion = takeCompletionIfAllowedLocked()
        stateLock.unlock()

        if let completion {
            DispatchQueue.main.async {
                completion()
            }
        }
    }

    private func takeCompletionIfAllowedLocked() -> (() -> Void)? {
        let mayRelease = CompletionGatePolicy.mayRelease(
            eventsFinished: didFinishEvents,
            processingReady: backgroundProcessingReady,
            gateOpen: backgroundProcessingGateOpen,
            hasOutcomeHandler: outcomeHandler != nil,
            pendingOutcomeCount: pendingOutcomes.count,
            pendingProcessingCount: pendingProcessingCount
        )
        guard mayRelease else {
            return nil
        }
        let completion = pendingCompletion
        pendingCompletion = nil
        return completion
    }

    func setBackgroundCompletionHandler(_ handler: @escaping () -> Void) {
        stateLock.lock()
        pendingCompletion = handler
        didFinishEvents = false
        stateLock.unlock()
    }

    func loadExistingTasks() async -> Set<String> {
        stateLock.lock()
        let versionsBefore = activeVersions
        stateLock.unlock()

        let tasks = await allTasks()
        let taskKeys = tasks.compactMap { task -> (Int, String)? in
            guard let description = task.taskDescription,
                  let descriptor = ChunkTaskDescriptor(taskDescription: description) else {
                return nil
            }
            return (task.taskIdentifier, descriptor.key)
        }

        stateLock.lock()
        var snapshotKeys = Set<String>()
        for (taskIdentifier, key) in taskKeys {
            guard !finishedTaskIdentifiers.contains(taskIdentifier) else {
                continue
            }
            snapshotKeys.insert(key)
            keyByTaskIdentifier[taskIdentifier] = key
            if activeDescriptions.contains(key) {
                if activeTaskIDByKey[key] == nil {
                    activeTaskIDByKey[key] = taskIdentifier
                }
            } else {
                activeDescriptions.insert(key)
                activeVersions[key] = UUID()
                activeTaskIDByKey[key] = taskIdentifier
            }
        }
        for (key, version) in versionsBefore
            where !snapshotKeys.contains(key) && activeVersions[key] == version {
            activeDescriptions.remove(key)
            activeVersions.removeValue(forKey: key)
            activeTaskIDByKey.removeValue(forKey: key)
        }
        stateLock.unlock()
        return snapshotKeys
    }

    func scheduleUpload(
        request: URLRequest,
        fromFile fileURL: URL,
        descriptor: ChunkTaskDescriptor
    ) -> Bool {
        schedule(descriptor: descriptor) {
            session.uploadTask(with: request, fromFile: fileURL)
        }
    }

    func scheduleDownload(
        request: URLRequest,
        descriptor: ChunkTaskDescriptor
    ) -> Bool {
        schedule(descriptor: descriptor) {
            session.downloadTask(with: request)
        }
    }

    private func schedule(
        descriptor: ChunkTaskDescriptor,
        makeTask: () -> URLSessionTask
    ) -> Bool {
        let key = descriptor.key
        stateLock.lock()
        guard
            !cancelsAllTasks,
            !canceledTransferIDs.contains(descriptor.transferID),
            !activeDescriptions.contains(key)
        else {
            stateLock.unlock()
            return false
        }
        let task = makeTask()
        task.taskDescription = descriptor.taskDescription
        activeDescriptions.insert(key)
        activeVersions[key] = UUID()
        activeTaskIDByKey[key] = task.taskIdentifier
        keyByTaskIdentifier[task.taskIdentifier] = key
        stateLock.unlock()
        task.resume()
        return true
    }

    func cancelTransferAndWait(id: UUID) async {
        stateLock.lock()
        canceledTransferIDs.insert(id)
        stateLock.unlock()

        let tasks = await allTasks()
        for task in tasks {
            guard let description = task.taskDescription,
                  let descriptor = ChunkTaskDescriptor(taskDescription: description),
                  descriptor.transferID == id else {
                continue
            }
            task.cancel()
        }

        for _ in 0..<100 {
            let remaining = await allTasks()
            let taskStillPresent = remaining.contains { task in
                guard let description = task.taskDescription,
                      let descriptor = ChunkTaskDescriptor(taskDescription: description) else {
                    return false
                }
                return descriptor.transferID == id
            }
            let activeStillPresent = activeKeys.contains {
                $0.contains(id.uuidString)
            }
            if !taskStillPresent, !activeStillPresent {
                break
            }
            await waitForCancellationPoll()
        }
        await drainDelegateCallbacks()
    }

    func cancelAllAndWait() async {
        stateLock.lock()
        cancelsAllTasks = true
        stateLock.unlock()

        let tasks = await allTasks()
        stateLock.lock()
        for task in tasks {
            if let description = task.taskDescription,
               let descriptor = ChunkTaskDescriptor(taskDescription: description) {
                canceledTransferIDs.insert(descriptor.transferID)
            }
        }
        stateLock.unlock()
        tasks.forEach { $0.cancel() }

        for _ in 0..<100 {
            let remaining = await allTasks()
            if remaining.isEmpty, activeKeys.isEmpty {
                break
            }
            await waitForCancellationPoll()
        }
        await drainDelegateCallbacks()
    }

    private func waitForCancellationPoll() async {
        if Task.isCancelled {
            await Task.yield()
        } else {
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    func allowNewTasks() {
        stateLock.lock()
        cancelsAllTasks = false
        canceledTransferIDs.removeAll()
        stateLock.unlock()
    }

    private func drainDelegateCallbacks() async {
        let flag = CompletionFlag()
        delegateQueue.addOperation {
            flag.markCompleted()
        }
        for _ in 0..<100 {
            if flag.isCompleted {
                return
            }
            await waitForCancellationPoll()
        }
    }

    private func allTasks() async -> [URLSessionTask] {
        await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in
                continuation.resume(returning: tasks)
            }
        }
    }

    private func deliverOutcome(_ outcome: ChunkTaskOutcome) {
        var handler: ((ChunkTaskOutcome) -> Task<Void, Never>)?
        stateLock.lock()
        if let outcomeHandler {
            handler = outcomeHandler
            pendingProcessingCount += 1
        } else {
            pendingOutcomes.append(outcome)
        }
        stateLock.unlock()

        if let handler {
            DispatchQueue.main.async {
                let task = handler(outcome)
                Task {
                    _ = await task.value
                    self.outcomeTaskFinished()
                }
            }
        }
    }

    private func outcomeTaskFinished() {
        stateLock.lock()
        pendingProcessingCount = max(0, pendingProcessingCount - 1)
        let completion = takeCompletionIfAllowedLocked()
        stateLock.unlock()

        if let completion {
            DispatchQueue.main.async {
                completion()
            }
        }
    }

    private func deliverProgress(key: String, sent: Int64, expected: Int64) {
        stateLock.lock()
        let handler = progressHandler
        stateLock.unlock()
        guard let handler else {
            return
        }
        DispatchQueue.main.async {
            handler(key, sent, expected)
        }
    }
}

extension BackgroundTransferManager: URLSessionDelegate, URLSessionTaskDelegate, URLSessionDownloadDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard let description = task.taskDescription,
              let descriptor = ChunkTaskDescriptor(taskDescription: description) else {
            return
        }
        deliverProgress(
            key: descriptor.key,
            sent: totalBytesSent,
            expected: totalBytesExpectedToSend
        )
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let description = downloadTask.taskDescription,
              let descriptor = ChunkTaskDescriptor(taskDescription: description) else {
            return
        }
        deliverProgress(
            key: descriptor.key,
            sent: totalBytesWritten,
            expected: totalBytesExpectedToWrite
        )
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let description = downloadTask.taskDescription,
              let descriptor = ChunkTaskDescriptor(taskDescription: description),
              descriptor.direction == .toiPhone,
              let response = downloadTask.response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode) else {
            return
        }
        stateLock.lock()
        let isCanceled = cancelsAllTasks || canceledTransferIDs.contains(descriptor.transferID)
        stateLock.unlock()
        guard !isCanceled else {
            return
        }
        do {
            let destination = AppPaths.incomingChunkFile(
                descriptor.transferID,
                index: descriptor.chunkIndex
            )
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            downloadErrors[downloadTask.taskIdentifier] = "无法保存下载分块"
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let description = task.taskDescription,
              let descriptor = ChunkTaskDescriptor(taskDescription: description) else {
            return
        }

        stateLock.lock()
        finishedTaskIdentifiers.insert(task.taskIdentifier)
        let mappedKey = keyByTaskIdentifier.removeValue(forKey: task.taskIdentifier)
        let activeKey = mappedKey ?? descriptor.key
        if activeTaskIDByKey[activeKey] == task.taskIdentifier {
            activeDescriptions.remove(activeKey)
            activeVersions.removeValue(forKey: activeKey)
            activeTaskIDByKey.removeValue(forKey: activeKey)
        }
        stateLock.unlock()

        let status = (task.response as? HTTPURLResponse)?.statusCode
        let outcome: ChunkTaskOutcome

        if let error {
            let message = (error as? URLError)?.code == .cancelled
                ? "已取消"
                : error.localizedDescription
            outcome = ChunkTaskOutcome(
                descriptor: descriptor,
                success: false,
                relayRequired: false,
                errorMessage: message
            )
        } else if status == 409 {
            outcome = ChunkTaskOutcome(
                descriptor: descriptor,
                success: false,
                relayRequired: true,
                errorMessage: nil
            )
        } else if let status, (200..<300).contains(status) {
            let downloadError = downloadErrors.removeValue(forKey: task.taskIdentifier)
            outcome = ChunkTaskOutcome(
                descriptor: descriptor,
                success: downloadError == nil,
                relayRequired: false,
                errorMessage: downloadError
            )
        } else {
            let message = status.map { "服务返回错误 \($0)" } ?? "传输响应无效"
            outcome = ChunkTaskOutcome(
                descriptor: descriptor,
                success: false,
                relayRequired: false,
                errorMessage: message
            )
        }
        deliverOutcome(outcome)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        stateLock.lock()
        didFinishEvents = true
        let completion = takeCompletionIfAllowedLocked()
        stateLock.unlock()

        if let completion {
            DispatchQueue.main.async {
                completion()
            }
        }
    }
}
