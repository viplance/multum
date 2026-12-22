import AuthenticationServices
import Foundation
import OSLog
import MultumProviders
#if os(macOS)
import AppKit
#else
import UIKit
#endif

private let browserAuthLogger = Logger(subsystem: "enotix.MultumChat", category: "BrowserSignIn")

@MainActor
final class BrowserSignInCoordinator: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var callbackContinuation: CheckedContinuation<URL, Error>?
    private var timeout: Task<Void, Never>?
    private var attemptID = UUID()

    func signIn(option: BrowserSignInOption, clientID: String, clientSecret: String, provider: any BrowserAccountAuthenticating) async throws -> BrowserSignInResult {
        cancel()
        let attempt = UUID()
        attemptID = attempt
        defer { if attemptID == attempt { cancel() } }
        let redirect = try option.customRedirectURI(clientID: clientID)
        let request = try option.request(clientID: clientID, redirectURI: redirect)
        browserAuthLogger.info("Browser sign-in started (option=\(option.id, privacy: .public), scheme=\(redirect.scheme ?? "nil", privacy: .public))")
        let callback = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                callbackContinuation = continuation
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(180)) } catch { return }
                    guard self?.attemptID == attempt else { return }
                    browserAuthLogger.warning("Browser sign-in timed out after 180s (option=\(option.id, privacy: .public))")
                    self?.finish(.failure(URLError(.timedOut)))
                }
                let auth = ASWebAuthenticationSession(url: request.authorizationURL, callbackURLScheme: redirect.scheme) { [weak self] url, error in
                    Task { @MainActor [weak self] in
                        guard self?.attemptID == attempt else { return }
                        if let url {
                            browserAuthLogger.info("Browser sign-in callback received (scheme=\(url.scheme ?? "nil", privacy: .public), host=\(url.host ?? "nil", privacy: .public))")
                            self?.finish(.success(url))
                        } else {
                            let errDesc = error?.localizedDescription ?? "cancelled"
                            browserAuthLogger.warning("Browser sign-in failed (error=\(errDesc, privacy: .public))")
                            self?.finish(.failure(error ?? CancellationError()))
                        }
                    }
                }
                auth.presentationContextProvider = self
                auth.prefersEphemeralWebBrowserSession = true
                session = auth
                if !auth.start() {
                    browserAuthLogger.error("ASWebAuthenticationSession.start() returned false (option=\(option.id, privacy: .public))")
                    finish(.failure(URLError(.cannotLoadFromNetwork)))
                }
            }
        } onCancel: { Task { @MainActor [weak self] in if self?.attemptID == attempt { self?.cancel() } } }
        try Task.checkCancellation()
        browserAuthLogger.info("Exchanging OAuth code for token (option=\(option.id, privacy: .public))")
        do {
            let result = try await provider.completeBrowserSignIn(request: request, callback: callback, clientSecret: clientSecret)
            browserAuthLogger.info("Browser sign-in succeeded (option=\(option.id, privacy: .public), identifier=\(result.identifier, privacy: .public))")
            return result
        } catch {
            browserAuthLogger.error("Token exchange failed (option=\(option.id, privacy: .public), error=\(error.localizedDescription, privacy: .public))")
            throw error
        }
    }

    func cancel() {
        attemptID = UUID()
        finish(.failure(CancellationError()))
        session?.cancel(); session = nil
        timeout?.cancel(); timeout = nil
    }
    private func finish(_ result: Result<URL, Error>) {
        let pending = callbackContinuation; callbackContinuation = nil
        pending?.resume(with: result)
        timeout?.cancel(); timeout = nil
    }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if os(macOS)
        NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first ?? ASPresentationAnchor()
        #else
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
        #endif
    }
}
