import Foundation
import CryptoKit
import Security
import MultumCore

/// Optional provider extension: UI renders the available browser sign-in methods generically.
public protocol BrowserAccountAuthenticating: Sendable {
    var browserSignInOptions: [BrowserSignInOption] { get }
    func completeBrowserSignIn(request: BrowserSignInRequest, callback: URL, clientSecret: String) async throws -> BrowserSignInResult
}

public struct BrowserSignInOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let registrationURL: URL
    public let defaultClientIDKey: String

    public func customRedirectURI(clientID: String) throws -> URL {
        if id == "google" {
            guard clientID.hasSuffix(".apps.googleusercontent.com"),
                  clientID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }),
                  let url = URL(string: clientID.split(separator: ".").reversed().joined(separator: ".") + ":/oauth2redirect") else {
                throw ProviderError.missingCredentials("Enter a valid Google OAuth Client ID.")
            }
            return url
        }
        return URL(string: "multum-mail://oauth2redirect")!
    }

    public func request(clientID: String, redirectURI: URL) throws -> BrowserSignInRequest {
        try BrowserSignInRequest(service: id, clientID: clientID, redirectURI: redirectURI)
    }
}

public struct BrowserSignInResult: Sendable {
    public let identifier: String
    public let config: [String: String]
    public let secrets: [String: String]
}

public struct BrowserSignInRequest: Sendable {
    public let service: String
    public let clientID: String
    public let redirectURI: URL
    public let state: String
    public let verifier: String
    public let authorizationURL: URL

    public init(service: String, clientID: String, redirectURI: URL) throws {
        guard ["google", "microsoft"].contains(service), !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProviderError.missingCredentials("Register Multum with the mail service and enter its OAuth Client ID.")
        }
        self.service = service; self.clientID = clientID; self.redirectURI = redirectURI
        func random() throws -> String {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                throw ProviderError.protocolError("Unable to start secure sign-in.")
            }
            return Data(bytes).base64URLEncoded
        }
        state = try random(); verifier = try random()
        var url = URLComponents(string: service == "google" ? "https://accounts.google.com/o/oauth2/v2/auth" : "https://login.microsoftonline.com/common/oauth2/v2.0/authorize")!
        var fields = ["client_id": clientID, "redirect_uri": redirectURI.absoluteString, "response_type": "code", "state": state,
                      "code_challenge": Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded, "code_challenge_method": "S256",
                      "scope": service == "google" ? "https://www.googleapis.com/auth/gmail.modify https://www.googleapis.com/auth/calendar.readonly" : "offline_access https://graph.microsoft.com/User.Read https://graph.microsoft.com/Mail.ReadWrite https://graph.microsoft.com/Mail.Send https://graph.microsoft.com/Calendars.Read"]
        if service == "google" { fields["access_type"] = "offline"; fields["prompt"] = "consent select_account" }
        else { fields["prompt"] = "select_account" }
        url.queryItems = fields.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        authorizationURL = url.url!
    }

    public func authorizationCode(callback: URL) throws -> String {
        guard callback.scheme == redirectURI.scheme, callback.host == redirectURI.host, callback.port == redirectURI.port,
              callback.path == redirectURI.path,
              let components = URLComponents(url: callback, resolvingAgainstBaseURL: false) else {
            throw ProviderError.authenticationFailed("Unexpected sign-in callback.")
        }
        let items = components.queryItems ?? []
        guard items.filter({ $0.name == "state" }).count == 1,
              items.first(where: { $0.name == "state" })?.value == state else {
            throw ProviderError.authenticationFailed("Sign-in session did not match. Please try again.")
        }
        guard !items.contains(where: { $0.name == "error" }),
              items.filter({ $0.name == "code" }).count == 1,
              let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            throw ProviderError.authenticationFailed("Mail sign-in was not approved.")
        }
        return code
    }

    public func tokenRequest(callback: URL, clientSecret: String = "") throws -> URLRequest {
        var fields = ["grant_type": "authorization_code", "client_id": clientID, "redirect_uri": redirectURI.absoluteString,
                      "code_verifier": verifier, "code": try authorizationCode(callback: callback)]
        if !clientSecret.isEmpty { fields["client_secret"] = clientSecret }
        return Self.formRequest(endpoint: Self.tokenEndpoint(service), fields: fields)
    }

    static func tokenEndpoint(_ service: String) -> URL {
        URL(string: service == "google" ? "https://oauth2.googleapis.com/token" : "https://login.microsoftonline.com/common/oauth2/v2.0/token")!
    }
    static func formRequest(endpoint: URL, fields: [String: String]) -> URLRequest {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        var request = URLRequest(url: endpoint); request.httpMethod = "POST"; request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&").utf8)
        return request
    }
}

private extension Data {
    var base64URLEncoded: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
}

extension EmailProvider: BrowserAccountAuthenticating {
    public var browserSignInOptions: [BrowserSignInOption] {
        [BrowserSignInOption(id: "google", title: "Gmail / Google Workspace", registrationURL: URL(string: "https://console.cloud.google.com/auth/clients")!, defaultClientIDKey: "MultumGoogleMailClientID"),
         BrowserSignInOption(id: "microsoft", title: "Outlook / Microsoft 365", registrationURL: URL(string: "https://entra.microsoft.com/#view/Microsoft_AAD_RegisteredApps/ApplicationsListBlade")!, defaultClientIDKey: "MultumMicrosoftMailClientID")]
    }
    public func completeBrowserSignIn(request: BrowserSignInRequest, callback: URL, clientSecret: String) async throws -> BrowserSignInResult {
        let tokenRequest = try request.tokenRequest(callback: callback, clientSecret: clientSecret)
        let (data, response) = try await URLSession.shared.data(for: tokenRequest)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["access_token"] as? String, !token.isEmpty,
              let refresh = json["refresh_token"] as? String, !refresh.isEmpty else {
            throw ProviderError.authenticationFailed("Mail authorization failed. Check the app registration, redirect URI and granted permissions.")
        }
        let identity = try await EmailOAuthAPI.identity(service: request.service, token: token)
        var secrets = ["accessToken": token, "refreshToken": refresh, "clientID": request.clientID]
        if !clientSecret.isEmpty { secrets["clientSecret"] = clientSecret }
        if let seconds = json["expires_in"] as? Double { secrets["accessTokenExpiresAt"] = String(Date().timeIntervalSince1970 + seconds) }
        return BrowserSignInResult(identifier: identity, config: ["mailOAuthService": request.service, "email": identity], secrets: secrets)
    }
}
