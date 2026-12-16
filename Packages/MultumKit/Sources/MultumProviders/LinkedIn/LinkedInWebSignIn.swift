import Foundation

/// Completion checks for LinkedIn's interactive sign-in, including external identity providers.
public enum LinkedInWebSignIn {
    public enum ProbeResult: String, Sendable {
        case waiting
        case loading
        case shell
        case ready
    }

    public static func sessionCookies(_ cookies: [HTTPCookie]) -> [String: String] {
        // Cookie names can occur on several domains/paths. Match the API host, not the login page.
        let host = "www.linkedin.com"
        let path = "/voyager/api/"
        let candidates = cookies.filter {
            let domain = $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            let domainMatches = $0.domain.hasPrefix(".") ? host == domain || host.hasSuffix("." + domain) : host == domain
            let pathMatches = $0.path == "/" || path == $0.path || path.hasPrefix($0.path.hasSuffix("/") ? $0.path : $0.path + "/")
            return domainMatches && pathMatches && !$0.value.isEmpty && ($0.expiresDate.map { $0 > Date() } ?? true)
        }.sorted {
            if $0.path.count != $1.path.count { return $0.path.count < $1.path.count }
            return $0.domain.count < $1.domain.count
        }
        return candidates.reduce(into: [:]) { $0[$1.name] = $1.value }
    }

    public static func sessionCookieSignature(_ cookies: [HTTPCookie]) -> String? {
        let selected = sessionCookies(cookies)
        guard let liAt = selected["li_at"], !liAt.isEmpty,
              let jsessionID = selected["JSESSIONID"], !jsessionID.isEmpty else {
            return nil
        }
        return "\(liAt)\u{0}\(jsessionID)"
    }

    public static func hasSessionCookies(_ cookies: [HTTPCookie]) -> Bool {
        sessionCookieSignature(cookies) != nil
    }

    public static let probeScript = #"""
    (() => {
        if (location.protocol !== 'https:' || !/^(www\.)?linkedin\.com$/.test(location.hostname)) return 'waiting';
        const path = location.pathname.toLowerCase();
        if (/\/(login|checkpoint|uas|signup|oauth|authwall)(\/|$)/.test(path)
            || document.querySelector('input[type="password"], input[type="email"], input#username, form.login__form')) return 'waiting';
        if (!/^\/messaging(\/|$)/.test(path)) return 'loading';
        const shell = document.querySelector('.msg-conversations-container, .msg-conversations-container__conversations-list, .messaging__main, .msg-thread');
        const rows = Array.from(document.querySelectorAll('.msg-conversation-listitem, .msg-conversations-container__conversations-list > li'));
        if (rows.some(row => !row.closest('[aria-busy="true"]') && (row.innerText || row.textContent || '').trim())) return 'ready';
        return (shell || rows.length > 0) ? 'shell' : 'loading';
    })();
    """#
}
