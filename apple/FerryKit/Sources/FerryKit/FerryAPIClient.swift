import Foundation

/**
 * Ferry API 错误
 */
public enum FerryAPIError: LocalizedError, Equatable, Sendable {
    case relayRequired
    case unauthorized
    case http(status: Int, code: String?, message: String?)
    case invalidResponse
    case missingCredentials

    public var errorDescription: String? {
        switch self {
        case .relayRequired:
            return "当前连接需要中继许可"
        case .unauthorized:
            return "配对已失效"
        case let .http(status, _, message):
            return message ?? "服务返回错误 \(status)"
        case .invalidResponse:
            return "服务响应无效"
        case .missingCredentials:
            return "尚未配对"
        }
    }
}

/**
 * Ferry HTTP 请求构造器
 */
public enum FerryRequestFactory {
    public static func makeURL(
        baseURL: URL,
        path: String,
        query: [URLQueryItem] = []
    ) throws -> URL {
        guard var components = URLComponents(
            url: baseURL,
            resolvingAgainstBaseURL: false
        ) else {
            throw FerryAPIError.invalidResponse
        }
        let cleanPath = path.trimmingCharacters(
            in: CharacterSet(charactersIn: "/")
        )
        components.path = "/api/v1/" + cleanPath
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else {
            throw FerryAPIError.invalidResponse
        }
        return url
    }

    public static func makeRequest(
        baseURL: URL,
        token: String?,
        path: String,
        method: String,
        query: [URLQueryItem] = [],
        accept: String = "application/json",
        contentType: String? = nil,
        timeout: TimeInterval = 30
    ) throws -> URLRequest {
        var request = URLRequest(
            url: try makeURL(
                baseURL: baseURL,
                path: path,
                query: query
            )
        )
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    public static func allowRelayQuery(_ allowRelay: Bool) -> [URLQueryItem] {
        [URLQueryItem(name: "allowRelay", value: allowRelay ? "true" : "false")]
    }
}

/**
 * Ferry API 客户端
 */
public actor FerryAPIClient {
    public let baseURL: URL
    private let token: String?
    private let session: URLSession

    public init(baseURL: URL, token: String?) {
        self.baseURL = baseURL
        self.token = token
        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        self.session = URLSession(configuration: configuration)
    }

    public func health() async throws -> HealthResponse {
        try await send(
            path: "health",
            method: "GET",
            authenticated: false
        )
    }

    public func pair(_ request: PairRequest) async throws -> PairResponse {
        var urlRequest = try FerryRequestFactory.makeRequest(
            baseURL: baseURL,
            token: nil,
            path: "pair",
            method: "POST",
            contentType: "application/json"
        )
        urlRequest.httpBody = try FerryJSON.encoder().encode(request)
        return try await execute(urlRequest, authenticated: false)
    }

    public func path() async throws -> PathInfo {
        try await send(path: "path", method: "GET")
    }

    public func unpair() async throws {
        try await sendEmpty(path: "unpair", method: "POST", timeout: 5)
    }

    public func events(
        after cursor: Int64,
        waitMilliseconds: Int = 25_000
    ) async throws -> EventsResponse {
        let query = [
            URLQueryItem(name: "cursor", value: String(cursor)),
            URLQueryItem(name: "waitMs", value: String(waitMilliseconds))
        ]
        return try await send(
            path: "events",
            method: "GET",
            query: query,
            timeout: Double(waitMilliseconds) / 1_000 + 15
        )
    }

    public func latestClipboard(
        origin: ClipboardOrigin
    ) async throws -> ClipboardSnapshot {
        try await send(
            path: "clipboard/latest",
            method: "GET",
            query: [URLQueryItem(name: "origin", value: origin.rawValue)]
        )
    }

    public func clipboardHistory(
        origin: ClipboardOrigin,
        limit: Int = 10
    ) async throws -> ClipboardHistoryResponse {
        try await send(
            path: "clipboard/recent",
            method: "GET",
            query: [
                URLQueryItem(name: "origin", value: origin.rawValue),
                URLQueryItem(name: "limit", value: String(limit))
            ]
        )
    }

    public func deleteClipboard(id: UUID) async throws {
        try await sendEmpty(
            path: "clipboard/\(id.uuidString)",
            method: "DELETE",
            timeout: 15
        )
    }

    public func clipboard(id: UUID) async throws -> ClipboardSnapshot {
        try await send(path: "clipboard/\(id.uuidString)", method: "GET")
    }

    public func createClipboard(
        _ request: CreateClipboardRequest,
        allowRelay: Bool
    ) async throws -> ClipboardSnapshot {
        var urlRequest = try FerryRequestFactory.makeRequest(
            baseURL: baseURL,
            token: token,
            path: "clipboard",
            method: "POST",
            query: FerryRequestFactory.allowRelayQuery(allowRelay),
            contentType: "application/json"
        )
        urlRequest.httpBody = try FerryJSON.encoder().encode(request)
        return try await execute(urlRequest)
    }

    public func uploadClipboardAsset(
        clipboardID: UUID,
        assetID: String,
        data: Data,
        allowRelay: Bool
    ) async throws -> ClipboardSnapshot {
        var urlRequest = try FerryRequestFactory.makeRequest(
            baseURL: baseURL,
            token: token,
            path: "clipboard/\(clipboardID.uuidString)/assets/\(assetID)",
            method: "PUT",
            query: FerryRequestFactory.allowRelayQuery(allowRelay),
            contentType: "application/octet-stream"
        )
        urlRequest.httpBody = data
        return try await execute(urlRequest, timeout: 300)
    }

    public func downloadClipboardAsset(
        clipboardID: UUID,
        assetID: String,
        allowRelay: Bool
    ) async throws -> Data {
        let request = try FerryRequestFactory.makeRequest(
            baseURL: baseURL,
            token: token,
            path: "clipboard/\(clipboardID.uuidString)/assets/\(assetID)",
            method: "GET",
            query: FerryRequestFactory.allowRelayQuery(allowRelay),
            accept: "application/octet-stream",
            timeout: 300
        )
        return try await executeData(request)
    }

    public func listFiles() async throws -> FileListResponse {
        try await send(path: "files", method: "GET")
    }

    public func file(id: UUID) async throws -> FileTransfer {
        try await send(path: "files/\(id.uuidString)", method: "GET")
    }

    public func createFile(
        _ request: CreateFileRequest,
        allowRelay: Bool
    ) async throws -> FileTransfer {
        var urlRequest = try FerryRequestFactory.makeRequest(
            baseURL: baseURL,
            token: token,
            path: "files",
            method: "POST",
            query: FerryRequestFactory.allowRelayQuery(allowRelay),
            contentType: "application/json"
        )
        urlRequest.httpBody = try FerryJSON.encoder().encode(request)
        return try await execute(urlRequest)
    }

    public func uploadFileChunk(
        id: UUID,
        index: Int,
        fromFile fileURL: URL,
        allowRelay: Bool,
        timeout: TimeInterval = 3_600
    ) async throws -> FileTransfer {
        let request = try FerryRequestFactory.makeRequest(
            baseURL: baseURL,
            token: token,
            path: "files/\(id.uuidString)/chunks/\(index)",
            method: "PUT",
            query: FerryRequestFactory.allowRelayQuery(allowRelay),
            contentType: "application/octet-stream",
            timeout: timeout
        )
        if token == nil {
            throw FerryAPIError.missingCredentials
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.upload(
                for: request,
                fromFile: fileURL
            )
        } catch let error as URLError {
            throw error
        } catch {
            throw FerryAPIError.invalidResponse
        }
        return try decodeResponse(data, response: response)
    }

    public func completeFile(
        id: UUID,
        allowRelay: Bool
    ) async throws -> FileTransfer {
        let request = try FerryRequestFactory.makeRequest(
            baseURL: baseURL,
            token: token,
            path: "files/\(id.uuidString)/complete",
            method: "POST",
            query: FerryRequestFactory.allowRelayQuery(allowRelay),
            timeout: 3_600
        )
        return try await execute(request, timeout: 3_600)
    }

    public func cancelFile(
        id: UUID,
        timeout: TimeInterval = 30
    ) async throws -> FileTransfer {
        let request = try FerryRequestFactory.makeRequest(
            baseURL: baseURL,
            token: token,
            path: "files/\(id.uuidString)/cancel",
            method: "POST",
            timeout: timeout
        )
        return try await execute(request)
    }

    public func deleteFile(id: UUID) async throws {
        try await sendEmpty(path: "files/\(id.uuidString)", method: "DELETE")
    }

    private func send<T: Decodable>(
        path: String,
        method: String,
        query: [URLQueryItem] = [],
        authenticated: Bool = true,
        timeout: TimeInterval = 30
    ) async throws -> T {
        let request = try FerryRequestFactory.makeRequest(
            baseURL: baseURL,
            token: authenticated ? token : nil,
            path: path,
            method: method,
            query: query,
            timeout: timeout
        )
        return try await execute(request, authenticated: authenticated)
    }

    private func sendEmpty(
        path: String,
        method: String,
        timeout: TimeInterval = 30
    ) async throws {
        let request = try FerryRequestFactory.makeRequest(
            baseURL: baseURL,
            token: token,
            path: path,
            method: method,
            timeout: timeout
        )
        _ = try await executeData(request)
    }

    private func execute<T: Decodable>(
        _ request: URLRequest,
        authenticated: Bool = true,
        timeout: TimeInterval? = nil
    ) async throws -> T {
        if authenticated, token == nil {
            throw FerryAPIError.missingCredentials
        }
        var request = request
        if let timeout {
            request.timeoutInterval = timeout
        }
        let data = try await executeData(request)
        return try decodeResponse(data, response: nil)
    }

    private func decodeResponse<T: Decodable>(
        _ data: Data,
        response: URLResponse?
    ) throws -> T {
        if let response {
            guard let httpResponse = response as? HTTPURLResponse else {
                throw FerryAPIError.invalidResponse
            }
            try validate(httpResponse, data: data)
        }
        do {
            return try FerryJSON.decoder().decode(T.self, from: data)
        } catch {
            throw FerryAPIError.invalidResponse
        }
    }

    private func executeData(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            throw error
        } catch {
            throw FerryAPIError.invalidResponse
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw FerryAPIError.invalidResponse
        }
        try validate(httpResponse, data: data)
        return data
    }

    private func validate(
        _ response: HTTPURLResponse,
        data: Data
    ) throws {
        guard (200..<300).contains(response.statusCode) else {
            let apiError = try? FerryJSON.decoder().decode(
                ApiError.self,
                from: data
            )
            if response.statusCode == 409,
               apiError?.code == "relay_required" {
                throw FerryAPIError.relayRequired
            }
            if response.statusCode == 401 {
                throw FerryAPIError.unauthorized
            }
            throw FerryAPIError.http(
                status: response.statusCode,
                code: apiError?.code,
                message: apiError?.message
            )
        }
    }
}
