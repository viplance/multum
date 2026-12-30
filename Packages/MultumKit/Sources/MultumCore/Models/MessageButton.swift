import Foundation

public enum MessageButtonKind: String, Hashable, Codable, Sendable {
    case callback
    case url
    case webApp
    case reply
    case switchInline
    case unsupported
}

public struct MessageButton: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let text: String
    public let kind: MessageButtonKind
    public let data: String?
    public let url: String?
    public let isInline: Bool

    public init(
        id: String = UUID().uuidString,
        text: String,
        kind: MessageButtonKind,
        data: String? = nil,
        url: String? = nil,
        isInline: Bool = true
    ) {
        self.id = id
        self.text = text
        self.kind = kind
        self.data = data
        self.url = url
        self.isInline = isInline
    }
}
