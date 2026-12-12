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
    public private(set) var activeSession: CallSession?
    public private(set) var isMuted: Bool = false
    public private(set) var isCameraEnabled: Bool = false
    public private(set) var isSpeakerEnabled: Bool = true
    public private(set) var micLevel: Double = 0.0
    public private(set) var captureSession: AVCaptureSession?
    public private(set) var elapsedSeconds: Int = 0

    private var timerTask: Task<Void, Never>?

    #if os(iOS)
    @ObservationIgnored private lazy var callController = CXCallController()
    #endif

    public override init() {
        super.init()
    }

    public func startCall(
        account: Account,
        conversation: Conversation,
        mediaKind: CallMediaKind,
        provider: (any MessengerProvider)?,
        credentials: AccountCredentials
    ) async throws {
        endCall()

        let session: CallSession
        if let provider {
            session = try await provider.initiateCall(
                account: account,
                conversation: conversation,
                mediaKind: mediaKind,
                credentials: credentials
            )
        } else {
            session = CallSession(
                accountID: account.id,
                providerID: account.providerID,
                conversationID: conversation.id,
                peerName: conversation.title,
                mediaKind: mediaKind,
                state: .dialing
            )
        }

        activeSession = session
        isMuted = false
        isCameraEnabled = (mediaKind == .video)
        elapsedSeconds = 0

        configureMediaIfPermitted(video: mediaKind == .video)
        startCallLifecycleSimulation()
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

    public func endCall() {
        timerTask?.cancel()
        timerTask = nil
        stopCaptureSession()
        if var session = activeSession {
            session.state = .ended
            activeSession = nil
        }
        micLevel = 0
        elapsedSeconds = 0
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
