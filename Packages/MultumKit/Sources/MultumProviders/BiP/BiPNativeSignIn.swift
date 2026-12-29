import Foundation
import MultumCore

enum BiPNativeSignIn {
    static let snapshotKey = "_bip_native_session"

    // Observe only the authorized sign-in protocol. No conversation content or DOM selectors.
    static let bootstrap = #"""
    (() => {
        if (location.origin !== 'https://web.bip.com' || window.__multumBiPSignIn) return;
        const state = window.__multumBiPSignIn = {};
        const Original = window.WebSocket;
        window.WebSocket = new Proxy(Original, {
            construct(Target, args) {
                const socket = Reflect.construct(Target, args);
                const url = new URL(String(args[0]), location.href);
                if (url.protocol !== 'wss:') return socket;
                if (url.hostname === 'web.bip.com' && url.pathname === '/web/ws/') state.socketURL = url.href;
                if (url.hostname !== 'a1.bip.ai' || url.pathname !== '/ws/authv2') return socket;
                const send = socket.send;
                socket.send = function(data) {
                    try {
                        const message = JSON.parse(data);
                        if (message.wp) state.browser = message.wp;
                    } catch (_) {}
                    return send.call(this, data);
                };
                socket.addEventListener('message', event => {
                    try {
                        const message = JSON.parse(event.data);
                        if (message.bw === 'token' || message.bw === 'online') {
                            for (const key of ['apikey', 'username', 'mobileIdentityKey']) {
                                if (typeof message[key] === 'string') state[key] = message[key];
                            }
                        }
                    } catch (_) {}
                });
                return socket;
            }
        });
    })();
    """#

    static let probe = #"""
    (() => {
        const s = window.__multumBiPSignIn;
        return s && s.apikey && s.username && s.mobileIdentityKey && s.browser && s.socketURL
            ? 'ready' : 'waiting';
    })();
    """#

    static let snapshot = #"""
    (async () => {
        if (location.origin !== 'https://web.bip.com') throw new Error('Unexpected sign-in origin');
        const s = window.__multumBiPSignIn;
        if (!s || !s.apikey || !s.username || !s.mobileIdentityKey || !s.browser || !s.socketURL)
            throw new Error('Finish BiP sign-in before connecting');
        const identity = await new Promise((resolve, reject) => {
            const request = indexedDB.open('bip-storage');
            request.onupgradeneeded = () => { request.transaction.abort(); reject(new Error('BiP identity is not ready')); };
            request.onerror = () => reject(new Error('Could not read the signed-in BiP identity'));
            request.onsuccess = () => {
                const db = request.result;
                if (!db.objectStoreNames.contains('data')) { db.close(); reject(new Error('Missing BiP identity')); return; }
                const tx = db.transaction('data', 'readonly');
                const read = tx.objectStore('data').get('keys');
                read.onsuccess = () => resolve(read.result && read.result.data && read.result.data.i);
                read.onerror = () => reject(new Error('Could not read BiP identity'));
                tx.oncomplete = tx.onabort = () => db.close();
            };
        });
        if (!identity || !identity.pr || !identity.pu) throw new Error('BiP identity has not been saved yet');
        return JSON.stringify({version: 1, token: s.apikey, username: s.username,
            mobileIdentityKey: s.mobileIdentityKey, fingerprint: s.browser.fp,
            identityPrivateKey: identity.pr, identityPublicKey: identity.pu, socketURL: s.socketURL,
            tickerEncryption: !!(window.config && window.config.featureList && window.config.featureList.tickerEncryption)});
    })();
    """#
}

struct BiPNativeCredentials: Codable, Sendable, Equatable {
    let version: Int
    let token: String
    let username: String
    let mobileIdentityKey: String
    let fingerprint: String
    let identityPrivateKey: String
    let identityPublicKey: String
    let socketURL: String
    let tickerEncryption: Bool

    init(credentials: AccountCredentials) throws {
        guard let raw = credentials.cookies[BiPNativeSignIn.snapshotKey], let data = raw.data(using: .utf8),
              data.count <= 128 * 1_024,
              let captured = try? JSONDecoder().decode(Self.self, from: data) else {
            throw ProviderError.authenticationFailed("Sign in to BiP Native using the QR code. Existing BiP Web sessions cannot be reused automatically.")
        }
        guard captured.version == 1, !captured.token.isEmpty, !captured.fingerprint.isEmpty,
              !captured.username.isEmpty, captured.username.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "+") }),
              let url = URL(string: captured.socketURL), url.scheme == "wss", url.host == "web.bip.com",
              url.path == "/web/ws", url.user == nil, url.password == nil, url.fragment == nil,
              url.port == nil || url.port == 443,
              [captured.identityPrivateKey, captured.identityPublicKey, captured.mobileIdentityKey]
                .allSatisfy({ Data(base64Encoded: $0)?.count == 32 }) else {
            throw ProviderError.authenticationFailed("The captured BiP protocol session is incomplete. Sign in again.")
        }
        self = captured
    }

    var jid: String { "\(username)@tims.turkcell.com.tr" }
}
