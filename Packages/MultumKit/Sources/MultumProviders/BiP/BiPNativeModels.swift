import Foundation
import MultumCore

enum BiPNativeModels {
    struct ChatPage: Sendable {
        let conversations: [Conversation]
        let hasMore: Bool
        let cursor: String?
    }

    static func object(_ data: Data) throws -> [String: Any] {
        guard data.count <= 8 * 1_024 * 1_024,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError.protocolError("BiP returned an invalid JSON response.")
        }
        if let error = object["error"], !(error is NSNull),
           (error as? Bool != false), (error as? String != "") {
            throw ProviderError.protocolError("BiP mobile rejected the request.")
        }
        if let code = object["errorcode"], String(describing: code) != "0", !(code is NSNull) {
            throw ProviderError.protocolError("BiP mobile returned an error response.")
        }
        return object
    }

    static func chatPage(_ data: Data, account: Account, ownJID: String) throws -> ChatPage {
        let page = try object(data)
        guard let list = page["list"] as? [[String: Any]] else {
            throw ProviderError.protocolError("BiP chat list response is missing its list.")
        }
        let pinned = page["pinnedList"] as? [[String: Any]] ?? []
        var seen = Set<String>()
        var conversations: [Conversation] = []
        for item in pinned + list {
            guard let rawJID = item["jid"] as? String, rawJID.contains("@") else {
                throw ProviderError.protocolError("BiP chat has no valid JID.")
            }
            let jid = BiPWire.bareJID(rawJID)
            guard seen.insert(jid).inserted else { continue }
            let last: BiPXML?
            if let encoded = item["message"] as? String, !encoded.isEmpty {
                last = try decodeXML(encoded)
            } else { last = nil }
            let group = last?.attributes["type"] == "groupchat" || jid.contains("@conference.")
            let title = (item["subject"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let timestamp = last.flatMap(messageDate) ?? Date(timeIntervalSince1970: 0)
            conversations.append(Conversation(accountID: account.id, providerID: account.providerID,
                remoteID: jid, title: title.flatMap { $0.isEmpty ? nil : $0 } ?? String(jid.split(separator: "@")[0]),
                subtitle: "BiP Native · Paired phone", isGroup: group,
                unreadCount: max(0, Int(string(item["badge"]) ?? "0") ?? 0), lastMessageAt: timestamp,
                lastMessagePreview: last?.child("body")?.text ?? "",
                isPinned: (Double(string(item["pinnedTime"]) ?? "0") ?? 0) > 0,
                isArchived: page["isArchive"] as? Bool ?? false))
        }
        return ChatPage(conversations: conversations, hasMore: page["hasmore"] as? Bool ?? false,
            cursor: string(page["timestamp_down"]))
    }

    static func history(_ data: Data, account: Account, conversation: Conversation, ownJID: String) throws -> [Message] {
        let response = try object(data)
        guard let jid = response["jid"] as? String, BiPWire.bareJID(jid) == conversation.remoteID else {
            throw ProviderError.protocolError("BiP returned history for a different conversation.")
        }
        guard let encoded = response["messages"] as? String else {
            throw ProviderError.protocolError("BiP history response is missing its messages.")
        }
        if encoded.isEmpty { return [] }
        let root = try decodeXML(encoded)
        let elements = root.name == "message" ? [root] : root.children.filter { $0.name == "message" }
        return try elements.map { try message($0, account: account, conversation: conversation, ownJID: ownJID) }
            .sorted { $0.timestamp < $1.timestamp }
    }

    static func message(_ xml: BiPXML, account: Account, conversation: Conversation, ownJID: String) throws -> Message {
        guard let id = xml.attributes["id"], !id.isEmpty,
              let from = xml.attributes["from"], !from.isEmpty,
              let timestamp = messageDate(xml) else {
            throw ProviderError.protocolError("BiP message is missing its identity, sender or timestamp.")
        }
        let bareSender = BiPWire.bareJID(from)
        let bareRecipient = BiPWire.bareJID(xml.attributes["to"] ?? "")
        let isGroup = xml.attributes["type"] == "groupchat"
        let peer = isGroup ? bareSender : (bareSender == ownJID ? bareRecipient : bareSender)
        guard peer == conversation.remoteID else { throw ProviderError.protocolError("BiP message belongs to another chat.") }
        let sender = isGroup ? (from.split(separator: "/", maxSplits: 1).last.map(String.init) ?? bareSender) : bareSender
        let outgoing = isGroup ? sender == ownJID || sender == String(ownJID.split(separator: "@")[0]) : bareSender == ownJID
        let body = xml.child("body")?.text ?? ""
        let file = xml.child("file")
        let displayedBody = body.isEmpty ? (file == nil ? "[Unsupported BiP message]" : "[BiP attachment]") : body
        let reply = xml.child("replied")
        return Message(conversationID: conversation.id, accountID: account.id, providerID: account.providerID,
            remoteID: id, senderID: sender, senderName: outgoing ? "You" : (conversation.isGroup ? sender : conversation.title),
            body: displayedBody, timestamp: timestamp, isOutgoing: outgoing, deliveryStatus: outgoing ? .sent : .delivered,
            replyToMessageID: reply?.child("pid")?.text, replyToSenderName: reply?.child("from")?.text,
            replyToPreview: reply?.child("body")?.text)
    }

    static func outgoing(id: String, ownJID: String, conversation: Conversation, text: String, replyTo: Message?, date: Date) throws -> BiPXML {
        guard conversation.remoteID.contains("@"), !conversation.remoteID.contains("/"),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProviderError.protocolError("BiP requires a valid peer JID and nonempty message text.")
        }
        var children = [BiPXML(name: "body", text: text),
            BiPXML(name: "text", attributes: ["xmlns": "tims:xmpp:messageTypes"]),
            BiPXML(name: "sentTime", attributes: ["xmlns": BiPWire.extensions], text: String(Int64(date.timeIntervalSince1970 * 1_000))),
            BiPXML(name: "receipt", attributes: ["xmlns": BiPWire.server]),
            BiPXML(name: "request", attributes: ["xmlns": BiPWire.receipts])]
        if let replyTo {
            guard replyTo.accountID == conversation.accountID, replyTo.conversationID == conversation.id else {
                throw ProviderError.protocolError("The BiP reply target belongs to a different chat.")
            }
            children.append(BiPXML(name: "replied", attributes: ["xmlns": BiPWire.extensions], children: [
                BiPXML(name: "pid", text: replyTo.remoteID), BiPXML(name: "body", text: replyTo.body),
                BiPXML(name: "from", text: replyTo.senderID), BiPXML(name: "messagetype", text: "text"),
                BiPXML(name: "senttime", text: String(Int64(replyTo.timestamp.timeIntervalSince1970 * 1_000)))]))
        }
        return BiPXML(name: "message", attributes: ["xmlns": BiPWire.client, "id": id, "from": ownJID,
            "to": conversation.remoteID, "type": conversation.isGroup ? "groupchat" : "chat"], children: children)
    }

    private static func messageDate(_ xml: BiPXML) -> Date? {
        BiPWire.date(milliseconds: xml.child("sentTime")?.text ?? xml.child("sendTime")?.text)
    }

    private static func decodeXML(_ encoded: String) throws -> BiPXML {
        guard encoded.utf8.count <= 12 * 1_024 * 1_024, let data = Data(base64Encoded: encoded),
              let xml = String(data: data, encoding: .utf8) else { throw ProviderError.protocolError("BiP returned invalid base64 XML.") }
        return try BiPXML.parse(xml)
    }

    private static func string(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }
}
