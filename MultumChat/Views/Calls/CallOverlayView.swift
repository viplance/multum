import SwiftUI
import AVFoundation
import MultumCore

struct CallOverlayView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openURL) private var openURL
    let session: CallSession

    private var descriptor: ProviderDescriptor? {
        appState.registry.descriptor(for: session.providerID)
    }

    var body: some View {
        let coordinator = appState.callCoordinator
        VStack(spacing: 20) {
            HStack {
                MessengerBadgeView(descriptor: descriptor, fallbackID: session.providerID, size: 28)
                Text(descriptor?.displayName ?? session.providerID.rawValue)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(formattedDuration(coordinator.elapsedSeconds))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.black.opacity(0.86))
                    .frame(height: 240)

                if let remoteFrame = appState.remoteCallVideoFrame {
                    Image(decorative: remoteFrame, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: 240)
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
                        .frame(height: 240)
                } else {
                    VStack(spacing: 12) {
                        Circle()
                            .fill(Color(hex: descriptor?.brandColorHex ?? "#3B82F6").gradient)
                            .frame(width: 78, height: 78)
                            .overlay {
                                Image(systemName: session.mediaKind == .video ? "video.fill" : "phone.fill")
                                    .font(.system(size: 32))
                                    .foregroundStyle(.white)
                            }
                        Text(session.peerName)
                            .font(.title3.bold())
                            .foregroundStyle(.white)
                        Text(session.state.label)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
            }

            if session.isIncoming && session.state == .ringing {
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
                // Mic level indicator
                ProgressView(value: (coordinator.isMuted || appState.isCallAllMuted) ? 0 : coordinator.micLevel)
                    .tint(.green)
                    .frame(maxWidth: 260)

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

                if session.externalLaunchURL != nil || appState.supportsJokeVoice(for: session) {
                    HStack(spacing: 10) {
                        if let launchURL = session.externalLaunchURL {
                            Button {
                                openURL(launchURL)
                            } label: {
                                Label("Open Native \(descriptor?.displayName ?? "Provider") Call", systemImage: "arrow.up.right.square")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        if appState.supportsJokeVoice(for: session) {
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
        .frame(width: 480)
        #endif
    }

    private func formattedDuration(_ seconds: Int) -> String {
        String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

#if os(macOS)
private struct CameraPreviewView: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        view.wantsLayer = true
        view.layer = layer
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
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
