import Foundation
import MultumCore

/// Decode only documented/reverse-engineered field numbers used by the local client.
/// Unknown fields are skipped; strings never stand in for names or preview fields.
enum GoogleChatProtoResponse {
    private enum Value { case integer(UInt64), bytes(Data) }
    private enum Kind { case text, integer, message(String), repeated(String) }
    private static let schemas: [String: [Int: Kind]] = [
        "self": [1:.message("status"),2:.message("revision")],
        "status": [1:.message("userID")], "revision": [1:.integer],
        "world": [1:.repeated("section"),4:.repeated("item")],
        "section": [2:.repeated("item"),3:.integer,5:.integer,6:.text],
        "item": [1:.message("group"),3:.integer,4:.message("readState"),5:.text,6:.message("dmMembers"),13:.message("message"),16:.text,20:.message("nameUsers")],
        "group": [1:.message("spaceID"),3:.message("spaceID")], "spaceID": [1:.text],
        "dmMembers": [1:.repeated("userID"),2:.repeated("membershipLite"),3:.integer], "membershipLite": [1:.message("userID"),2:.integer], "nameUsers": [1:.repeated("userID"),3:.text], "userID": [1:.text,2:.integer],
        "readState": [2:.integer,4:.integer],
        "roster": [1:.repeated("membership"),2:.repeated("member"),3:.text,5:.repeated("memberID")],
        "membership": [1:.message("membershipID"),3:.integer],
        "membershipID": [1:.message("memberID")], "memberID": [1:.message("userID")],
        "members": [1:.repeated("member")], "member": [1:.message("user")],
        "user": [1:.message("userID"),2:.text,3:.text,4:.text],
        "topics": [1:.repeated("topic"),6:.message("receiptSet")],
        "messages": [1:.repeated("message")],
        "topic": [1:.message("topicID"),2:.integer,7:.repeated("message"),15:.integer],
        "topicID": [2:.text,3:.message("group")], "parentID": [4:.message("topicID")],
        "messageID": [1:.message("parentID"),2:.text],
        "message": [1:.message("messageID"),2:.message("user"),3:.integer,8:.integer,10:.text,11:.repeated("annotation"),17:.integer,21:.repeated("reactionSummary")],
        "reactionSummary": [1:.message("emoji"),2:.integer,3:.integer,4:.integer],
        "emoji": [1:.text],
        "annotation": [2:.integer,3:.integer,4:.message("driveMetadata"),5:.message("userMentionMetadata"),7:.message("urlMetadata"),10:.message("uploadMetadata")],
        "userMentionMetadata": [1:.message("userID")],
        "driveMetadata": [1:.text,2:.text,4:.text],
        "urlMetadata": [1:.text,7:.message("url")],
        "url": [1:.text],
        "uploadMetadata": [1:.text,3:.text,4:.text,6:.text,9:.text],
        "receiptSet": [1:.integer,2:.repeated("receipt")], "receipt": [1:.message("userID"),2:.integer,3:.message("user")],
        "createdTopic": [1:.message("topic")], "createdMessage": [1:.message("message")],
        "createdDM": [1:.message("groupDetails")], "groupDetails": [1:.message("group"),2:.text],
        "markedRead": [1:.message("readState")], "updatedReaction": [1:.message("revision")],
        "presences": [1:.repeated("presence")], "presence": [1:.message("userID"),2:.integer,3:.integer]
    ]
    static func decode(_ input: Data, endpoint: String) throws -> [Any] {
        let schema: String
        switch endpoint {
        case "upload_metadata": schema = "uploadMetadata"
        case "get_self_user_status": schema = "self"
        case "paginated_world": schema = "world"
        case "get_members": schema = "members"
        case "list_members": schema = "roster"
        case "list_topics": schema = "topics"
        case "list_messages": schema = "messages"
        case "create_topic": schema = "createdTopic"
        case "create_dm": schema = "createdDM"
        case "create_message", "update_message", "edit_message": schema = "createdMessage"
        case "mark_group_readstate": schema = "markedRead"
        case "update_reaction": schema = "updatedReaction"
        case "get_user_presence": schema = "presences"
        default: throw ProviderError.protocolError("Unsupported Google Chat response type.")
        }
        do { return try message(input, schema: schema, depth: 0) }
        catch {
            guard let decoded = Data(base64Encoded: input, options: .ignoreUnknownCharacters) else { throw error }
            return try message(decoded, schema: schema, depth: 0)
        }
    }
    private static func message(_ data: Data, schema: String, depth: Int) throws -> [Any] {
        guard depth < 24, data.count < 32_000_000, let specification = schemas[schema] else { throw invalid() }
        let bytes = [UInt8](data)
        var cursor = 0, values: [Int: [Value]] = [:]
        func varint() throws -> UInt64 {
            var result: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard cursor < bytes.count else { throw invalid() }
                let byte = bytes[cursor]; cursor += 1
                if shift == 63, byte > 1 { throw invalid() }
                result |= UInt64(byte & 127) << shift
                if byte & 128 == 0 { return result }
            }
            throw invalid()
        }
        while cursor < bytes.count {
            let key = try varint(), field = Int(key >> 3)
            guard field > 0, field < 536_870_912 else { throw invalid() }
            switch key & 7 {
            case 0: values[field,default:[]].append(.integer(try varint()))
            case 2:
                let length = try varint()
                guard length <= UInt64(bytes.count-cursor) else { throw invalid() }
                values[field,default:[]].append(.bytes(Data(bytes[cursor..<cursor+Int(length)]))); cursor += Int(length)
            case 1: guard cursor+8 <= bytes.count else { throw invalid() }; cursor += 8
            case 5: guard cursor+4 <= bytes.count else { throw invalid() }; cursor += 4
            default: throw invalid()
            }
        }
        var result = [Any](repeating: NSNull(), count: specification.keys.max() ?? 0)
        for (field,kind) in specification {
            guard let raw = values[field], let first = raw.first else { continue }
            switch (kind,first) {
            case (.text,.bytes(let bytes)): result[field-1] = String(decoding: bytes, as: UTF8.self)
            case (.integer,.integer(let number)): result[field-1] = NSNumber(value: number)
            case (.message(let child),.bytes(let bytes)): result[field-1] = try message(bytes,schema:child,depth:depth+1)
            case (.repeated(let child),_): result[field-1] = try raw.map { value -> [Any] in
                guard case .bytes(let bytes) = value else { throw invalid() }
                return try message(bytes,schema:child,depth:depth+1)
            }
            default: throw invalid()
            }
        }
        return result
    }
    private static func invalid() -> ProviderError { .protocolError("Invalid Google Chat protobuf response.") }
}
