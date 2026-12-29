import Foundation
import MultumCore

/// A bounded XMPP stanza tree. This parses protocol XML, never a browser DOM.
struct BiPXML: Sendable, Equatable {
    var name: String
    var attributes: [String: String] = [:]
    var children: [BiPXML] = []
    var text: String = ""

    func child(_ name: String, namespace: String? = nil) -> BiPXML? {
        children.first { $0.name == name && (namespace == nil || $0.attributes["xmlns"] == namespace) }
    }

    var xml: String {
        let attrs = attributes.sorted { $0.key < $1.key }
            .map { " \($0.key)=\"\(Self.escape($0.value))\"" }.joined()
        let content = Self.escape(text) + children.map(\.xml).joined()
        return content.isEmpty ? "<\(name)\(attrs)/>" : "<\(name)\(attrs)>\(content)</\(name)>"
    }

    static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    static func parse(_ string: String) throws -> BiPXML {
        guard string.utf8.count <= 8 * 1_024 * 1_024,
              !string.localizedCaseInsensitiveContains("<!DOCTYPE"),
              !string.localizedCaseInsensitiveContains("<!ENTITY") else {
            throw ProviderError.protocolError("BiP returned an oversized stanza or a forbidden XML declaration.")
        }
        let delegate = Parser()
        let parser = XMLParser(data: Data(string.utf8))
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), !delegate.invalid, let root = delegate.root else {
            throw ProviderError.protocolError("BiP returned malformed XMPP XML.")
        }
        return root
    }

    private final class Parser: NSObject, XMLParserDelegate {
        var stack: [BiPXML] = []
        var root: BiPXML?
        var invalid = false

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            guard stack.count < 64 else { invalid = true; parser.abortParsing(); return }
            var attrs = attributeDict
            if let namespaceURI, !namespaceURI.isEmpty { attrs["xmlns"] = namespaceURI }
            stack.append(BiPXML(name: elementName, attributes: attrs))
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard !stack.isEmpty else { return }
            stack[stack.count - 1].text += string
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            guard let string = String(data: CDATABlock, encoding: .utf8) else {
                invalid = true; parser.abortParsing(); return
            }
            self.parser(parser, foundCharacters: string)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            guard let node = stack.popLast() else { invalid = true; return }
            if stack.isEmpty { root = node } else { stack[stack.count - 1].children.append(node) }
        }
    }
}

enum BiPWire {
    static let client = "jabber:client"
    static let extensions = "tims:xmpp:messageExtensions"
    static let server = "tims:xmpp:server"
    static let tunnel = "tims:xmpp:tunnel"
    static let receipts = "urn:xmpp:receipts"

    static func envelope(id: String, jid: String, request: Int = 4, payload: BiPXML) -> BiPXML {
        BiPXML(name: "message", attributes: ["xmlns": client, "id": id,
            "from": "\(jid)/BipWebClient", "to": "\(jid)/BipMobileClient", "request": String(request)],
            children: [payload,
                BiPXML(name: "sentTime", attributes: ["xmlns": extensions], text: String(Int64(Date().timeIntervalSince1970 * 1_000))),
                BiPXML(name: "receipt", attributes: ["xmlns": server]),
                BiPXML(name: "request", attributes: ["xmlns": receipts])])
    }

    static func bareJID(_ value: String) -> String { String(value.split(separator: "/", maxSplits: 1).first ?? "") }

    static func date(milliseconds: String?) -> Date? {
        guard let milliseconds, let value = Double(milliseconds), value.isFinite, value > 0 else { return nil }
        return Date(timeIntervalSince1970: value / 1_000)
    }
}
