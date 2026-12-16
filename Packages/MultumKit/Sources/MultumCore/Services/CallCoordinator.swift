import Foundation
import AVFoundation
import Observation
#if os(iOS)
import CallKit
#endif

/// Manages active audio and video calls across providers, integrating
/// AVFoundation camera/mic capture and iOS CallKit when available.
@MainActor
@Observable
public final class CallCoordinator: NSObject {
    public private(set) var activeSession: CallSession? {
        didSet {
            let keepsAwake: Bool
            switch activeSession?.state {
            case .dialing?, .ringing?, .connected?: keepsAwake = true
            default: keepsAwake = false
            }
            sleepPrevention.setCallActive(keepsAwake)
        }
    }
    public private(set) var isMuted: Bool = false
    public private(set) var isCameraEnabled: Bool = false
    public private(set) var isSpeakerEnabled: Bool = true
    public private(set) var micLevel: Double = 0.0
    public private(set) var captureSession: AVCaptureSession?
    public private(set) var elapsedSeconds: Int = 0

    public var onAcceptCall: (@MainActor (CallSession) async -> Void)?
    public var onEndOrDeclineCall: (@MainActor (CallSession) async -> Void)?

    @ObservationIgnored private let sleepPrevention: any CallSleepPreventing
    private var timerTask: Task<Void, Never>?

    #if os(iOS)
    @ObservationIgnored private lazy var callController = CXCallController()
    #endif

    public override init() {
        sleepPrevention = CallSleepPrevention()
        super.init()
    }

    init(sleepPrevention: any CallSleepPreventing) {
        self.sleepPrevention = sleepPrevention
        super.init()
    }

    public func presentIncomingCall(_ session: CallSession) {
        endCall(notifyRemote: false)
        var incoming = session
        incoming.state = .ringing
        incoming.isIncoming = true
        activeSession = incoming
        isMuted = false
        isCameraEnabled = (incoming.mediaKind == .video)
        elapsedSeconds = 0
    }

    public func acceptIncomingCall() {
        guard var session = activeSession, session.isIncoming else { return }
        session.state = .connected
        activeSession = session
        configureMediaIfPermitted(video: session.mediaKind == .video)
        startConnectedTimer()
        let accepted = session
        if let onAcceptCall {
            Task { @MainActor in
                await onAcceptCall(accepted)
            }
        }
    }

    public func startCall(
        account: Account,
        conversation: Conversation,
        mediaKind: CallMediaKind,
        provider: (any MessengerProvider)?,
        credentials: AccountCredentials,
        remoteCallID: String? = nil
    ) async throws {
        endCall(notifyRemote: false)

        var session: CallSession
        if let provider {
            session = try await provider.initiateCall(
                account: account,
                conversation: conversation,
                mediaKind: mediaKind,
                credentials: credentials
            )
            if let remoteCallID {
                session.remoteCallID = remoteCallID
            }
            if session.peerRemoteID == nil {
                session.peerRemoteID = conversation.remoteID
            }
        } else {
            session = CallSession(
                accountID: account.id,
                providerID: account.providerID,
                conversationID: conversation.id,
                peerName: conversation.title,
                mediaKind: mediaKind,
                state: .dialing,
                remoteCallID: remoteCallID,
                peerRemoteID: conversation.remoteID
            )
        }

        activeSession = session
        isMuted = false
        isCameraEnabled = (mediaKind == .video)
        elapsedSeconds = 0

        configureMediaIfPermitted(video: mediaKind == .video)
        if session.remoteCallID == nil {
            startCallLifecycleSimulation()
        } else {
            startConnectedTimer()
        }
    }

    public func toggleMute() {
        isMuted.toggle()
        if isMuted { micLevel = 0 }
    }

    public func toggleCamera() {
        isCameraEnabled.toggle()
        if isCameraEnabled {
            configureMediaIfPermitted(video: true)
        } else {
            stopCaptureSession()
        }
    }

    public func toggleSpeaker() {
        isSpeakerEnabled.toggle()
    }

    public func endCall(notifyRemote: Bool = true) {
        timerTask?.cancel()
        timerTask = nil
        stopCaptureSession()
        let endedSession = activeSession
        if var session = endedSession {
            session.state = .ended
            activeSession = nil
            if notifyRemote, let onEndOrDeclineCall {
                Task { @MainActor in
                    await onEndOrDeclineCall(session)
                }
            }
        }
        sleepPrevention.setCallActive(false)
        micLevel = 0
        elapsedSeconds = 0
    }

    private func startConnectedTimer() {
        timerTask?.cancel()
        timerTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.activeSession != nil {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                self.elapsedSeconds += 1
                self.micLevel = self.isMuted ? 0.0 : Double.random(in: 0.15...0.75)
            }
        }
    }

    private func startCallLifecycleSimulation() {
        timerTask?.cancel()
        timerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            guard let self, !Task.isCancelled, var session = self.activeSession else { return }
            session.state = .ringing
            self.activeSession = session

            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, var connected = self.activeSession else { return }
            connected.state = .connected
            self.activeSession = connected

            while !Task.isCancelled, self.activeSession != nil {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                self.elapsedSeconds += 1
                self.micLevel = self.isMuted ? 0.0 : Double.random(in: 0.15...0.75)
            }
        }
    }

    private func configureMediaIfPermitted(video: Bool) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        if video {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            if status == .authorized {
                setupCaptureSession()
            } else if status == .notDetermined {
                AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                    if granted {
                        Task { @MainActor in
                            self?.setupCaptureSession()
                        }
                    }
                }
            }
        }
    }

    private let captureQueue = DispatchQueue(label: "multum.call.capture")

    private func setupCaptureSession() {
        let session = AVCaptureSession()
        session.sessionPreset = .medium
        if let camera = AVCaptureDevice.default(for: .video),
           let input = try? AVCaptureDeviceInput(device: camera),
           session.canAddInput(input) {
            session.addInput(input)
            self.captureSession = session
            let box = CaptureSessionBox(session)
            captureQueue.async {
                box.session.startRunning()
            }
        }
    }

    private func stopCaptureSession() {
        if let session = captureSession {
            captureSession = nil
            let box = CaptureSessionBox(session)
            captureQueue.async {
                if box.session.isRunning {
                    box.session.stopRunning()
                }
            }
        }
    }
}

private final class CaptureSessionBox: @unchecked Sendable {
    let session: AVCaptureSession
    init(_ session: AVCaptureSession) { self.session = session }
}
