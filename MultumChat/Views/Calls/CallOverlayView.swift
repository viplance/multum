import SwiftUI
import AVFoundation
import Observation
import MultumCore
#if os(macOS)
import AppKit
import CoreAudio

private struct CallAudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

private enum CallAudioDeviceManager {
    static func devices(isInput: Bool) -> [CallAudioDevice] {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0, nil,
            &dataSize
        ) == noErr, dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0, nil,
            &dataSize,
            &deviceIDs
        ) == noErr else { return [] }

        let scope = isInput ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput
        var result: [CallAudioDevice] = []
        for deviceID in deviceIDs {
            var streamAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(deviceID, &streamAddress, 0, nil, &streamSize) == noErr,
                  streamSize > 0 else { continue }

            guard let uid = stringProperty(deviceID: deviceID, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(deviceID: deviceID, selector: kAudioDevicePropertyDeviceNameCFString)
            else { continue }
            result.append(CallAudioDevice(id: deviceID, uid: uid, name: name))
        }
        return result
    }

    static func setDefaultDevice(_ deviceID: AudioDeviceID, isInput: Bool) {
        var id = deviceID
        var address = AudioObjectPropertyAddress(
            mSelector: isInput ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size),
            &id
        )
    }

    private static func stringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfValue: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfValue) == noErr,
              let value = cfValue?.takeRetainedValue() else { return nil }
        return value as String
    }
}
#endif

struct CallOverlayView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openURL) private var openURL
    let session: CallSession
    #if os(macOS)
    @State private var inputDevices: [CallAudioDevice] = []
    @State private var outputDevices: [CallAudioDevice] = []
    @State private var selectedInputUID: String = ""
    @State private var selectedOutputUID: String = ""
    #endif
    @State private var isRelayOnlyWarning = false

    private var activeSession: CallSession {
        appState.callCoordinator.activeSession ?? session
    }

    private var descriptor: ProviderDescriptor? {
        appState.registry.descriptor(for: activeSession.providerID)
    }

    var body: some View {
        let coordinator = appState.callCoordinator
        let currentSession = activeSession
        VStack(spacing: 20) {
            HStack {
                MessengerBadgeView(descriptor: descriptor, fallbackID: currentSession.providerID, size: 28)
                Text(descriptor?.displayName ?? currentSession.providerID.rawValue)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                #if os(macOS)
                Button {
                    CallWindowController.shared.toggleFullScreen()
                } label: {
                    Label(
                        CallWindowController.shared.isFullScreen ? "Exit Full Screen" : "Full Screen",
                        systemImage: CallWindowController.shared.isFullScreen
                            ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
                    )
                }
                .buttonStyle(.bordered)
                #endif
                Text(formattedDuration(coordinator.elapsedSeconds))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.black.opacity(0.86))
                    #if os(macOS)
                    .frame(minHeight: 240, maxHeight: .infinity)
                    #else
                    .frame(height: 240)
                    #endif

                if let remoteFrame = appState.remoteCallVideoFrame {
                    Image(decorative: remoteFrame, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        #if os(macOS)
                        .frame(maxWidth: .infinity, minHeight: 240, maxHeight: .infinity)
                        #else
                        .frame(maxWidth: .infinity, maxHeight: 240)
                        #endif
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(alignment: .bottomTrailing) {
                            if coordinator.isCameraEnabled, let capture = coordinator.captureSession {
                                CameraPreviewView(session: capture)
                                    .frame(width: 96, height: 72)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(.white.opacity(0.35), lineWidth: 1)
                                    )
                                    .padding(10)
                            }
                        }
                } else if coordinator.isCameraEnabled, let capture = coordinator.captureSession {
                    CameraPreviewView(session: capture)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        #if os(macOS)
                        .frame(maxWidth: .infinity, minHeight: 240, maxHeight: .infinity)
                        #else
                        .frame(height: 240)
                        #endif
                } else {
                    VStack(spacing: 12) {
                        Circle()
                            .fill(Color(hex: descriptor?.brandColorHex ?? "#3B82F6").gradient)
                            .frame(width: 78, height: 78)
                            .overlay {
                                Image(systemName: currentSession.mediaKind == .video ? "video.fill" : "phone.fill")
                                    .font(.system(size: 32))
                                    .foregroundStyle(.white)
                            }
                        Text(currentSession.peerName)
                            .font(.title3.bold())
                            .foregroundStyle(.white)
                        Text(currentSession.state.label)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
            }

            if currentSession.isIncoming && currentSession.state == .ringing {
                HStack(spacing: 16) {
                    Button {
                        coordinator.acceptIncomingCall()
                    } label: {
                        Label("Answer", systemImage: "phone.fill")
                            .frame(maxWidth: 160)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)

                    Button(role: .destructive) {
                        coordinator.endCall()
                    } label: {
                        Label("Decline", systemImage: "phone.down.fill")
                            .frame(maxWidth: 160)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
            } else {
                if isRelayOnlyWarning && currentSession.providerID == .telegram {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(L("Relay-only connection (P2P disabled). Audio may fail."))
                            .font(.caption)
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.orange.opacity(0.14))
                    )
                }

                // Mic level indicator
                ProgressView(value: (coordinator.isMuted || appState.isCallAllMuted) ? 0 : coordinator.micLevel)
                    .tint(.green)
                    .frame(maxWidth: 260)

                #if os(macOS)
                HStack(spacing: 12) {
                    Picker(selection: $selectedInputUID) {
                        Text(L("System Default")).tag("")
                        ForEach(inputDevices) { device in
                            Text(device.name).tag(device.uid)
                        }
                    } label: {
                        Image(systemName: "mic.fill")
                    }
                    .frame(maxWidth: 200)
                    .onChange(of: selectedInputUID) { _, uid in
                        if let device = inputDevices.first(where: { $0.uid == uid }) {
                            CallAudioDeviceManager.setDefaultDevice(device.id, isInput: true)
                        }
                    }

                    Picker(selection: $selectedOutputUID) {
                        Text(L("System Default")).tag("")
                        ForEach(outputDevices) { device in
                            Text(device.name).tag(device.uid)
                        }
                    } label: {
                        Image(systemName: "speaker.wave.2.fill")
                    }
                    .frame(maxWidth: 200)
                    .onChange(of: selectedOutputUID) { _, uid in
                        if let device = outputDevices.first(where: { $0.uid == uid }) {
                            CallAudioDeviceManager.setDefaultDevice(device.id, isInput: false)
                        }
                    }
                }
                .controlSize(.small)
                .onAppear {
                    isRelayOnlyWarning = appState.telegramVoIP.isRelayOnly
                    appState.telegramVoIP.onRelayOnlyChange = { relayOnly in
                        Task { @MainActor in
                            isRelayOnlyWarning = relayOnly
                        }
                    }
                    inputDevices = CallAudioDeviceManager.devices(isInput: true)
                    outputDevices = CallAudioDeviceManager.devices(isInput: false)
                }
                #endif

                HStack(spacing: 10) {
                    Button {
                        appState.toggleCallMute()
                    } label: {
                        Label(coordinator.isMuted ? "Unmute" : "Mute", systemImage: coordinator.isMuted ? "mic.slash.fill" : "mic.fill")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        appState.toggleCallCamera()
                    } label: {
                        Label(coordinator.isCameraEnabled ? "Camera Off" : "Camera On", systemImage: coordinator.isCameraEnabled ? "video.fill" : "video.slash.fill")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        appState.toggleCallSpeaker()
                    } label: {
                        Label("Speaker", systemImage: coordinator.isSpeakerEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    }
                    .buttonStyle(.bordered)

                    if appState.isCallAllMuted {
                        Button {
                            appState.toggleCallAllMuted()
                        } label: {
                            Label("Resume", systemImage: "play.circle.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                    } else {
                        Button {
                            appState.toggleCallAllMuted()
                        } label: {
                            Label("Mute All", systemImage: "pause.circle.fill")
                        }
                        .buttonStyle(.bordered)
                    }
                }

                if currentSession.externalLaunchURL != nil || appState.supportsJokeVoice(for: currentSession) {
                    HStack(spacing: 10) {
                        if let launchURL = currentSession.externalLaunchURL {
                            Button {
                                openURL(launchURL)
                            } label: {
                                Label("Open Native \(descriptor?.displayName ?? "Provider") Call", systemImage: "arrow.up.right.square")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        if appState.supportsJokeVoice(for: currentSession) {
                            if appState.isJokeVoiceEnabled {
                                Button {
                                    appState.toggleJokeVoice()
                                } label: {
                                    Label("Joke", systemImage: "face.smiling.inverse")
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .controlSize(.small)
                                .help("Shift voice up 1 octave (active)")
                            } else {
                                Button {
                                    appState.toggleJokeVoice()
                                } label: {
                                    Label("Joke", systemImage: "face.smiling")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help("Shift voice up 1 octave")
                            }
                        }
                    }
                }

                Button(role: .destructive) {
                    coordinator.endCall()
                } label: {
                    Label("End Call", systemImage: "phone.down.fill")
                        .frame(maxWidth: 220)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(24)
        #if os(macOS)
        .frame(minWidth: 560, maxWidth: .infinity, minHeight: 520, maxHeight: .infinity)
        #endif
    }

    private func formattedDuration(_ seconds: Int) -> String {
        String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

#if os(macOS)
@MainActor
@Observable
final class CallWindowController: NSObject, NSWindowDelegate {
    static let shared = CallWindowController()
    private var window: NSWindow?
    private(set) var isFullScreen = false
    private weak var appState: AppState?
    private var currentSessionID: UUID?
    private var suppressEndOnClose = false

    func show(session: CallSession, appState: AppState) {
        self.appState = appState
        let sessionChanged = (currentSessionID != session.id)
        currentSessionID = session.id

        if let existing = window {
            existing.title = session.peerName
            if sessionChanged || existing.contentViewController == nil {
                existing.contentViewController = makeHost(session: session, appState: appState)
            }
            if !existing.isVisible {
                existing.makeKeyAndOrderFront(nil)
            } else if sessionChanged {
                existing.makeKeyAndOrderFront(nil)
            }
            return
        }

        let host = makeHost(session: session, appState: appState)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = session.peerName
        win.contentMinSize = NSSize(width: 560, height: 520)
        win.collectionBehavior.insert(.fullScreenPrimary)
        win.standardWindowButton(.zoomButton)?.isEnabled = true
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentViewController = host
        win.setContentSize(NSSize(width: 760, height: 640))
        win.center()
        win.makeKeyAndOrderFront(nil)
        self.window = win
    }

    private func makeHost(session: CallSession, appState: AppState) -> NSHostingController<some View> {
        let host = NSHostingController(
            rootView: CallOverlayView(session: session).environment(appState)
        )
        // Let the user size the window; video frames must not drive window constraints.
        host.sizingOptions = []
        return host
    }

    func toggleFullScreen() {
        window?.toggleFullScreen(nil)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        isFullScreen = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        isFullScreen = false
    }

    func close() {
        currentSessionID = nil
        guard let window, window.isVisible else { return }
        suppressEndOnClose = true
        window.close()
        suppressEndOnClose = false
    }

    func windowWillClose(_ notification: Notification) {
        currentSessionID = nil
        if !suppressEndOnClose {
            appState?.callCoordinator.endCall()
        }
    }
}
#endif

#if os(macOS)
private struct CameraPreviewView: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.wantsLayer = true
        view.layer = layer
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let previewLayer = nsView.layer as? AVCaptureVideoPreviewLayer {
            if previewLayer.session !== session {
                previewLayer.session = session
            }
            previewLayer.frame = nsView.bounds
        }
    }
}
#else
private struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        uiView.layer.sublayers?.first?.frame = uiView.bounds
    }
}
#endif
