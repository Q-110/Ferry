import Foundation

public struct PairingLink: Equatable, Sendable {
    public let serverURL: URL
    public let code: String

    public init(serverURL: URL, code: String) throws {
        guard
            serverURL.scheme?.lowercased() == "https",
            serverURL.host != nil
        else {
            throw PairingLinkError.invalidServerURL
        }
        guard code.count == 8, code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            throw PairingLinkError.invalidCode
        }

        var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false)
        components?.path = ""
        components?.query = nil
        components?.fragment = nil
        guard let normalized = components?.url else {
            throw PairingLinkError.invalidServerURL
        }

        self.serverURL = normalized
        self.code = code.uppercased()
    }

    public static func parse(_ rawValue: String) throws -> PairingLink {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed) else {
            throw PairingLinkError.malformedLink
        }
        guard components.scheme?.lowercased() == "ferry", components.host?.lowercased() == "pair" else {
            throw PairingLinkError.malformedLink
        }
        guard
            let serverValue = components.queryItems?.first(where: { $0.name == "url" })?.value,
            let serverURL = URL(string: serverValue),
            let code = components.queryItems?.first(where: { $0.name == "code" })?.value
        else {
            throw PairingLinkError.malformedLink
        }
        return try PairingLink(serverURL: serverURL, code: code)
    }
}

public enum PairingLinkError: LocalizedError, Equatable {
    case malformedLink
    case invalidServerURL
    case invalidCode

    public var errorDescription: String? {
        switch self {
        case .malformedLink:
            return "配对链接格式不正确"
        case .invalidServerURL:
            return "配对地址必须使用 HTTPS"
        case .invalidCode:
            return "配对码应为八位字母或数字"
        }
    }
}

public enum RelayPolicy {
    public static func requiresConsent(for kind: PathKind) -> Bool {
        kind != .direct
    }

    public static func requiresConsent(for path: PathInfo?) -> Bool {
        guard let path else {
            return true
        }
        return requiresConsent(for: path.kind)
    }
}
