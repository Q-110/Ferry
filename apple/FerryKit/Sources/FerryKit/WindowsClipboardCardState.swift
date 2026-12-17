import Foundation

public struct WindowsClipboardCardState: Equatable, Sendable {
    public private(set) var latestObservedID: UUID?
    public private(set) var staleID: UUID?
    public private(set) var uploadHiddenID: UUID?
    public private(set) var isUploading = false

    private var rollbackStaleID: UUID?
    private var rollbackLatestObservedID: UUID?

    public init(staleID: UUID? = nil) {
        self.staleID = staleID
    }

    public var visibleID: UUID? {
        guard let latestObservedID else {
            return nil
        }
        if latestObservedID == uploadHiddenID || latestObservedID == staleID {
            return nil
        }
        return latestObservedID
    }

    @discardableResult
    public mutating func observe(latestWindowsSnapshotID: UUID?) -> Bool {
        let previous = self
        latestObservedID = latestWindowsSnapshotID
        if let latestWindowsSnapshotID, latestWindowsSnapshotID != staleID {
            staleID = nil
        }
        return self != previous
    }

    public mutating func beginUpload() {
        guard !isUploading else {
            return
        }
        isUploading = true
        rollbackStaleID = staleID
        rollbackLatestObservedID = latestObservedID
        uploadHiddenID = visibleID
    }

    public mutating func completeUpload() {
        guard isUploading else {
            return
        }
        if let uploadHiddenID {
            staleID = uploadHiddenID
        }
        clearRollback()
    }

    public mutating func failUpload() {
        guard isUploading else {
            return
        }
        if latestObservedID == rollbackLatestObservedID {
            staleID = rollbackStaleID
            latestObservedID = rollbackLatestObservedID
        }
        clearRollback()
    }

    private mutating func clearRollback() {
        isUploading = false
        uploadHiddenID = nil
        rollbackStaleID = nil
        rollbackLatestObservedID = nil
    }
}
