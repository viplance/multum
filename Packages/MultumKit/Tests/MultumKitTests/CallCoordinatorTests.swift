import Foundation
import Testing
@testable import MultumCore

@MainActor
private final class SleepPreventionSpy: CallSleepPreventing {
    var isActive = false
    var changes: [Bool] = []

    func setCallActive(_ active: Bool) {
        if active != isActive { changes.append(active) }
        isActive = active
    }
}

@Suite("Call sleep prevention")
@MainActor
struct CallCoordinatorTests {
    @Test("Incoming audio and video calls release protection when declined or ended")
    func incomingCallLifecycle() {
        for mediaKind in CallMediaKind.allCases {
            let protection = SleepPreventionSpy()
            let coordinator = CallCoordinator(sleepPrevention: protection)
            let session = CallSession(
                accountID: UUID(), providerID: ProviderID(rawValue: "test"),
                conversationID: UUID(), peerName: "Caller", mediaKind: mediaKind,
                isIncoming: true
            )
            coordinator.presentIncomingCall(session)
            #expect(protection.isActive)
            coordinator.endCall(notifyRemote: false)
            #expect(!protection.isActive)
            #expect(protection.changes == [true, false])
            coordinator.endCall(notifyRemote: false)
            #expect(protection.changes == [true, false])
        }
    }

    @Test("Accepting an audio call keeps protection through connection")
    func acceptingCall() {
        let protection = SleepPreventionSpy()
        let coordinator = CallCoordinator(sleepPrevention: protection)
        coordinator.presentIncomingCall(CallSession(
            accountID: UUID(), providerID: ProviderID(rawValue: "test"),
            conversationID: UUID(), peerName: "Caller", mediaKind: .audio,
            isIncoming: true
        ))
        coordinator.acceptIncomingCall()
        #expect(coordinator.activeSession?.state == .connected)
        #expect(protection.isActive)
        #expect(protection.changes == [true])
        coordinator.endCall(notifyRemote: false)
        #expect(!protection.isActive)
    }

    @Test("Outgoing calls release protection on cancellation")
    func outgoingCall() async throws {
        let protection = SleepPreventionSpy()
        let coordinator = CallCoordinator(sleepPrevention: protection)
        let account = Account(providerID: ProviderID(rawValue: "test"),
                              displayName: "Test", accountIdentifier: "test")
        let conversation = Conversation(accountID: account.id, providerID: account.providerID,
                                        remoteID: "peer", title: "Peer")
        try await coordinator.startCall(account: account, conversation: conversation,
                                        mediaKind: .audio, provider: nil, credentials: .empty,
                                        remoteCallID: "test-call")
        #expect(coordinator.activeSession?.state == .dialing)
        #expect(protection.isActive)
        coordinator.endCall(notifyRemote: false)
        #expect(protection.changes == [true, false])
    }

}
