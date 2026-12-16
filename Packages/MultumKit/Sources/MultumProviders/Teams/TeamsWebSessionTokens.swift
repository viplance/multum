import Foundation
import WebKit

/// Captures direct API credentials from an isolated, authenticated Teams web session.
@MainActor
public enum TeamsWebSessionTokens {
    public static func extract(
        in webView: WKWebView, rejectingSkypeToken: String? = nil
    ) async -> (skypeToken: String?, chatsvcURL: String?, userMRI: String?, mtToken: String?, mtURL: String?, graphToken: String?) {
        let jsBody = """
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
                return JSON.parse(atob(parts[1].replace(/-/g, '+').replace(/_/g, '/')));
            } catch (e) {
                return null;
            }
        };

        const sleep = (ms) => new Promise(r => setTimeout(r, ms));

        let skypeToken = '';
        let chatsvcUrl = '';
        let userMri = '';
        let mtToken = '';
        let mtPriority = 0;
        let mtUrl = '';
        let graphToken = '';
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

        const usableSkype = (token) => {
            const claims = parseJwt(token);
            return typeof token === 'string' && token !== rejectedSkypeToken && token.length > 20 && claims && claims.exp * 1000 > Date.now() + 300000;
        };

        const scanObj = (obj) => {
            if (!obj || typeof obj !== 'object') return;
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
                        if (parsed && typeof parsed.value === 'object') scanObj(parsed.value);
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

        const authzUrls = [
            'https://' + (window.location.host || 'teams.cloud.microsoft') + '/api/authsvc/v1.0/authz',
            'https://teams.cloud.microsoft/api/authsvc/v1.0/authz'
        ];

        if (!skypeToken) {
            for (const url of authzUrls) {
                try {
                    const resp = await fetch(url, { method: 'POST', signal: AbortSignal.timeout(5000), credentials: 'include', headers: { 'Accept': 'application/json' } });
                    if (resp.ok) {
                        const data = await resp.json();
                        scanObj(data);
                        if (skypeToken) break;
                    }
                } catch (e) {}
            }
        }

        if (!skypeToken && bearerCandidates.length > 0) {
            for (const bearer of [...new Set(bearerCandidates)].slice(0, 2)) {
                for (const url of authzUrls) {
                    try {
                        const resp = await fetch(url, {
                            method: 'POST', signal: AbortSignal.timeout(5000),
                            headers: { 'Authorization': 'Bearer ' + bearer, 'Accept': 'application/json' }
                        });
                        if (resp.ok) {
                            const data = await resp.json();
                            scanObj(data);
                            if (skypeToken) break;
                        }
                    } catch (e) {}
                }
                if (skypeToken) break;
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

        return JSON.stringify({ skypeToken, chatsvcUrl, userMri, mtToken, mtUrl, graphToken });
        """
        guard let raw = try? await webView.callAsyncJavaScript(jsBody, arguments: ["rejectedSkypeToken": rejectingSkypeToken ?? ""], in: nil, contentWorld: .page) as? String,
              let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil, nil, nil, nil, nil)
        }
        let skype = (json["skypeToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = (json["chatsvcUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mri = (json["userMri"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mt = (json["mtToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mtURL = (json["mtUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let graph = (json["graphToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (
            skype?.isEmpty == false ? skype : nil,
            url?.isEmpty == false ? url : nil,
            mri?.isEmpty == false ? mri : nil,
            mt?.isEmpty == false ? mt : nil,
            mtURL?.isEmpty == false ? mtURL : nil,
            graph?.isEmpty == false ? graph : nil
        )
    }

}
