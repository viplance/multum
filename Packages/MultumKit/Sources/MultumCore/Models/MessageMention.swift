import Foundation

/// A provider-resolved mention in the plain message body. Offsets use UTF-16,
/// matching native protocol and Foundation text ranges, including emoji.
public struct MessageMention: Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case person, everyone }
    public let kind: Kind
    public let participantID: String?
    public let displayName: String
    public let offset: Int
    public let length: Int

    public init(kind: Kind, participantID: String? = nil, displayName: String, offset: Int, length: Int) {
        self.kind = kind
        self.participantID = participantID
        self.displayName = displayName
        self.offset = offset
        self.length = length
    }

    public func isValid(in body: String) -> Bool {
        let text = body as NSString
        guard offset >= 0, length > 0, offset <= text.length, length <= text.length - offset else { return false }
        // Foundation can form String ranges between UTF-16 surrogate halves.
        // Reject those endpoints before extracting text or creating links.
        for boundary in [offset, offset + length] where boundary < text.length {
            if (0xDC00...0xDFFF).contains(text.character(at: boundary)) { return false }
        }
        return Range(NSRange(location: offset, length: length), in: body) != nil
    }
}
