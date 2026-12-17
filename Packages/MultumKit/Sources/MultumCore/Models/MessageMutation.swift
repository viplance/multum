import Foundation

/// Independent fields let concurrent reactions, edits and pin changes preserve each other.
public enum MessageMutation: Sendable, Equatable {
    public enum Field: Sendable, Hashable { case body, pinned, deletion }
    case body(String)
    case pinned(Bool)
    case delete

    public var field: Field {
        switch self {
        case .body: .body
        case .pinned: .pinned
        case .delete: .deletion
        }
    }

    public func applying(to message: Message) -> Message? {
        switch self {
        case .body(let text): message.updatingBody(text, isEdited: true)
        case .pinned(let pinned): message.updatingPinned(pinned)
        case .delete: nil
        }
    }

    public func matches(_ message: Message) -> Bool {
        switch self {
        case .body(let text): message.body == text
        case .pinned(let pinned): message.isPinned == pinned
        case .delete: false
        }
    }
}
