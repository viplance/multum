import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import MultumCore

struct NativeProtocolAuthSheet: View {
    @Environment(\.dismiss) private var dismiss

    let accountID: UUID
    let descriptor: ProviderDescriptor
    let manager: NativeProtocolManager
    let onAuthenticated: (_ authenticatedAccountID: UUID, _ detectedIdentifier: String) -> Void

    @State private var apiIDInput: String = ""
    @State private var apiHashInput: String = ""
    @State private var editingTelegramAPI = false
    @State private var twoFactorPassword: String = ""
    @State private var didComplete = false

    private var needsTelegramAPISetup: Bool {
        descriptor.id == .telegram && (editingTelegramAPI || !manager.hasSavedTelegramAPICredentials)
    }

    private var qrPayload: String? {
        manager.qrCodePayloadByAccount[accountID]
    }

    private var passwordHint: String? {
        manager.needsPasswordHintByAccount[accountID]
    }

    private var connectedID: String? {
        manager.connectedIdentifierByAccount[accountID]
    }

    private var errorText: String? {
        manager.authErrorByAccount[accountID]
    }

    private var statusText: String {
        manager.authStatusByAccount[accountID] ?? "Initializing \(descriptor.displayName)..."
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                #if os(macOS)
                PopupHeaderView(title: descriptor.displayName) { dismiss() }
                Divider()
                #endif
                VStack(spacing: 18) {
                if needsTelegramAPISetup {
                    telegramAPISetupView
                } else if let connectedID {
                    VStack(spacing: 12) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 56))
                            .foregroundStyle(.green)
                        Text("Connected to \(descriptor.displayName)")
                            .font(.headline)
                        Text(connectedID)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 24)
                } else if let passwordHint {
                    VStack(spacing: 12) {
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 40))
                            .foregroundStyle(.blue)
                        Text("Telegram Two-Step Verification")
                            .font(.headline)
                        if !passwordHint.isEmpty {
                            Text("Hint: \(passwordHint)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        SecureField("2FA Cloud Password", text: $twoFactorPassword)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 280)
                        Button("Unlock Session") {
                            manager.submitTelegramPassword(twoFactorPassword, accountID: accountID)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(twoFactorPassword.isEmpty)
                    }
                    .padding(.vertical, 16)
                } else if let qrPayload, let cgImage = Self.generateQRCode(from: qrPayload) {
                    VStack(spacing: 12) {
                        Image(decorative: cgImage, scale: 1.0)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 240, height: 240)
                            .padding(14)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 16))
                            .shadow(color: .black.opacity(0.08), radius: 8, y: 2)

                        Text(statusText)
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    VStack(spacing: 12) {
                        MultumSpinnerView(height: 22, showsTrack: true)
                            .controlSize(.large)
                        Text(statusText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 32)
                }

                if let errorText, !errorText.isEmpty {
                    Label(errorText, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }

                if descriptor.id == .telegram && !needsTelegramAPISetup && connectedID == nil {
                    Button("Change Telegram API ID / Hash") {
                        apiIDInput = manager.savedTelegramAPIID > 0 ? String(manager.savedTelegramAPIID) : ""
                        apiHashInput = manager.savedTelegramAPIHash
                        editingTelegramAPI = true
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle("\(descriptor.displayName) Sign In")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if connectedID == nil {
                            manager.disconnect(accountID: accountID)
                        }
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 460)
        #endif
        .onAppear {
            if descriptor.id == .telegram {
                apiIDInput = manager.savedTelegramAPIID > 0 ? String(manager.savedTelegramAPIID) : ""
                apiHashInput = manager.savedTelegramAPIHash
            }
            if !needsTelegramAPISetup {
                manager.startAuthSession(accountID: accountID, providerID: descriptor.id)
            }
        }
        .onChange(of: connectedID) { _, newValue in
            guard let id = newValue, !didComplete else { return }
            didComplete = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                onAuthenticated(accountID, id)
                dismiss()
            }
        }
    }

    private var telegramAPISetupView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Telegram MTProto API Credentials")
                .font(.headline)
            Text("Native Telegram access uses your personal Telegram API app ID and Hash (saved locally once).")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let url = URL(string: "https://my.telegram.org/apps") {
                Link("Get free API ID & Hash at my.telegram.org/apps", destination: url)
                    .font(.caption)
            }

            TextField("API ID (numbers, e.g. 12345678)", text: $apiIDInput)
                .textFieldStyle(.roundedBorder)
            SecureField("API Hash (32-character hex string)", text: $apiHashInput)
                .textFieldStyle(.roundedBorder)

            HStack {
                if manager.hasSavedTelegramAPICredentials && editingTelegramAPI {
                    Button("Back") {
                        editingTelegramAPI = false
                    }
                }
                Spacer()
                Button("Continue to QR Code") {
                    if let parsedID = Int(apiIDInput.trimmingCharacters(in: .whitespacesAndNewlines)), parsedID > 0 {
                        manager.saveTelegramAPICredentials(apiID: parsedID, apiHash: apiHashInput)
                        editingTelegramAPI = false
                        manager.startAuthSession(accountID: accountID, providerID: .telegram)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled((Int(apiIDInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) <= 0
                          || apiHashInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: 360)
    }

    private static func generateQRCode(from string: String) -> CGImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        return context.createCGImage(scaled, from: scaled.extent)
    }
}
