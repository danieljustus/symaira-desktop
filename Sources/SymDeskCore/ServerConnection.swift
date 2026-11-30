import CryptoKit
import Foundation
import Security
import SymairaKeychain

public enum ServerConnectionError: LocalizedError {
    case invalidURL
    case missingConfiguration
    case invalidResponse
    case server(status: Int, message: String)
    case keychain(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Enter a valid http:// or https:// Symaira Server URL."
        case .missingConfiguration:
            return "No Symaira Server connection is configured."
        case .invalidResponse:
            return "The server returned an invalid response."
        case .server(let status, let message):
            return "Server error \(status): \(message)"
        case .keychain(let status):
            return "The connection token could not be stored in Keychain (\(status))."
        }
    }
}

public struct ServerConnection: Equatable, Sendable {
    public let url: URL
    public let token: String

    public init(url: URL, token: String) {
        self.url = url
        self.token = token
    }
}

public enum ServerConnectionConfig {
    private static let urlKey = "symdesk.server.url.v1"
    // The macOS app has no keychain-access-groups entitlement, so it must use
    // the login keychain; the data-protection keychain would reject every
    // write with errSecMissingEntitlement.
    // The renamed product uses `com.symaira.server`. The old item is copied
    // once by `ServerTokenMigration` (which keeps the old service for
    // rollback); the login keychain is still required on macOS.
    public static let keychain = KeychainServerTokenStore()
    /// The launch-time step is guarded here; `connection()` never touches it.
    public static let migrationOnce = ServerTokenMigrationOnce()

    #if DEBUG
    internal static func resetMigrationForTesting() {
        migrationOnce.resetForTesting()
    }
    #endif

    /// Set only when a token actually needs re-entry; cleared after a
    /// successful copy (or when a new token was already present).
    public static let reentryHintKey = "symaira.server.tokenReentryHint"

    @discardableResult
    public static func migrateTokenIfNeeded(
        store: any ServerTokenStoring = keychain,
        defaults: any PreferenceKeyValueStoring = UserDefaults.standard
    ) -> ServerTokenMigration.Result {
        migrationOnce.attemptOnce {
            let result = ServerTokenMigration.migrateIfNeeded(
                legacyService: ServerTokenMigration.legacyMacService,
                newService: ServerTokenMigration.newMacService,
                store: store, defaults: defaults)
            if result.needsReentry {
                defaults.set(ServerTokenMigration.reentryHint, forKey: reentryHintKey)
            } else {
                defaults.removeObject(forKey: reentryHintKey)
            }
            return result
        } ?? {
            var skipped = ServerTokenMigration.Result()
            skipped.alreadyMigrated = true
            return skipped
        }()
    }

    public static func tokenReentryHint(in defaults: any PreferenceKeyValueStoring = UserDefaults.standard) -> String? {
        defaults.string(forKey: reentryHintKey)
    }

    public static func hasConnection(
        store: any ServerTokenStoring = keychain,
        defaults: any PreferenceKeyValueStoring = UserDefaults.standard
    ) -> Bool {
        connection(store: store, defaults: defaults) != nil
    }

    public static var hasConnection: Bool {
        hasConnection(store: keychain, defaults: UserDefaults.standard)
    }

    /// Read-only. The keychain copy is an explicit launch-time step in
    /// `main.swift`; view bodies and helpers call this freely without ever
    /// re-attempting a denied copy (N1).
    public static func connection(
        store: any ServerTokenStoring = keychain,
        defaults: any PreferenceKeyValueStoring = UserDefaults.standard
    ) -> ServerConnection? {
        guard let rawURL = defaults.string(forKey: urlKey),
              let url = normalizedURL(rawURL),
              let token = try? store.readToken(
                  service: ServerTokenMigration.newMacService,
                  account: ServerTokenMigration.account), !token.isEmpty else {
            return nil
        }
        return ServerConnection(url: url, token: token)
    }

    public static func save(url rawURL: String, token: String) throws {
        guard let url = normalizedURL(rawURL) else { throw ServerConnectionError.invalidURL }
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedToken.count >= 32 else {
            throw ServerConnectionError.server(status: 0, message: "The token must contain at least 32 characters.")
        }
        try writeToken(trimmedToken)
        UserDefaults.standard.set(url.absoluteString, forKey: urlKey)
        VaultConfig.resetLocalVault()
    }

    public static func reset() {
        UserDefaults.standard.removeObject(forKey: urlKey)
        keychain.deleteToken(
            service: ServerTokenMigration.newMacService,
            account: ServerTokenMigration.account
        )
    }

    public static func normalizedURL(_ value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              components.scheme == "http" || components.scheme == "https",
              components.host != nil,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else { return nil }
        components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard components.path.isEmpty else { return nil }
        return components.url
    }

    private static func writeToken(_ token: String) throws {
        do {
            try keychain.saveToken(
                token,
                service: ServerTokenMigration.newMacService,
                account: ServerTokenMigration.account
            )
        } catch let error as SymairaKeychainError {
            if case .saveFailed(let status) = error { throw ServerConnectionError.keychain(status) }
            throw error
        }
    }
}

public final class RemoteDeskClient: @unchecked Sendable {
    private let connection: ServerConnection
    private let session: URLSession

    public init(connection: ServerConnection, session: URLSession = .shared) {
        self.connection = connection
        self.session = session
    }

    public func status() async throws -> DeskStatus {
        let data = try await request(path: "/api/v1/status")
        return try JSONDecoder().decode(DeskStatus.self, from: data)
    }

    public func command(arguments: [String], stdin: String = "") async throws -> Data {
        let payload = try JSONEncoder().encode(CommandRequest(arguments: arguments, stdin: stdin))
        return try await request(path: "/api/v1/command", method: "POST", body: payload, contentType: "application/json")
    }

    /// Streams a remote command's newline-delimited JSON output line by
    /// line as the server produces it (see `POST /api/v1/command` on
    /// `ask`/`transform`), instead of waiting for the full response body.
    /// The stream is cancelled by cancelling the enclosing `Task`, which
    /// aborts the underlying `URLSessionTask` and lets the server observe
    /// the disconnect and kill its subprocess.
    public func commandStream(arguments: [String], stdin: String = "") -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let payload = try JSONEncoder().encode(CommandRequest(arguments: arguments, stdin: stdin))
                    var request = try makeRequest(path: "/api/v1/command", method: "POST")
                    request.httpBody = payload
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let httpResponse = response as? HTTPURLResponse else {
                        throw ServerConnectionError.invalidResponse
                    }
                    guard (200..<300).contains(httpResponse.statusCode) else {
                        var body = Data()
                        for try await byte in bytes { body.append(byte) }
                        let payload = try? JSONDecoder().decode(ErrorPayload.self, from: body)
                        throw ServerConnectionError.server(status: httpResponse.statusCode, message: payload?.error ?? "Unknown error")
                    }
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        continuation.yield(line)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func noteContent(path: String) async throws -> String {
        let data = try await request(path: "/api/v1/files", query: [URLQueryItem(name: "path", value: path)])
        return String(decoding: data, as: UTF8.self)
    }

    public func saveNote(path: String, content: String) async throws {
        _ = try await request(
            path: "/api/v1/files",
            query: [URLQueryItem(name: "path", value: path)],
            method: "PUT",
            body: Data(content.utf8),
            contentType: "text/markdown; charset=utf-8"
        )
    }

    public func jobs() async throws -> Data {
        try await request(path: "/api/v1/jobs")
    }

    public func jobs(limit: Int, offset: Int) async throws -> Data {
        try await request(path: "/api/v1/jobs", query: [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset)),
        ])
    }

    public func retryJob(id: String) async throws {
        _ = try await request(path: "/api/v1/jobs/retry", query: [URLQueryItem(name: "id", value: id)], method: "POST")
    }

    public func ingest(fileURL: URL) async throws -> String {
        let boundary = "Symaira-\(UUID().uuidString)"
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".multipart")
        FileManager.default.createFile(atPath: temporary.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(escapedFilename(fileURL.lastPathComponent))\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        let input = try FileHandle(forReadingFrom: fileURL)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty {
            try handle.write(contentsOf: chunk)
        }
        try handle.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        try handle.synchronize()

        var request = try makeRequest(path: "/api/v1/ingest", method: "POST")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.upload(for: request, fromFile: temporary)
        try validate(response: response, data: data)
        let result = try JSONDecoder().decode(RemoteJob.self, from: data)
        return result.id
    }

    public func cachedFile(path: String) async throws -> URL {
        let cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SymairaRemote", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        let output = cacheRoot.appendingPathComponent(digest + "-" + URL(fileURLWithPath: path).lastPathComponent)
        let data = try await request(path: "/api/v1/files", query: [URLQueryItem(name: "path", value: path)])
        try data.write(to: output, options: .atomic)
        return output
    }

    private struct CommandRequest: Codable {
        let arguments: [String]
        let stdin: String
    }

    private struct RemoteJob: Codable {
        let id: String
    }

    private func request(
        path: String,
        query: [URLQueryItem] = [],
        method: String = "GET",
        body: Data? = nil,
        contentType: String? = nil
    ) async throws -> Data {
        var request = try makeRequest(path: path, query: query, method: method)
        request.httpBody = body
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: request)
        try validate(response: response, data: data)
        return data
    }

    private func makeRequest(path: String, query: [URLQueryItem] = [], method: String) throws -> URLRequest {
        guard var components = URLComponents(url: connection.url.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw ServerConnectionError.invalidURL
        }
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw ServerConnectionError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 300
        request.setValue("Bearer \(connection.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func validate(response: URLResponse, data: Data) throws {
        guard let response = response as? HTTPURLResponse else { throw ServerConnectionError.invalidResponse }
        guard (200..<300).contains(response.statusCode) else {
            let payload = try? JSONDecoder().decode(ErrorPayload.self, from: data)
            throw ServerConnectionError.server(status: response.statusCode, message: payload?.error ?? "Unknown error")
        }
    }

    private struct ErrorPayload: Codable { let error: String }

    private func escapedFilename(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "_").replacingOccurrences(of: "\"", with: "_")
    }
}
