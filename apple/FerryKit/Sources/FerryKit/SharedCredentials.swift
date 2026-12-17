import Foundation

/**
 * 主应用与分享扩展共享的配对凭据
 */
public struct SharedPairingCredentials: Codable, Equatable, Sendable {
    public let baseURL: URL
    public let serverName: String
    public let token: String
    public let updatedAtUtc: Date

    public init(
        baseURL: URL,
        serverName: String,
        token: String,
        updatedAtUtc: Date = Date()
    ) {
        self.baseURL = baseURL
        self.serverName = serverName
        self.token = token
        self.updatedAtUtc = updatedAtUtc
    }
}

/**
 * 共享配对凭据读写错误
 */
public enum SharedCredentialError: Error, Equatable {
    case invalidServerURL
    case invalidToken
    case invalidPayload
}

/**
 * App Group 内受保护的配对凭据存储
 */
public enum SharedCredentialStore {
    public static func fileURL(in containerURL: URL) -> URL {
        directoryURL(in: containerURL)
            .appendingPathComponent("credentials.json")
    }

    public static func directoryURL(in containerURL: URL) -> URL {
        containerURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("ShareBridge", isDirectory: true)
    }

    public static func load(
        containerURL: URL
    ) throws -> SharedPairingCredentials? {
        let url = fileURL(in: containerURL)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        let data = try Data(contentsOf: url)
        let credentials: SharedPairingCredentials
        do {
            credentials = try FerryJSON.decoder().decode(
                SharedPairingCredentials.self,
                from: data
            )
        } catch {
            throw SharedCredentialError.invalidPayload
        }
        try validate(credentials)
        return credentials
    }

    public static func save(
        _ credentials: SharedPairingCredentials,
        containerURL: URL
    ) throws {
        try validate(credentials)
        let directory = directoryURL(in: containerURL)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDirectory = directory
        try? mutableDirectory.setResourceValues(values)

        let data = try FerryJSON.encoder().encode(credentials)
        let url = fileURL(in: containerURL)
        #if os(iOS)
        let writeOptions: Data.WritingOptions = [
            .atomic,
            .completeFileProtection
        ]
        #else
        let writeOptions: Data.WritingOptions = [.atomic]
        #endif
        try data.write(
            to: url,
            options: writeOptions
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
        var mutableFile = url
        try? mutableFile.setResourceValues(values)
    }

    public static func clear(containerURL: URL) {
        try? FileManager.default.removeItem(
            at: fileURL(in: containerURL)
        )
    }

    private static func validate(
        _ credentials: SharedPairingCredentials
    ) throws {
        guard
            credentials.baseURL.scheme?.lowercased() == "https",
            credentials.baseURL.host != nil
        else {
            throw SharedCredentialError.invalidServerURL
        }
        guard !credentials.token.isEmpty else {
            throw SharedCredentialError.invalidToken
        }
    }
}
