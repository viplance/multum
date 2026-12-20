import Foundation
import WebKit
import OSLog

/// Captures direct API credentials from an isolated, authenticated Teams web session.
@MainActor
public enum TeamsWebSessionTokens {
    private static let logger = Logger(subsystem: "enotix.MultumChat", category: "TeamsTokenExchange")
    public static func extract(
        in webView: WKWebView, rejectingSkypeToken: String? = nil
    ) async -> (skypeToken: String?, chatsvcURL: String?, userMRI: String?, mtToken: String?, mtURL: String?, graphToken: String?, presenceToken: String?) {
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        let cookieTokens = tokensFromCookies(cookies, rejecting: rejectingSkypeToken)
        logger.info("Teams token extraction persistent=\(webView.configuration.websiteDataStore.isPersistent)")
        let raw: String?
        do {
            raw = try await webView.callAsyncJavaScript(extractionScript, arguments: ["rejectedSkypeToken": rejectingSkypeToken ?? "", "cookieSkypeToken": cookieTokens.skypeToken ?? "", "cookieBearerTokens": cookieTokens.bearerTokens], in: nil, contentWorld: .page) as? String
        } catch {
            logger.warning("Teams token extraction failed code=\((error as NSError).code)")
            return (cookieTokens.skypeToken, nil, nil, cookieTokens.bearerTokens.first, nil, nil, nil)
        }
        guard let raw, let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            logger.warning("Teams token extraction returned invalid JSON")
            return (cookieTokens.skypeToken, nil, nil, cookieTokens.bearerTokens.first, nil, nil, nil)
        }
        var skype = (json["skypeToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var url = (json["chatsvcUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var mri = (json["userMri"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mt = (json["mtToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var mtURL = (json["mtUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let graph = (json["graphToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let presence = (json["presenceToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        for diagnostic in (json["authDiagnostics"] as? [[String: Any]]) ?? [] {
            // Only log an endpoint index and HTTP status, never page-provided strings.
            let endpoint = diagnostic["endpoint"] as? String ?? ""
            let index = authEndpoints.firstIndex(of: endpoint) ?? -1
            let status = diagnostic["status"] as? Int ?? 0
            let code = safeAuthError(diagnostic)
            logger.info("Teams authsvc cookie attempt endpoint=\(index) http=\(status) code=\(code, privacy: .public)")
        }
        if skype == nil || skype?.isEmpty == true {
            let candidates = ((json["bearerCandidates"] as? [String]) ?? []) + [mt, graph].compactMap { $0 }
            if let fetched = await fetchSkypeTokenFromAuthSvc(bearerTokens: candidates, rejecting: rejectingSkypeToken) {
                skype = fetched.skypeToken
                if url == nil || url?.isEmpty == true { url = fetched.chatsvcURL }
                if mtURL == nil || mtURL?.isEmpty == true { mtURL = fetched.mtURL }
                if mri == nil || mri?.isEmpty == true { mri = fetched.userMRI }
            }
        }

        return (
            skype?.isEmpty == false ? skype : nil,
            url?.isEmpty == false ? url : nil,
            mri?.isEmpty == false ? mri : nil,
            mt?.isEmpty == false ? mt : nil,
            mtURL?.isEmpty == false ? mtURL : nil,
            graph?.isEmpty == false ? graph : nil,
            presence?.isEmpty == false ? presence : nil
        )
    }

    static let extractionScript = """
        const readAll = () => {
            const items = [];
            for (const store of [window.localStorage, window.sessionStorage]) {
                if (!store) continue;
                for (let i = 0; i < store.length; i++) {
                    const k = store.key(i) || '';
                    const v = store.getItem(k) || '';
                    items.push([k, v]);
                }
            }
            return items;
        };

        const parseJwt = (jwt) => {
            try {
                const parts = String(jwt || '').split('.');
                if (parts.length < 2) return null;
                const payload = parts[1].replace(/-/g, '+').replace(/_/g, '/');
                return JSON.parse(atob(payload + '='.repeat((4 - payload.length % 4) % 4)));
            } catch (e) {
                return null;
            }
        };

        const sleep = (ms) => new Promise(r => setTimeout(r, ms));

        let skypeToken = cookieSkypeToken;
        let chatsvcUrl = '';
        let userMri = '';
        let mtToken = '';
        let mtPriority = 0;
        let mtUrl = '';
        let graphToken = '';
        let presenceToken = '';
        let region = '';
        const bearerCandidates = [];

        const considerBearer = (secret, targetHint) => {
            if (typeof secret !== 'string' || secret.length < 40) return;
            const claims = parseJwt(secret) || {};
            if (claims.exp && claims.exp * 1000 <= Date.now() + 300000) return;
            const aud = String(claims.aud || '').toLowerCase();
            const tgt = String(targetHint || '').toLowerCase();
            const combined = aud + ' ' + tgt;

            if (combined.includes('graph.microsoft.com') || aud === '00000003-0000-0000-c000-000000000000') {
                if (!graphToken) graphToken = secret;
            }
            if (combined.includes('presence.teams.microsoft.com') || combined.includes('presence.teams.live.com')) {
                if (!presenceToken) presenceToken = secret;
            }
            if (aud.includes('api.spaces.skype.com') || aud === 'cc15fd57-2c6c-4117-a88c-83b1d56b4bbe') {
                mtToken = secret;
                mtPriority = 3;
                bearerCandidates.push(secret);
            } else if (tgt.includes('api.spaces.skype.com') || tgt.includes('teams.cloud.microsoft')) {
                if (mtPriority < 2) {
                    mtToken = secret;
                    mtPriority = 2;
                }
                bearerCandidates.push(secret);
            } else if (combined.includes('chatsvcagg') || combined.includes('teams.microsoft.com') || combined.includes('ic3')) {
                if (mtPriority < 1) {
                    mtToken = secret;
                    mtPriority = 1;
                }
                bearerCandidates.push(secret);
            }
        };

        for (const token of cookieBearerTokens) considerBearer(token, '');

        const usableSkype = (token) => {
            const claims = parseJwt(token);
            return typeof token === 'string' && token !== rejectedSkypeToken && token.length > 20 && claims && claims.exp * 1000 > Date.now() + 300000;
        };

        const scanObj = (obj, depth = 0) => {
            if (obj == null || depth > 8) return;
            // MSAL may wrap a cache record in one or more JSON-encoded strings.
            if (typeof obj === 'string') {
                if (obj.startsWith('{') || obj.startsWith('[')) {
                    try { scanObj(JSON.parse(obj), depth + 1); } catch (e) {}
                }
                return;
            }
            if (typeof obj !== 'object') return;
            if (usableSkype(obj.skypeToken) && !skypeToken) {
                skypeToken = obj.skypeToken;
            }
            if (usableSkype(obj.skypetoken) && !skypeToken) {
                skypeToken = obj.skypetoken;
            }
            if (obj.tokens && usableSkype(obj.tokens.skypeToken) && !skypeToken) {
                skypeToken = obj.tokens.skypeToken;
            }
            if (obj.regionGtms && typeof obj.regionGtms.chatService === 'string' && !chatsvcUrl) {
                chatsvcUrl = obj.regionGtms.chatService;
            }
            if (obj.regionGtms && typeof obj.regionGtms.middleTier === 'string' && !mtUrl) {
                mtUrl = obj.regionGtms.middleTier;
            }
            if (typeof obj.region === 'string' && obj.region.length >= 2 && obj.region.length <= 12 && !region) {
                region = obj.region;
            }
            if (typeof obj.secret === 'string') {
                considerBearer(obj.secret, obj.target);
            }
            if (typeof obj.access_token === 'string') {
                considerBearer(obj.access_token, obj.resource || obj.scope);
            }
            if (typeof obj.mri === 'string' && obj.mri.startsWith('8:') && !userMri) {
                userMri = obj.mri;
            }
            if (depth < 8) {
                for (const val of Object.values(obj)) {
                    if (val && (typeof val === 'object' || typeof val === 'string')) scanObj(val, depth + 1);
                }
            }
        };

        const scanStorageOnce = () => {
            for (const [k, v] of readAll()) {
                const lk = k.toLowerCase();
                if (lk.includes('chatsvc') && v.startsWith('https://') && !chatsvcUrl) {
                    chatsvcUrl = v;
                }
                if (!mtUrl && v.startsWith('https://') && v.includes('/api/mt/')) {
                    mtUrl = v;
                }
                if (v.startsWith('{') || v.startsWith('[')) {
                    try {
                        const parsed = JSON.parse(v);
                        scanObj(parsed);
                    } catch (e) {}
                } else if ((lk.includes('skypetoken') || lk.includes('skype_token')) && v.length > 20 && !skypeToken) {
                    const candidate = v.replace(/^"|"$/g, '');
                    if (usableSkype(candidate)) skypeToken = candidate;
                }
            }
        };

        for (let attempt = 0; attempt < 5; attempt++) {
            scanStorageOnce();
            if (skypeToken && (mtPriority >= 3 || graphToken)) break;
            await sleep(250);
        }

        if (!mtToken && bearerCandidates.length > 0) {
            mtToken = bearerCandidates[0];
        }

        const authDiagnostics = [];
        const authzUrls = [
            'https://authsvc.teams.microsoft.com/v1.0/authz',
            'https://' + (window.location.host || 'teams.cloud.microsoft') + '/api/authsvc/v1.0/authz',
            'https://teams.cloud.microsoft/api/authsvc/v1.0/authz',
            'https://teams.microsoft.com/api/authsvc/v1.0/authz'
        ];

        if (!skypeToken) {
            for (const url of [...new Set(authzUrls)]) {
                try {
                    const resp = await fetch(url, { method: 'POST', signal: AbortSignal.timeout(5000), credentials: 'include', headers: { 'Accept': 'application/json', 'Content-Type': 'application/json' }, body: '{}' });
                    const diagnostic = { endpoint: url, status: resp.status };
                    authDiagnostics.push(diagnostic);
                    if (resp.ok) {
                        const data = await resp.json();
                        scanObj(data);
                        if (skypeToken) break;
                    } else {
                        try {
                            const error = await resp.json();
                            diagnostic.error = typeof error.error === 'string' ? error.error : error.error?.code;
                            diagnostic.error_codes = error.error_codes;
                            diagnostic.code = error.code;
                        } catch (e) {}
                    }
                } catch (e) { authDiagnostics.push({ endpoint: url, status: 0 }); }
            }
        }

        if (!chatsvcUrl && region) {
            chatsvcUrl = 'https://teams.cloud.microsoft/api/chatsvc/' + region + '/v1';
        }
        if (chatsvcUrl && !chatsvcUrl.includes('/v1')) {
            chatsvcUrl = chatsvcUrl.replace(/\\/+$/, '') + '/v1';
        }

        if (!userMri && skypeToken && skypeToken.split('.').length >= 2) {
            try {
                const payload = JSON.parse(atob(skypeToken.split('.')[1].replace(/-/g, '+').replace(/_/g, '/')));
                if (payload && typeof payload.skypeid === 'string') {
                    userMri = payload.skypeid.startsWith('8:') ? payload.skypeid : ('8:' + payload.skypeid);
                }
            } catch (e) {}
        }

        return JSON.stringify({ skypeToken, chatsvcUrl, userMri, mtToken, mtUrl, graphToken, presenceToken, bearerCandidates, authDiagnostics });
        """

    static func tokensFromCookies(_ cookies: [HTTPCookie], rejecting: String? = nil) -> (skypeToken: String?, bearerTokens: [String]) {
        var skype: String?
        var bearers: [String] = []
        for cookie in cookies {
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard ["teams.microsoft.com", "teams.cloud.microsoft", "teams.live.com", "asm.skype.com"].contains(where: {
                domain == $0 || domain.hasSuffix("." + $0)
            }), cookie.expiresDate.map({ $0 > Date() }) ?? true else { continue }
            var value = cookie.value.removingPercentEncoding ?? cookie.value
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            if value.lowercased().hasPrefix("bearer=") || value.lowercased().hasPrefix("bearer ") {
                value = String(value.dropFirst(7))
            }
            switch cookie.name.lowercased() {
            case "skypetoken_asm", "skypetoken":
                if value != rejecting, TeamsSessionRenewal.hasUsableSignInToken(value) { skype = value }
            case "authtoken":
                bearers.append(value)
            default: break
            }
        }
        return (skype, exchangeCandidates(bearers))
    }

    static let authEndpoints = [
        "https://authsvc.teams.microsoft.com/v1.0/authz",
        "https://teams.cloud.microsoft/api/authsvc/v1.0/authz",
        "https://teams.microsoft.com/api/authsvc/v1.0/authz"
    ]

    // JWT claims are used for routing only; Microsoft validates the token itself.
    private static func exchangeTokenKind(_ token: String, now: Date) -> String {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return "invalid" }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let expiry = claims["exp"] as? Double,
              let audience = (claims["aud"] as? String)?.lowercased() else { return "invalid" }
        guard expiry > now.timeIntervalSince1970 else { return "expired" }
        if ["https://api.spaces.skype.com", "https://api.spaces.skype.com/",
            "api.spaces.skype.com", "cc15fd57-2c6c-4117-a88c-83b1d56b4bbe"].contains(audience) { return "spaces" }
        if ["https://graph.microsoft.com", "https://graph.microsoft.com/",
            "00000003-0000-0000-c000-000000000000"].contains(audience) { return "graph" }
        return "otherAudience"
    }

    static func exchangeCandidates(_ tokens: [String], now: Date = Date()) -> [String] {
        var seen: Set<String> = []
        return tokens.filter { seen.insert($0).inserted && exchangeTokenKind($0, now: now) == "spaces" }
    }

    static func safeAuthError(_ root: [String: Any]) -> String {
        if let codes = root["error_codes"] as? [Int], let code = codes.first, code >= 0, code <= 999999999 {
            return "AADSTS\(code)"
        }
        let error = root["error"] as? [String: Any]
        let code = (root["error"] as? String) ?? (error?["code"] as? String) ?? (root["code"] as? String)
        let allowed = ["invalid_grant", "invalid_token", "invalid_request", "interaction_required",
                       "login_required", "consent_required", "unauthorized_client", "access_denied",
                       "temporarily_unavailable", "invalid_audience", "InvalidAuthenticationToken",
                       "AuthenticationFailed", "InvalidToken", "Unauthorized", "Forbidden", "BadRequest"]
        return code.flatMap { allowed.contains($0) ? $0 : nil } ?? "unclassified"
    }

    static func fetchSkypeTokenFromAuthSvc(
        bearerTokens: [String], rejecting: String?, transport: URLSession = .shared
    ) async -> (skypeToken: String, chatsvcURL: String?, mtURL: String?, userMRI: String?)? {
        let candidates = exchangeCandidates(bearerTokens)
        logger.info("Teams authsvc exchange candidates=\(candidates.count) supplied=\(bearerTokens.count)")
        let kinds = Dictionary(grouping: Set(bearerTokens)) { exchangeTokenKind($0, now: Date()) }
        for kind in ["expired", "invalid", "graph", "otherAudience"] {
            if let count = kinds[kind]?.count {
                logger.info("Teams authsvc skipped kind=\(kind, privacy: .public) count=\(count)")
            }
        }
        for (candidateIndex, bearer) in candidates.enumerated() {
            for (endpointIndex, endpoint) in authEndpoints.enumerated() {
                if Task.isCancelled { return nil }
                var req = URLRequest(url: URL(string: endpoint)!)
                req.httpMethod = "POST"
                req.timeoutInterval = 8
                req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
                req.setValue("application/json", forHTTPHeaderField: "Accept")
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = Data("{}".utf8)
                do {
                    let (data, response) = try await transport.data(for: req)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                    guard (200..<300).contains(status) else {
                        let code = safeAuthError(root)
                        logger.warning("Teams authsvc exchange candidate=\(candidateIndex) endpoint=\(endpointIndex) http=\(status) code=\(code, privacy: .public)")
                        continue
                    }
                    let tokens = root["tokens"] as? [String: Any]
                    let skype = ((tokens?["skypeToken"] as? String) ?? (root["skypeToken"] as? String) ?? (root["skypetoken"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let skype, skype != rejecting, TeamsSessionRenewal.hasUsableSignInToken(skype) else {
                        logger.warning("Teams authsvc exchange candidate=\(candidateIndex) endpoint=\(endpointIndex) http=\(status) unusableSkype=true")
                        continue
                    }
                    let gtms = root["regionGtms"] as? [String: Any]
                    logger.info("Teams authsvc exchange succeeded candidate=\(candidateIndex) endpoint=\(endpointIndex)")
                    return (skype, (gtms?["chatService"] as? String) ?? (gtms?["chatServiceAfd"] as? String),
                            gtms?["middleTier"] as? String, root["mri"] as? String)
                } catch {
                    if Task.isCancelled { return nil }
                    // Localized error strings may contain URLs or server text. Log only numeric codes.
                    let code = (error as NSError).code
                    logger.warning("Teams authsvc transport failure candidate=\(candidateIndex) endpoint=\(endpointIndex) code=\(code)")
                }
            }
        }
        return nil
    }
}
