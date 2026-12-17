import Foundation

/**
 * 连接健康状态需要执行的动作
 */
public enum ConnectionHealthEffect: Equatable, Sendable {
    case none
    case probePath
    case markOnline
    case clearPairing
}

/**
 * 权威路径探测结果是否仍可应用
 */
public enum ConnectionPathProbeApplication: Equatable, Sendable {
    case applyOnline
    case applyOffline
    case discardSuperseded
}

/**
 * 连接状态与错误归类规则
 */
public enum ConnectionHealthPolicy {
    public static func eventStreamFailed(
        isUnauthorized: Bool
    ) -> ConnectionHealthEffect {
        isUnauthorized ? .clearPairing : .probePath
    }

    public static func requestFailed(
        isUnauthorized: Bool
    ) -> ConnectionHealthEffect {
        isUnauthorized ? .clearPairing : .none
    }

    public static func pathProbeApplication(
        isLatest: Bool,
        succeeded: Bool
    ) -> ConnectionPathProbeApplication {
        if !isLatest {
            return .discardSuperseded
        }
        return succeeded ? .applyOnline : .applyOffline
    }

    public static func requestSucceeded(
        hasConfirmedPath: Bool
    ) -> [ConnectionHealthEffect] {
        if hasConfirmedPath {
            return [.markOnline]
        }
        return [.markOnline, .probePath]
    }
}
