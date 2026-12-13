import Foundation

public enum CallMediaKind: String, Codable, Sendable, CaseIterable {
    case audio
    case video
}

public enum CallState: Equatable, Hashable, Codable, Sendable {
    case dialing
    case ringing
    case connected
    case ended
    case failed(String)

    public var label: String {
        switch self {
        case .dialing: "Calling..."
        case .ringing: "Ringing..."
        case .connected: "Connected"
        case .ended: "Ended"
        case .failed(let message): "Failed: \(message)"
        }
    }
}

public struct CallSession: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let accountID: UUID
    public let providerID: ProviderID
    public let conversationID: UUID
    public let peerName: String
    public let mediaKind: CallMediaKind
    public var state: CallState
    public let startedAt: Date
    public let externalLaunchURL: URL?
    public var remoteCallID: String?
    public var peerRemoteID: String?
    public var isIncoming: Bool

    public init(
        id: UUID = UUID(),
        accountID: UUID,
        providerID: ProviderID,
        conversationID: UUID,
        peerName: String,
        mediaKind: CallMediaKind,
        state: CallState = .dialing,
        startedAt: Date = Date(),
        externalLaunchURL: URL? = nil,
        remoteCallID: String? = nil,
        peerRemoteID: String? = nil,
        isIncoming: Bool = false
    ) {
        self.id = id
        self.accountID = accountID
        self.providerID = providerID
        self.conversationID = conversationID
        self.peerName = peerName
        self.mediaKind = mediaKind
        self.state = state
        self.startedAt = startedAt
        self.externalLaunchURL = externalLaunchURL
        self.remoteCallID = remoteCallID
        self.peerRemoteID = peerRemoteID
        self.isIncoming = isIncoming
    }
}
