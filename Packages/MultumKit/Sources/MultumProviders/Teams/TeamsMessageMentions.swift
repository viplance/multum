import Foundation
import MultumCore

extension TeamsChatServiceClient {
    /// Resolve mention markup by item ID, never by matching a person's name.
    static func bodyWithMentions(_ html: String, properties: [String: Any]?) -> (body: String, mentions: [MessageMention]) {
        let metadata: [[String: Any]]
        if let values = properties?["mentions"] as? [[String: Any]] { metadata = values }
        else if let json = properties?["mentions"] as? String, let data = json.data(using: .utf8),
                let values = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] { metadata = values }
        else { return (stripHTML(html), []) }

        func attribute(_ name: String, in attributes: String) -> String? {
            let pattern = "(?i)\\b\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: attributes, range: NSRange(attributes.startIndex..., in: attributes)) else { return nil }
            for index in 1...3 where match.range(at: index).location != NSNotFound {
                return (attributes as NSString).substring(with: match.range(at: index))
            }
            return nil
        }
        let byID = Dictionary(metadata.compactMap { item -> (String, [String: Any])? in
            guard let value = item["itemid"] else { return nil }
            return (String(describing: value), item)
        }, uniquingKeysWith: { first, _ in first })
        guard let opening = try? NSRegularExpression(pattern: #"<(span|at)\b([^>]*)>"#, options: [.caseInsensitive]) else {
            return (stripHTML(html), [])
        }
        let source = html as NSString
        let nonce = UUID().uuidString
        var replacements: [(range: NSRange, start: String, end: String, label: String, kind: MessageMention.Kind, peer: String?)] = []
        var consumedEnd = 0
        for match in opening.matches(in: html, range: NSRange(location: 0, length: source.length)) {
            guard match.range.location >= consumedEnd else { continue }
            let tag = source.substring(with: match.range(at: 1)).lowercased()
            let attrs = source.substring(with: match.range(at: 2))
            guard tag == "at" || attribute("itemtype", in: attrs)?.lowercased().contains("schema.skype.com/mention") == true,
                  let id = attribute(tag == "at" ? "id" : "itemid", in: attrs), let item = byID[id] else { continue }
            let type = (item["mentionType"] as? String ?? "").lowercased()
            let peer = item["mri"] as? String ?? ""
            let kind: MessageMention.Kind
            if ["everyone", "team", "channel"].contains(type) { kind = .everyone }
            else if type == "person", peer.hasPrefix("8:") { kind = .person }
            else { continue }
            guard let tags = try? NSRegularExpression(pattern: "</?\(tag)\\b[^>]*>", options: [.caseInsensitive]) else { continue }
            var depth = 1
            var close: NSRange?
            let endOfOpening = NSMaxRange(match.range)
            for nested in tags.matches(in: html, range: NSRange(location: endOfOpening, length: source.length - endOfOpening)) {
                let token = source.substring(with: nested.range)
                depth += token.hasPrefix("</") ? -1 : 1
                if depth == 0 { close = nested.range; break }
            }
            guard let close else { continue }
            let label = stripHTML(source.substring(with: NSRange(location: endOfOpening, length: close.location - endOfOpening)))
            guard !label.isEmpty else { continue }
            let index = replacements.count
            let start = "\u{E000}\(nonce)-\(index)-start\u{E001}"
            let end = "\u{E000}\(nonce)-\(index)-end\u{E001}"
            let range = NSRange(location: match.range.location, length: NSMaxRange(close) - match.range.location)
            replacements.append((range, start, end, label, kind, kind == .person ? peer : nil))
            consumedEnd = NSMaxRange(range)
        }
        var marked = html
        for item in replacements.reversed() {
            guard let range = Range(item.range, in: marked) else { continue }
            marked.replaceSubrange(range, with: item.start + item.label + item.end)
        }
        var body = stripHTML(marked)
        var mentions: [MessageMention] = []
        for item in replacements {
            guard let start = body.range(of: item.start),
                  let end = body.range(of: item.end, range: start.upperBound..<body.endIndex) else { continue }
            let offset = NSRange(body.startIndex..<start.lowerBound, in: body).length
            let label = String(body[start.upperBound..<end.lowerBound])
            body.removeSubrange(end)
            body.removeSubrange(body.range(of: item.start)!)
            mentions.append(MessageMention(kind: item.kind, participantID: item.peer, displayName: label,
                                           offset: offset, length: (label as NSString).length))
        }
        return (body, mentions.filter { $0.isValid(in: body) })
    }
}
