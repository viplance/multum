import Foundation
import CryptoKit
import CommonCrypto
import MultumCore

/// Interoperability with an account-authorized BiP companion tunnel.
/// Uses Apple's implementations of X25519, HKDF-SHA256, HMAC-SHA256 and AES-CBC.
struct BiPTunnelCipher: Sendable {
    let identity: Curve25519.KeyAgreement.PrivateKey
    let ephemeral: Curve25519.KeyAgreement.PrivateKey
    private var master = Data()
    private var salt = Data()
    private var ticker = false

    init(identityPrivateKey: Data, ephemeralPrivateKey: Data? = nil) throws {
        identity = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: identityPrivateKey)
        ephemeral = try ephemeralPrivateKey.map { try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: $0) }
            ?? Curve25519.KeyAgreement.PrivateKey()
    }

    var loginID: String { Data(SHA256.hash(data: identity.publicKey.rawRepresentation)).base64EncodedString() }
    var ephemeralPublicKey: String { ephemeral.publicKey.rawRepresentation.base64EncodedString() }

    mutating func establish(username: String, mobileIdentity: Data, mobileEphemeral: Data, ticker: Bool) throws {
        let remoteIdentity = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: mobileIdentity)
        let remoteEphemeral = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: mobileEphemeral)
        var input = Data()
        for (local, remote) in [(identity, remoteIdentity), (identity, remoteEphemeral),
                                 (ephemeral, remoteIdentity), (ephemeral, remoteEphemeral)] {
            let secret = try local.sharedSecretFromKeyAgreement(with: remote)
            input.append(secret.withUnsafeBytes { Data($0) })
        }
        salt = Data(SHA256.hash(data: Data("\(username)BipRocks".utf8)))
        self.ticker = ticker
        master = derive(input, count: ticker ? 64 : 80)
    }

    func seal(_ plaintext: Data, nonce: Data? = nil) throws -> (data: String, signature: String) {
        guard !master.isEmpty else { throw ProviderError.protocolError("The BiP mobile tunnel is not authenticated.") }
        var prefix = Data()
        if ticker {
            if let nonce {
                guard nonce.count == 32 else { throw ProviderError.protocolError("Invalid BiP tunnel nonce.") }
                prefix = nonce
            } else {
                prefix = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
            }
        }
        let keys = ticker ? derive(master + prefix, count: 80) : master
        let encrypted = try aes(plaintext, key: keys.prefix(32), iv: keys.suffix(16), operation: CCOperation(kCCEncrypt))
        let ciphertext = prefix + encrypted
        let signature = Data(HMAC<SHA256>.authenticationCode(for: ciphertext,
            using: SymmetricKey(data: keys.subdata(in: 32..<64))))
        return (ciphertext.base64EncodedString(), signature.base64EncodedString())
    }

    func open(data: String, signature: String) throws -> Data {
        guard !master.isEmpty, let ciphertext = Data(base64Encoded: data),
              let tag = Data(base64Encoded: signature), tag.count == 32,
              ciphertext.count <= 8 * 1_024 * 1_024,
              ciphertext.count >= (ticker ? 48 : 16) else {
            throw ProviderError.protocolError("BiP returned an invalid authenticated tunnel payload.")
        }
        let keys = ticker ? derive(master + ciphertext.prefix(32), count: 80) : master
        guard HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: ciphertext,
            using: SymmetricKey(data: keys.subdata(in: 32..<64))) else {
            throw ProviderError.protocolError("BiP tunnel message authentication failed.")
        }
        return try aes(Data(ticker ? ciphertext.dropFirst(32) : ciphertext[...]),
            key: keys.prefix(32), iv: keys.suffix(16), operation: CCOperation(kCCDecrypt))
    }

    private func derive(_ input: Data, count: Int) -> Data {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: input), salt: salt,
            info: Data(), outputByteCount: count)
        return key.withUnsafeBytes { Data($0) }
    }

    private func aes(_ input: Data, key: Data, iv: Data, operation: CCOperation) throws -> Data {
        guard key.count == kCCKeySizeAES256, iv.count == kCCBlockSizeAES128 else {
            throw ProviderError.protocolError("Invalid BiP tunnel key material.")
        }
        var output = Data(count: input.count + kCCBlockSizeAES128)
        var written = 0
        let capacity = output.count
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { bytes in
                key.withUnsafeBytes { secret in
                    iv.withUnsafeBytes { vector in
                        CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            secret.baseAddress, key.count, vector.baseAddress,
                            bytes.baseAddress, input.count, out.baseAddress, capacity, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw ProviderError.protocolError("BiP tunnel encryption operation failed.") }
        output.count = written
        return output
    }
}
