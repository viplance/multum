import Foundation
import MultumCore

@MainActor
extension AppState {
    func wireCallCallbacks() {
        nativeProtocols.onIncomingCall = { [weak self] accountID, providerID, chatRemoteID, peerName, callID, isVideo in
            guard let self else { return }
            let matchedConv = self.conversations.first(where: {
                $0.accountID == accountID && $0.remoteID == chatRemoteID
            })
            let mediaKind: CallMediaKind = isVideo ? .video : .audio
            let session = CallSession(
                accountID: accountID,
                providerID: providerID,
                conversationID: matchedConv?.id ?? UUID(),
                peerName: matchedConv?.title ?? peerName,
                mediaKind: mediaKind,
                state: .ringing,
                remoteCallID: callID,
                peerRemoteID: chatRemoteID,
                isIncoming: true
            )
            self.callCoordinator.presentIncomingCall(session)

            if let acc = self.account(for: accountID) {
                let notifyConv = matchedConv ?? Conversation(
                    accountID: accountID,
                    providerID: providerID,
                    remoteID: chatRemoteID,
                    title: peerName
                )
                let callNote = Message(
                    conversationID: notifyConv.id,
                    accountID: accountID,
                    providerID: providerID,
                    remoteID: "call-notify-\(callID)",
                    senderID: chatRemoteID,
                    senderName: peerName,
                    body: isVideo ? "Incoming video call" : "Incoming voice call",
                    isOutgoing: false
                )
                let provName = self.registry.descriptor(for: providerID)?.displayName ?? providerID.rawValue
                Task {
                    _ = await self.notificationCoordinator.notifyIfAllowed(
                        account: acc,
                        conversation: notifyConv,
                        message: callNote,
                        providerName: provName
                    )
                }
            }
        }

        nativeProtocols.onCallReady = { [weak self] accountID, payload in
            guard let self else { return }
            self.remoteCallVideoFrame = nil
            self.telegramVoIP.onEmitSignalingData = { [weak self] callID, dataBase64 in
                Task { @MainActor in
                    self?.nativeProtocols.sendCallSignalingData(
                        accountID: accountID,
                        callID: callID,
                        dataBase64: dataBase64
                    )
                }
            }
            self.telegramVoIP.onRemoteVideoFrame = { [weak self] image in
                Task { @MainActor in
                    self?.remoteCallVideoFrame = image
                }
            }
            self.telegramVoIP.start(payload: payload)
        }

        nativeProtocols.onCallSignalingData = { [weak self] _, callID, dataBase64 in
            self?.telegramVoIP.receiveSignalingData(callID: callID, dataBase64: dataBase64)
        }

        nativeProtocols.onCallEnded = { [weak self] _, callID, reason in
            guard let self else { return }
            guard let current = self.callCoordinator.activeSession,
                  current.remoteCallID == callID else { return }
            self.isJokeVoiceEnabled = false
            self.isCallAllMuted = false
            self.remoteCallVideoFrame = nil
            self.telegramVoIP.stop()
            self.callCoordinator.endCall(notifyRemote: false)
            switch reason {
            case "offline":
                self.lastSyncBanner = L("User is offline — call ended")
            case "missed":
                self.lastSyncBanner = L("No answer — call ended")
            case "busy":
                self.lastSyncBanner = L("User is busy")
            default:
                break
            }
        }
    }

    public func startCall(mediaKind: CallMediaKind, conversation targetConversation: Conversation? = nil) async {
        guard let conv = targetConversation ?? selectedConversation,
              let acc = account(for: conv.accountID) else { return }
        isJokeVoiceEnabled = false
        isCallAllMuted = false
        remoteCallVideoFrame = nil
        let provider = registry.provider(for: acc.providerID)
        let creds = keychain.load(for: acc.id)
        do {
            var remoteCallID: String?
            if !acc.isDemo, let desc = registry.descriptor(for: acc.providerID), desc.authStrategy == .qrOrPhone {
                remoteCallID = try await nativeProtocols.startCall(account: acc, conversation: conv, mediaKind: mediaKind)
            }
            try await callCoordinator.startCall(
                account: acc,
                conversation: conv,
                mediaKind: mediaKind,
                provider: provider,
                credentials: creds,
                remoteCallID: remoteCallID
            )
        } catch {
            lastSyncBanner = "\(providerDisplayName(for: conv.providerID)): \(error.localizedDescription)"
        }
    }

    public func supportsJokeVoice(for session: CallSession) -> Bool {
        #if os(macOS)
        return session.providerID == .telegram && telegramVoIP.isNativeEngineLinked
        #else
        return false
        #endif
    }

    public func toggleJokeVoice() {
        isJokeVoiceEnabled.toggle()
        telegramVoIP.setJokeVoiceEnabled(isJokeVoiceEnabled)
    }

    public func toggleCallMute() {
        callCoordinator.toggleMute()
        telegramVoIP.setMuted(callCoordinator.isMuted)
    }

    public func toggleCallCamera() {
        callCoordinator.toggleCamera()
        telegramVoIP.setCameraEnabled(callCoordinator.isCameraEnabled)
    }

    public func toggleCallSpeaker() {
        callCoordinator.toggleSpeaker()
        telegramVoIP.setSpeakerEnabled(callCoordinator.isSpeakerEnabled)
    }

    public func toggleCallAllMuted() {
        isCallAllMuted.toggle()
        telegramVoIP.setAllMuted(isCallAllMuted)
    }
}
