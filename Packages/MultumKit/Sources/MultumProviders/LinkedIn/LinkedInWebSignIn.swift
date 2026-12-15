import Foundation

/// Completion checks for LinkedIn's interactive sign-in, including external identity providers.
public enum LinkedInWebSignIn {
    public static func hasSessionCookies(_ cookies: [HTTPCookie]) -> Bool {
        let valid = cookies.filter {
            let host = $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return (host == "linkedin.com" || host.hasSuffix(".linkedin.com"))
                && !$0.value.isEmpty && ($0.expiresDate.map { $0 > Date() } ?? true)
        }
        return ["li_at", "JSESSIONID"].allSatisfy { name in valid.contains { $0.name == name } }
    }

    public static let probeScript = #"""
    (() => {
        if (location.protocol !== 'https:' || !/^(www\.)?linkedin\.com$/.test(location.hostname)) return 'waiting';
        const path = location.pathname.toLowerCase();
        if (/\/(login|checkpoint|uas|signup|oauth|authwall)(\/|$)/.test(path)
            || document.querySelector('input[type="password"], input[type="email"], input#username, form.login__form')) return 'waiting';
        if (!/^\/messaging(\/|$)/.test(path)) return 'loading';
        const shell = document.querySelector('.msg-conversations-container, .msg-conversations-container__conversations-list, .messaging__main, .msg-thread');
        const rows = Array.from(document.querySelectorAll('.msg-conversation-listitem'));
        return shell || rows.some(row => (row.innerText || row.textContent || '').trim()) ? 'ready' : 'loading';
    })();
    """#
}
