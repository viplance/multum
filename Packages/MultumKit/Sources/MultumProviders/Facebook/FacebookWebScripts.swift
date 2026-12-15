import Foundation

/// Messenger's web client decrypts personal-account history locally. These scripts
/// are the fallback until the provider has a direct encrypted-client transport.
public enum FacebookWebScripts {
    public static let messageRowSelector = "[role=\"main\"] [data-message-id], [role=\"main\"] [role=\"row\"], [role=\"main\"] [data-testid=\"message-container\"]"

    public static let hasMessagesJS = "Boolean(document.querySelector('\(messageRowSelector)'))"

    public static let extractMessagesJS = makeExtractMessagesJS(
        rowSelector: messageRowSelector,
        senderSelector: "h4, h5, [data-sender-name]",
        bodySelector: "[dir=\"auto\"]",
        outgoingCheck: "Boolean(node.querySelector('[aria-label*=\"You sent\" i], [class*=\"outgoing\" i]'))"
    )

    private static let restoreHelper = #"""
    const isUnrestored = text => /^(message not restored|сообщение не восстановлено|паведамленне не адноўлена)[.!\s]*$/i.test(text.trim());
    """#

    public static let messageStatusJS = """
    (() => {
        \(restoreHelper)
        const locked = Array.from(document.querySelectorAll('[role="main"] [data-message-id], [role="main"] [role="row"]'))
            .some(node => isUnrestored(node.innerText || node.textContent || ''));
        return locked ? 'Restore encrypted Messenger messages in Settings → Facebook → globe, then click Done and sync again.' : '';
    })();
    """

    private static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value) else { return "\"\"" }
        return String(decoding: data, as: UTF8.self)
    }

    private static let jsTextHelper = """
    const elText = (el) => ((el?.innerText || el?.textContent || '').trim());
    const extractRowTime = (el, lines) => {
        const timeEl = el.querySelector('time[datetime], time, abbr[title], [data-tid*="timestamp" i], [class*="time" i], [class*="date" i]');
        const attr = (timeEl?.getAttribute('datetime') || timeEl?.getAttribute('title') || '').trim();
        if (attr) return attr;
        const t = elText(timeEl);
        if (t) return t;
        if (lines && lines.length > 1) {
            const match = lines.slice(1).find(l => /^(\\d+[smhdw]|\\d{1,2}:\\d{2}(\\s?[AP]M)?|yesterday)$/i.test(l));
            if (match) return match;
        }
        return '';
    };
    """

    private static let jsImageToDataURLHelper = """
    const imgToDataURL = (img) => {
        try {
            const src = img.currentSrc || img.src || '';
            if (src.startsWith('data:image/') && src.length < 400000) return src;
            const rect = img.getBoundingClientRect();
            const w = img.naturalWidth || Math.round(rect.width) || 0;
            const h = img.naturalHeight || Math.round(rect.height) || 0;
            if (w < 16 || h < 16) return '';
            const maxDim = 640;
            const scale = Math.min(1, maxDim / Math.max(w, h));
            const canvas = document.createElement('canvas');
            canvas.width = Math.max(1, Math.round(w * scale));
            canvas.height = Math.max(1, Math.round(h * scale));
            const ctx = canvas.getContext('2d');
            if (!ctx) return '';
            ctx.drawImage(img, 0, 0, canvas.width, canvas.height);
            return canvas.toDataURL('image/jpeg', 0.82);
        } catch (e) {
            return '';
        }
    };
    """

    private static func makeExtractMessagesJS(rowSelector: String, senderSelector: String, bodySelector: String, outgoingCheck: String = "false") -> String {
        return """
        (() => {
            \(jsTextHelper)
            \(restoreHelper)
            \(jsImageToDataURLHelper)
            const fileExtRegex = /\\.(pdf|docx?|xlsx?|pptx?|zip|rar|7z|csv|txt|rtf|pages|numbers|key|mp3|ogg|wav|mp4|mov)\\b/i;
            const nodes = Array.from(document.querySelectorAll(\(jsStringLiteral(rowSelector)))).slice(-100);
            const items = [];
            for (const node of nodes) {
                // A legacy row may wrap a modern message container; import it once.
                if (!node.hasAttribute('data-message-id') && node.querySelector('[data-message-id]')) continue;
                const remoteID = (node.getAttribute('data-message-id') || node.id || node.getAttribute('data-testid') || '').trim();
                const isOutgoing = Boolean(\(outgoingCheck));
                const sender = elText(node.querySelector(\(jsStringLiteral(senderSelector))));
                const bodyEl = node.querySelector(\(jsStringLiteral(bodySelector)));
                let body = elText(bodyEl);
                if (!body && !bodyEl) {
                    const lines = elText(node).split('\\n').map(s => s.trim()).filter(Boolean);
                    body = lines.join('\\n').trim();
                }

                if (isUnrestored(body)) continue;

                const timeEl = node.querySelector('time[datetime], time, abbr[title], [data-tid*="timestamp" i], [class*="time" i]');
                const timeText = (timeEl?.getAttribute('datetime') || timeEl?.getAttribute('title') || elText(timeEl) || '').trim();

                let deliveryStatus = isOutgoing ? 'sent' : 'read';
                if (isOutgoing) {
                    const statusHints = Array.from(node.querySelectorAll('[aria-label], [title], [data-testid]'))
                        .map(el => (el.getAttribute('aria-label') || el.getAttribute('title') || el.getAttribute('data-testid') || '').toLowerCase())
                        .join(' ');
                    if (/(^|\\b)(seen|read|прочитан|просмотрен)(\\b|$)/i.test(statusHints)) {
                        deliveryStatus = 'read';
                    } else if (/(^|\\b)(delivered|доставлен)(\\b|$)/i.test(statusHints)) {
                        deliveryStatus = 'delivered';
                    }
                }

                const attachments = [];
                const seenFiles = new Set();
                for (const el of Array.from(node.querySelectorAll('a[download], a[href], span, div[title]'))) {
                    const candidate = (el.getAttribute('download') || el.getAttribute('title') || elText(el)).trim();
                    if (candidate && candidate.length <= 160 && !candidate.includes('\\n') && fileExtRegex.test(candidate) && !seenFiles.has(candidate)) {
                        seenFiles.add(candidate);
                        attachments.push({ kind: 'document', filename: candidate, dataURL: '' });
                    }
                }
                if (node.querySelector('audio')) attachments.push({ kind: 'audio', filename: 'Voice Message.ogg', dataURL: '' });
                const hasVideo = Boolean(node.querySelector('video'));
                if (hasVideo) attachments.push({ kind: 'video', filename: 'Video.mp4', dataURL: '' });
                for (const img of Array.from(node.querySelectorAll('img'))) {
                    const src = img.currentSrc || img.src || '';
                    if (!src || src.includes('emoji')) continue;
                    const rect = img.getBoundingClientRect();
                    if (src.startsWith('blob:') || src.startsWith('data:image/') || (rect.width >= 60 && rect.height >= 40)) {
                        attachments.push({ kind: 'image', filename: hasVideo ? 'Video Preview.jpg' : 'Photo.jpg', dataURL: imgToDataURL(img) });
                        break;
                    }
                }
                if (!body && attachments.length === 0) continue;
                items.push({ remoteID, isOutgoing, deliveryStatus, sender, body, timeText, attachments });
            }
            return JSON.stringify(items);
        })();
        """
    }

}
