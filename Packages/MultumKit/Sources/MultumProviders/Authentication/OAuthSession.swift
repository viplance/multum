import Foundation
import OSLog
import MultumCore

/// Direct OAuth refresh for explicitly configured API accounts. Web sessions use
/// the provider's own browser client instead. No client credentials are embedded.
actor OAuthSession {
    struct Configuration: Sendable {
        let endpoint: URL
        let basicClientAuthentication: Bool
        static let google = Configuration(endpoint: URL(string: "https://oauth2.googleapis.com/token")!, basicClientAuthentication: false)
        static let microsoftMail = Configuration(endpoint: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!, basicClientAuthentication: false)
        static let zoom = Configuration(endpoint: URL(string: "https://zoom.us/oauth/token")!, basicClientAuthentication: true)
    }
    private let configuration: Configuration
    private let keychain: KeychainStore?
    private let transport: URLSession
    private var pending: [UUID: Task<AccountCredentials, Error>] = [:]
    private var failures: [UUID: (secrets: [String: String], date: Date)] = [:]
    private let logger = Logger(subsystem: "enotix.MultumChat", category: "OAuthSession")

    init(configuration: Configuration, keychain: KeychainStore?, transport: URLSession = .shared) {
        self.configuration = configuration
        self.keychain = keychain
        self.transport = transport
    }

    private func latest(_ account: Account, _ supplied: AccountCredentials) -> AccountCredentials {
        keychain?.load(for: account.id) ?? supplied
    }

    func credentials(account: Account, supplied: AccountCredentials, force: Bool = false) async throws -> AccountCredentials {
        let current = latest(account, supplied)
        let token = current.secrets["accessToken"] ?? ""
        if force, !token.isEmpty, token != supplied.secrets["accessToken"] { return current }
        let expiry = current.secrets["accessTokenExpiresAt"].flatMap(Double.init)
        guard force || expiry.map({ $0 <= Date().timeIntervalSince1970 + 300 }) == true else { return current }
        if let task = pending[account.id] { return try await task.value }
        if let failure = failures[account.id], failure.secrets == current.secrets, Date().timeIntervalSince(failure.date) < 60 {
            throw ProviderError.authenticationFailed("Automatic token renewal failed. Check OAuth credentials in Accounts or sign in again.")
        }
        let task = Task { try await self.refresh(account: account, original: current) }
        pending[account.id] = task
        defer { pending[account.id] = nil }
        do {
            let result = try await task.value
            failures[account.id] = nil
            return result
        } catch {
            if !(error is CancellationError) { failures[account.id] = (current.secrets, Date()) }
            throw error
        }
    }

    static func refreshRequest(configuration: Configuration, credentials: AccountCredentials) throws -> URLRequest {
        let secrets = credentials.secrets
        guard let refresh = secrets["refreshToken"] ?? secrets["refresh_token"], !refresh.isEmpty,
              let clientID = secrets["clientID"], !clientID.isEmpty else {
            throw ProviderError.authenticationFailed("The API token expired. Automatic renewal requires its Refresh Token and OAuth Client ID in Accounts; otherwise replace the token or use web sign-in.")
        }
        var fields = ["grant_type": "refresh_token", "refresh_token": refresh]
        var request = URLRequest(url: configuration.endpoint)
        if configuration.basicClientAuthentication, let secret = secrets["clientSecret"], !secret.isEmpty {
            request.setValue("Basic " + Data("\(clientID):\(secret)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        } else {
            fields["client_id"] = clientID
            if let secret = secrets["clientSecret"], !secret.isEmpty { fields["client_secret"] = secret }
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        request.httpBody = Data(fields.sorted { $0.key < $1.key }.map {
            "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&").utf8)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        return request
    }

    private func refresh(account: Account, original: AccountCredentials) async throws -> AccountCredentials {
        let request = try Self.refreshRequest(configuration: configuration, credentials: original)
        logger.info("OAuth token renewal started")
        let (data, response) = try await transport.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            logger.warning("OAuth token renewal failed HTTP \(status, privacy: .public)")
            if status == 400 || status == 401 {
                throw ProviderError.authenticationFailed("OAuth renewal was rejected. Replace the Refresh Token or sign in again in Accounts.")
            }
            throw ProviderError.networkFailure("OAuth renewal failed (HTTP \(status)).")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["access_token"] as? String, !token.isEmpty else {
            throw ProviderError.protocolError("OAuth renewal returned no access token.")
        }
        let merge: (inout AccountCredentials) throws -> Void = { saved in
            guard saved.secrets["accessToken"] == original.secrets["accessToken"],
                  saved.secrets["refreshToken"] == original.secrets["refreshToken"],
                  saved.secrets["refresh_token"] == original.secrets["refresh_token"],
                  saved.secrets["clientID"] == original.secrets["clientID"],
                  saved.secrets["clientSecret"] == original.secrets["clientSecret"] else { throw CancellationError() }
            saved.secrets["accessToken"] = token
            if let rotated = json["refresh_token"] as? String, !rotated.isEmpty {
                saved.secrets["refreshToken"] = rotated
                saved.secrets.removeValue(forKey: "refresh_token")
            }
            if let duration = json["expires_in"] as? Double {
                saved.secrets["accessTokenExpiresAt"] = String(Date().timeIntervalSince1970 + duration)
            } else { saved.secrets.removeValue(forKey: "accessTokenExpiresAt") }
        }
        var updated = original
        if let keychain { updated = try keychain.update(for: account.id, merge) }
        else { try merge(&updated) }
        logger.info("OAuth token renewal succeeded")
        return updated
    }

    func request(_ request: URLRequest, account: Account, credentials supplied: AccountCredentials) async throws -> (Data, URLResponse) {
        let current = try await credentials(account: account, supplied: supplied)
        var authenticated = request
        authenticated.setValue("Bearer " + (current.secrets["accessToken"] ?? ""), forHTTPHeaderField: "Authorization")
        let result = try await transport.data(for: authenticated)
        guard (result.1 as? HTTPURLResponse)?.statusCode == 401 else { return result }
        let renewed = try await credentials(account: account, supplied: current, force: true)
        // Never replay a send/write operation after a server response.
        guard request.httpMethod == nil || request.httpMethod == "GET" else {
            throw ProviderError.authenticationFailed("The API token was renewed. Retry the action.")
        }
        authenticated.setValue("Bearer " + (renewed.secrets["accessToken"] ?? ""), forHTTPHeaderField: "Authorization")
        return try await transport.data(for: authenticated)
    }
}
