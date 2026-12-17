import Foundation

public enum CompletionGatePolicy {
    public static func mayRelease(
        eventsFinished: Bool,
        processingReady: Bool,
        gateOpen: Bool,
        hasOutcomeHandler: Bool,
        pendingOutcomeCount: Int,
        pendingProcessingCount: Int
    ) -> Bool {
        eventsFinished
            && processingReady
            && gateOpen
            && hasOutcomeHandler
            && pendingOutcomeCount == 0
            && pendingProcessingCount == 0
    }
}
