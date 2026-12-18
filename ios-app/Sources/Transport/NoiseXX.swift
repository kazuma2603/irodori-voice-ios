import CryptoKit
import Foundation

/// Noise XX handshake (`noise/noise_xx.py`):
/// `Noise_XX_25519_AESGCM_SHA256`, empty prologue, empty payloads.
/// The device is the initiator; the VM bearer token already
/// authenticated it at the WebSocket upgrade, so message 3 carries an
/// empty payload and a fresh (unpinned) static key.
///
/// CryptoKit covers X25519 (`Curve25519.KeyAgreement`), AES-256-GCM,
/// SHA-256 and HMAC. The Noise HKDF variant (HMAC-based, 2 outputs)
/// is assembled by hand.
enum NoiseXX {
    static let protocolName = Data("Noise_XX_25519_AESGCM_SHA256".utf8)
    static let dhKeyLength = 32
    static let aeadTagLength = 16
    static let minMessage2Length = dhKeyLength + (dhKeyLength + aeadTagLength) + aeadTagLength
    static let minMessage3Length = dhKeyLength + aeadTagLength + aeadTagLength
    static let maxSafeNonce: UInt64 = (1 << 53) - 1

    /// X25519 low-order points, rejected before DH (as in the reference;
    /// CryptoKit would also fail or produce zeros, but the explicit
    /// check keeps the failure mode identical).
    static let lowOrderPoints: [Data] = [
        Data(repeating: 0, count: 32),
        Data([1]) + Data(repeating: 0, count: 31),
        Data([0xE0, 0xEB, 0x7A, 0x7C, 0x3B, 0x41, 0xB8, 0xAE,
              0x16, 0x56, 0xE3, 0xFA, 0xF1, 0x9F, 0xC4, 0x6A,
              0xDA, 0x09, 0x8D, 0xEB, 0x9C, 0x32, 0xB1, 0xFD,
              0x86, 0x62, 0x05, 0x16, 0x5F, 0x49, 0xB8, 0x00]),
        Data([0x5F, 0x9C, 0x95, 0xBC, 0xA3, 0x50, 0x8C, 0x24,
              0xB1, 0xD0, 0xB1, 0x55, 0x9C, 0x83, 0xEF, 0x5B,
              0x04, 0x44, 0x5C, 0xC4, 0x58, 0x1C, 0x8E, 0x86,
              0xD8, 0x22, 0x4E, 0xDD, 0xD0, 0x9F, 0x11, 0x57]),
        Data([0xEC] + [UInt8](repeating: 0xFF, count: 30) + [0x7F]),
        Data([0xED] + [UInt8](repeating: 0xFF, count: 30) + [0x7F]),
        Data([0xEE] + [UInt8](repeating: 0xFF, count: 30) + [0x7F]),
    ]

    static func hmacSHA256(key: Data, data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    /// Noise HKDF: temp = HMAC(ck, ikm); out1 = HMAC(temp, 0x01);
    /// out2 = HMAC(temp, out1 ‖ 0x02) [; out3 likewise].
    static func hkdf(chainingKey: Data, inputKeyMaterial: Data, outputs: Int) -> [Data] {
        precondition(outputs == 2 || outputs == 3)
        let tempKey = hmacSHA256(key: chainingKey, data: inputKeyMaterial)
        let output1 = hmacSHA256(key: tempKey, data: Data([0x01]))
        let output2 = hmacSHA256(key: tempKey, data: output1 + Data([0x02]))
        if outputs == 2 { return [output1, output2] }
        let output3 = hmacSHA256(key: tempKey, data: output2 + Data([0x03]))
        return [output1, output2, output3]
    }

    /// AES-GCM nonce: four zero bytes, then the counter as u64 BE.
    static func nonceIV(_ nonce: UInt64) -> Data {
        var iv = Data(repeating: 0, count: 4)
        var bigEndian = nonce.bigEndian
        withUnsafeBytes(of: &bigEndian) { iv.append(contentsOf: $0) }
        return iv
    }

    static func dh(privateKey: Curve25519.KeyAgreement.PrivateKey,
                   publicKeyBytes: Data) throws -> Data {
        guard publicKeyBytes.count == dhKeyLength else {
            throw TransportError.invalidResponse("x25519: invalid public key length")
        }
        for lowOrder in lowOrderPoints where publicKeyBytes == lowOrder {
            throw TransportError.invalidResponse("x25519: rejected low-order public key")
        }
        let publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKeyBytes)
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
        let secret = shared.withUnsafeBytes { Data($0) }
        guard secret != Data(repeating: 0, count: 32) else {
            throw TransportError.invalidResponse("x25519: DH produced all-zeros output")
        }
        return secret
    }
}

/// Noise CipherState: AES-256-GCM with a monotonic nonce. Unkeyed
/// states pass plaintext through (handshake message 1's empty payload).
/// Any failure poisons the state.
final class NoiseCipherState: @unchecked Sendable {
    private let lock = NSLock()
    private var key: SymmetricKey?
    private var nonce: UInt64 = 0
    private var poisoned = false

    func initializeKey(_ keyData: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        try assertAliveLocked()
        guard keyData.count == 32 else {
            throw TransportError.invalidResponse("CipherState: AES-GCM key must be 32 bytes")
        }
        key = SymmetricKey(data: keyData)
        nonce = 0
    }

    var hasKey: Bool {
        lock.lock()
        defer { lock.unlock() }
        return key != nil
    }

    func encryptWithAD(_ ad: Data, plaintext: Data) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        try assertAliveLocked()
        guard let key else { return plaintext }
        let current = try nextNonceLocked()
        do {
            let sealed = try AES.GCM.seal(
                plaintext, using: key,
                nonce: AES.GCM.Nonce(data: NoiseXX.nonceIV(current)),
                authenticating: ad)
            return sealed.ciphertext + sealed.tag
        } catch {
            poisoned = true
            throw error
        }
    }

    func decryptWithAD(_ ad: Data, ciphertext: Data) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        try assertAliveLocked()
        guard let key else { return ciphertext }
        let current = try nextNonceLocked()
        guard ciphertext.count >= NoiseXX.aeadTagLength else {
            poisoned = true
            throw TransportError.invalidResponse("CipherState: decrypt failed")
        }
        do {
            let body = ciphertext.prefix(ciphertext.count - NoiseXX.aeadTagLength)
            let tag = ciphertext.suffix(NoiseXX.aeadTagLength)
            let sealed = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: NoiseXX.nonceIV(current)),
                ciphertext: Data(body), tag: Data(tag))
            return try AES.GCM.open(sealed, using: key, authenticating: ad)
        } catch {
            poisoned = true
            throw TransportError.invalidResponse("CipherState: decrypt failed")
        }
    }

    private func assertAliveLocked() throws {
        if poisoned {
            throw TransportError.invalidResponse("CipherState: poisoned after prior failure")
        }
    }

    private func nextNonceLocked() throws -> UInt64 {
        guard nonce < NoiseXX.maxSafeNonce else {
            poisoned = true
            throw TransportError.invalidResponse("CipherState: nonce exhausted")
        }
        defer { nonce += 1 }
        return nonce
    }
}

private final class NoiseSymmetricState {
    private var chainingKey = Data(repeating: 0, count: 32)
    private var hash = Data(repeating: 0, count: 32)
    private var cipher = NoiseCipherState()

    func initialize() {
        var padded = Data(repeating: 0, count: 32)
        padded.replaceSubrange(0..<NoiseXX.protocolName.count, with: NoiseXX.protocolName)
        hash = padded
        chainingKey = hash
        mixHash(Data()) // empty prologue
    }

    func mixHash(_ data: Data) {
        hash = Data(SHA256.hash(data: hash + data))
    }

    func mixKey(_ inputKeyMaterial: Data) throws {
        let outputs = NoiseXX.hkdf(
            chainingKey: chainingKey, inputKeyMaterial: inputKeyMaterial, outputs: 2)
        chainingKey = outputs[0]
        cipher = NoiseCipherState()
        try cipher.initializeKey(outputs[1])
    }

    func encryptAndHash(_ plaintext: Data) throws -> Data {
        let ciphertext = try cipher.encryptWithAD(hash, plaintext: plaintext)
        mixHash(ciphertext)
        return ciphertext
    }

    func decryptAndHash(_ ciphertext: Data) throws -> Data {
        let plaintext = try cipher.decryptWithAD(hash, ciphertext: ciphertext)
        mixHash(ciphertext)
        return plaintext
    }

    func split() throws -> (NoiseCipherState, NoiseCipherState) {
        let outputs = NoiseXX.hkdf(
            chainingKey: chainingKey, inputKeyMaterial: Data(), outputs: 2)
        chainingKey = Data(repeating: 0, count: 32)
        hash = Data(repeating: 0, count: 32)
        let first = NoiseCipherState()
        try first.initializeKey(outputs[0])
        let second = NoiseCipherState()
        try second.initializeKey(outputs[1])
        return (first, second)
    }

    var handshakeHash: Data { hash }
}

/// Noise XX initiator (the gadget). Message flow:
/// `-> e`, `<- e, ee, s, es`, `-> s, se`, then `split()` yields
/// (send, receive) cipher states.
final class NoiseXXInitiator {
    private enum Phase {
        case created, initialized, message1Sent, message2Read, message3Sent, split, dead
    }

    private let symmetric = NoiseSymmetricState()
    private var ephemeral: Curve25519.KeyAgreement.PrivateKey?
    private var staticKey: Curve25519.KeyAgreement.PrivateKey?
    private var remoteEphemeral: Data?
    private(set) var remoteStaticPublicKey: Data?
    private var phase: Phase = .created

    func initialize() throws {
        try require(.created, "initialize")
        symmetric.initialize()
        phase = .initialized
    }

    func writeMessage1() throws -> Data {
        try require(.initialized, "write_message1")
        do {
            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            self.ephemeral = ephemeral
            let publicKey = ephemeral.publicKey.rawRepresentation
            symmetric.mixHash(publicKey)
            _ = try symmetric.encryptAndHash(Data())
            phase = .message1Sent
            return publicKey
        } catch {
            phase = .dead
            throw error
        }
    }

    @discardableResult
    func readMessage2(_ message: Data) throws -> Data {
        try require(.message1Sent, "read_message2")
        guard message.count >= NoiseXX.minMessage2Length else {
            phase = .dead
            throw TransportError.invalidResponse(
                "NoiseXX: message 2 too short (\(message.count) < \(NoiseXX.minMessage2Length))")
        }
        do {
            guard let ephemeral else {
                throw TransportError.invalidResponse("NoiseXX: missing initiator ephemeral key")
            }
            var offset = message.startIndex
            let remoteEphemeral = Data(message[offset..<offset + NoiseXX.dhKeyLength])
            self.remoteEphemeral = remoteEphemeral
            symmetric.mixHash(remoteEphemeral)
            offset += NoiseXX.dhKeyLength

            try symmetric.mixKey(NoiseXX.dh(privateKey: ephemeral, publicKeyBytes: remoteEphemeral))

            let encryptedStaticLength = NoiseXX.dhKeyLength + NoiseXX.aeadTagLength
            let remoteStatic = try symmetric.decryptAndHash(
                Data(message[offset..<offset + encryptedStaticLength]))
            remoteStaticPublicKey = remoteStatic
            offset += encryptedStaticLength

            try symmetric.mixKey(NoiseXX.dh(privateKey: ephemeral, publicKeyBytes: remoteStatic))

            let payload = try symmetric.decryptAndHash(Data(message[offset..<message.endIndex]))
            phase = .message2Read
            return payload
        } catch {
            phase = .dead
            throw error
        }
    }

    func writeMessage3() throws -> Data {
        try require(.message2Read, "write_message3")
        do {
            let staticKey = Curve25519.KeyAgreement.PrivateKey()
            self.staticKey = staticKey
            let encryptedStatic = try symmetric.encryptAndHash(staticKey.publicKey.rawRepresentation)
            guard let remoteEphemeral else {
                throw TransportError.invalidResponse("NoiseXX: missing responder ephemeral key")
            }
            try symmetric.mixKey(NoiseXX.dh(privateKey: staticKey, publicKeyBytes: remoteEphemeral))
            let encryptedPayload = try symmetric.encryptAndHash(Data())
            phase = .message3Sent
            return encryptedStatic + encryptedPayload
        } catch {
            phase = .dead
            throw error
        }
    }

    func split() throws -> (send: NoiseCipherState, receive: NoiseCipherState) {
        try require(.message3Sent, "split")
        phase = .split
        let result = try symmetric.split()
        ephemeral = nil
        staticKey = nil
        remoteEphemeral = nil
        remoteStaticPublicKey = nil
        return (send: result.0, receive: result.1)
    }

    func destroy() {
        ephemeral = nil
        staticKey = nil
        remoteEphemeral = nil
        remoteStaticPublicKey = nil
        phase = .dead
    }

    var handshakeHash: Data { symmetric.handshakeHash }

    private func require(_ expected: Phase, _ method: String) throws {
        if phase == .dead {
            throw TransportError.invalidResponse("NoiseXX: \(method) called on dead handshake")
        }
        guard phase == expected else {
            throw TransportError.invalidResponse("NoiseXX: \(method) called in wrong phase")
        }
    }
}

/// Noise XX responder, for loopback self-tests only (the reference
/// keeps one for protocol verification too). The VM is the real
/// responder in production.
final class NoiseXXResponder {
    private enum Phase {
        case created, initialized, message2Written, message3Read, split, dead
    }

    private let symmetric = NoiseSymmetricState()
    private let payload: Data
    private var ephemeral: Curve25519.KeyAgreement.PrivateKey?
    private var staticKey: Curve25519.KeyAgreement.PrivateKey?
    private var remoteEphemeral: Data?
    private var phase: Phase = .created

    init(payload: Data = Data()) {
        self.payload = payload
    }

    func initialize() throws {
        guard phase == .created else {
            throw TransportError.invalidResponse("NoiseXX: initialize called in wrong phase")
        }
        symmetric.initialize()
        phase = .initialized
    }

    func readMessage1AndWriteMessage2(_ message1: Data) throws -> Data {
        guard phase == .initialized else {
            throw TransportError.invalidResponse("NoiseXX: read_message1 called in wrong phase")
        }
        guard message1.count >= NoiseXX.dhKeyLength else {
            phase = .dead
            throw TransportError.invalidResponse("NoiseXX: message 1 too short")
        }
        do {
            let remoteEphemeral = Data(message1.prefix(NoiseXX.dhKeyLength))
            self.remoteEphemeral = remoteEphemeral
            symmetric.mixHash(remoteEphemeral)
            _ = try symmetric.decryptAndHash(Data(message1.dropFirst(NoiseXX.dhKeyLength)))

            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            self.ephemeral = ephemeral
            symmetric.mixHash(ephemeral.publicKey.rawRepresentation)
            try symmetric.mixKey(NoiseXX.dh(
                privateKey: ephemeral, publicKeyBytes: remoteEphemeral))

            let staticKey = Curve25519.KeyAgreement.PrivateKey()
            self.staticKey = staticKey
            let encryptedStatic = try symmetric.encryptAndHash(
                staticKey.publicKey.rawRepresentation)
            try symmetric.mixKey(NoiseXX.dh(
                privateKey: staticKey, publicKeyBytes: remoteEphemeral))
            let encryptedPayload = try symmetric.encryptAndHash(payload)
            phase = .message2Written
            return ephemeral.publicKey.rawRepresentation + encryptedStatic + encryptedPayload
        } catch {
            phase = .dead
            throw error
        }
    }

    func readMessage3(_ message3: Data) throws {
        guard phase == .message2Written else {
            throw TransportError.invalidResponse("NoiseXX: read_message3 called in wrong phase")
        }
        guard message3.count >= NoiseXX.minMessage3Length else {
            phase = .dead
            throw TransportError.invalidResponse("NoiseXX: message 3 too short")
        }
        do {
            let encryptedStaticLength = NoiseXX.dhKeyLength + NoiseXX.aeadTagLength
            let remoteStatic = try symmetric.decryptAndHash(
                Data(message3.prefix(encryptedStaticLength)))
            guard let ephemeral else {
                throw TransportError.invalidResponse("NoiseXX: missing responder ephemeral key")
            }
            try symmetric.mixKey(NoiseXX.dh(
                privateKey: ephemeral, publicKeyBytes: remoteStatic))
            _ = try symmetric.decryptAndHash(Data(message3.dropFirst(encryptedStaticLength)))
            phase = .message3Read
        } catch {
            phase = .dead
            throw error
        }
    }

    /// Returns (send, receive) from the responder's point of view,
    /// i.e. swapped relative to the initiator's split.
    func split() throws -> (send: NoiseCipherState, receive: NoiseCipherState) {
        guard phase == .message3Read else {
            throw TransportError.invalidResponse("NoiseXX: split called in wrong phase")
        }
        phase = .split
        let (first, second) = try symmetric.split()
        ephemeral = nil
        staticKey = nil
        remoteEphemeral = nil
        return (send: second, receive: first)
    }

    var handshakeHash: Data { symmetric.handshakeHash }
}
