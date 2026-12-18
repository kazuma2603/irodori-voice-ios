import CryptoKit
import Foundation

/// Device side of Muse Gadget BLE pairing, protocol version 5
/// (`pairing.py`). Community mode only: `pairing_auth` is `"none"` (no
/// manufacturer proof) and the policy is `confirm_app`, so a valid
/// client-finished record confirms the session without a physical button.
///
/// Community pairing protects setup secrets from passive observers. It
/// does not authenticate the ECDH peer, so it cannot stop an active
/// man-in-the-middle. (Same caveat as the reference implementation.)
///
/// CryptoKit covers everything needed here: P-256 key agreement,
/// SHA-256/HMAC (HKDF is assembled by hand to match the reference key
/// schedule exactly), and AES-256-GCM with caller-supplied nonce/AAD.
enum PairingV5 {
    static let version = 5
    static let model = "hatch_link"
    static let suite = "p256-hkdf-sha256-aes-gcm-v1"
    static let policyApp = "confirm_app"
    static let authCommunity = "none"

    static let recordLabel = "hatch-link ble setup v1"
    static let sessionIDLabel = Data("hatch-link session id v1".utf8)

    static let clientFinishedTimeout: TimeInterval = 60
    static let confirmedTimeout: TimeInterval = 120
    static let provisioningTimeout: TimeInterval = 120

    static let errorInvalidHello = "error_pairing_invalid_hello"
    static let errorDecrypt = "error_pairing_decrypt"

    static let p256PointBytes = 65
    static let nonceBytes = 16
    static let sessionIDBytes = 16
    static let tagBytes = 16
    static let maxCiphertextB64Chars = 16384

    static let directionToDevice = 0
    static let directionFromDevice = 1

    /// Canonical v5 transcript; SHA-256 of it is the `transcript_hash`.
    /// Community/`confirm_app` only — the official/button variants exist
    /// in the test vectors but this client never offers them.
    static func buildTranscript(
        deviceID: String, nodeID: String, mac: String, firmwareVersion: String,
        mobilePub: String, devicePub: String, mobileNonce: String, deviceNonce: String
    ) throws -> String {
        let fields = [deviceID, nodeID, mac, firmwareVersion,
                      mobilePub, devicePub, mobileNonce, deviceNonce]
        guard fields.allSatisfy({ !$0.isEmpty }) else {
            throw TransportError.invalidHello
        }
        return [
            "hatch-link-pairing-v\(version)",
            "version=\(version)",
            "initiator_role=mobile",
            "responder_role=link",
            "device_id=\(deviceID)",
            "node_id=\(nodeID)",
            "mac=\(mac)",
            "model=\(model)",
            "firmware_version=\(firmwareVersion)",
            "selected_cipher_suite=\(suite)",
            "pairing_auth=\(authCommunity)",
            "pairing_auth_epoch=0",
            "pairing_policy=\(policyApp)",
            "confirm_timeout_seconds=0",
            "mobile_pub=\(mobilePub)",
            "device_pub=\(devicePub)",
            "mobile_nonce=\(mobileNonce)",
            "device_nonce=\(deviceNonce)",
        ].joined(separator: "\n")
    }

    struct SessionKeys {
        /// Decrypts records the device receives (`mobile->device`).
        let receiveKey: SymmetricKey
        /// Encrypts records the device sends (`device->mobile`).
        let sendKey: SymmetricKey
        let sessionID: Data
    }

    /// HKDF-SHA256 key schedule from `derive_session_keys`:
    /// salt = SHA256(mobile_nonce ‖ device_nonce ‖ transcript_hash),
    /// session_secret = HKDF(ecdh, salt, info=record label, 32),
    /// directional keys via HKDF-Expand with fixed info strings,
    /// session_id = SHA256(session-id label ‖ transcript_hash ‖ ecdh)[0..<16].
    static func deriveSessionKeys(
        ecdhSecret: Data, mobileNonce: Data, deviceNonce: Data, transcriptHash: Data
    ) -> SessionKeys {
        var saltInput = Data()
        saltInput.append(mobileNonce)
        saltInput.append(deviceNonce)
        saltInput.append(transcriptHash)
        let salt = Data(SHA256.hash(data: saltInput))
        let sessionSecret = hkdf(
            inputKeyMaterial: ecdhSecret, salt: salt,
            info: Data(recordLabel.utf8), outputByteCount: 32)
        let mobileTX = hkdfExpand(
            pseudoRandomKey: sessionSecret, info: Data("mobile->device".utf8), outputByteCount: 32)
        let mobileRX = hkdfExpand(
            pseudoRandomKey: sessionSecret, info: Data("device->mobile".utf8), outputByteCount: 32)
        var sessionIDInput = Data()
        sessionIDInput.append(sessionIDLabel)
        sessionIDInput.append(transcriptHash)
        sessionIDInput.append(ecdhSecret)
        let sessionID = Data(SHA256.hash(data: sessionIDInput)).prefix(sessionIDBytes)
        return SessionKeys(
            receiveKey: SymmetricKey(data: mobileTX),
            sendKey: SymmetricKey(data: mobileRX),
            sessionID: Data(sessionID))
    }

    /// RFC 5869 HKDF with SHA-256, assembled from HMAC so the exact
    /// extract/expand steps are visible and match the reference.
    static func hkdf(inputKeyMaterial: Data, salt: Data, info: Data, outputByteCount: Int) -> Data {
        let prk = hmacSHA256(key: salt, data: inputKeyMaterial)
        return hkdfExpand(pseudoRandomKey: prk, info: info, outputByteCount: outputByteCount)
    }

    static func hkdfExpand(pseudoRandomKey: Data, info: Data, outputByteCount: Int) -> Data {
        var output = Data()
        var previous = Data()
        var counter: UInt8 = 1
        while output.count < outputByteCount {
            var input = previous
            input.append(info)
            input.append(counter)
            previous = hmacSHA256(key: pseudoRandomKey, data: input)
            output.append(previous)
            counter += 1
        }
        return output.prefix(outputByteCount)
    }

    static func hmacSHA256(key: Data, data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    /// Record nonce: direction byte, three zero bytes, counter as u64 BE.
    static func recordNonce(direction: Int, counter: UInt64) -> Data {
        var nonce = Data([UInt8(direction), 0, 0, 0])
        var bigEndian = counter.bigEndian
        withUnsafeBytes(of: &bigEndian) { nonce.append(contentsOf: $0) }
        return nonce
    }

    static func recordAAD(sessionIDBase64URL: String, direction: Int, counter: UInt64) -> Data {
        let arrow = direction == directionToDevice ? "m2d" : "d2m"
        return Data("\(recordLabel)|\(sessionIDBase64URL)|\(arrow)|\(counter)".utf8)
    }

    /// Decimal counter parsing with the reference's strictness
    /// (`parse_counter`): digits only, must fit in u64.
    static func parseCounter(_ text: String?) throws -> UInt64 {
        guard let text, !text.isEmpty,
              text.allSatisfy({ $0.isNumber && $0.isASCII }),
              let value = UInt64(text)
        else { throw TransportError.decryptFailed }
        return value
    }
}

enum PairingState: String {
    case idle
    case waitClientFinished = "wait_client_finished"
    case ready
    case provisioning
}

/// One device's pairing state; safe to call from several threads.
/// Port of `PairingSession`, including generation tokens: deferred work
/// (provisioning) holds the generation and checks `isCurrent` before
/// acting, so work from an abandoned attempt can't act on a newer one.
final class PairingSession: @unchecked Sendable {
    private let nodeID: String
    private let deviceID: String
    private let mac: String
    private let firmwareVersion: String
    private let sdkToken: String?
    private let clock: () -> TimeInterval
    private let randomBytes: (Int) -> Data

    private let lock = NSLock()
    private var generation = 0
    private var stateValue: PairingState = .idle
    private var deadline: TimeInterval = 0
    private var receiveKey: SymmetricKey?
    private var sendKey: SymmetricKey?
    private var sessionIDBase64URL = ""
    private var receiveCounter: UInt64 = 0
    private var sendCounter: UInt64 = 0

    init(nodeID: String, deviceID: String, mac: String, firmwareVersion: String,
         sdkToken: String?,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         randomBytes: @escaping (Int) -> Data = secureRandomBytes) {
        self.nodeID = nodeID
        self.deviceID = deviceID
        self.mac = mac
        self.firmwareVersion = firmwareVersion.isEmpty ? "unknown" : firmwareVersion
        self.sdkToken = sdkToken
        self.clock = clock
        self.randomBytes = randomBytes
        generation = 1 // _reset_locked() in __init__ advances from 0
    }

    /// Pairing fields for the `get_device_info` response.
    func deviceInfo() -> [String: JSONValue] {
        [
            "device_id": .string(deviceID),
            "mac": .string(mac),
            "model": .string(PairingV5.model),
            "pairing_protocol": .number(Double(PairingV5.version)),
            "pairing_auth": .string(PairingV5.authCommunity),
            "pairing_auth_epoch": .number(0),
            "pairing_policy": .string(PairingV5.policyApp),
        ]
    }

    var state: PairingState {
        lock.lock()
        defer { lock.unlock() }
        _ = expireLocked()
        return stateValue
    }

    var confirmed: Bool {
        let current = state
        return current == .ready || current == .provisioning
    }

    func isCurrent(_ generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation != 0 && generation == self.generation
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        resetLocked()
    }

    /// Start a session from `pairing_client_hello`; returns `pairing_ready`.
    func handleHello(_ message: JSONValue) throws -> JSONValue {
        guard message["version"].numberValue == Double(PairingV5.version),
              message.string("pairing_auth") == PairingV5.authCommunity,
              message.string("pairing_policy") == PairingV5.policyApp
        else { throw TransportError.pairingFailed(PairingV5.errorInvalidHello) }

        lock.lock()
        defer { lock.unlock() }
        resetLocked()
        do {
            guard let mobilePubText = message.string("mobile_pub"),
                  let mobileNonceText = message.string("mobile_nonce")
            else { throw TransportError.invalidHello }
            let mobilePub = try Base64URL.decode(mobilePubText)
            let mobileNonce = try Base64URL.decode(mobileNonceText)
            guard mobilePub.count == PairingV5.p256PointBytes,
                  mobilePub[mobilePub.startIndex] == 0x04,
                  mobileNonce.count == PairingV5.nonceBytes
            else { throw TransportError.invalidHello }
            let peer = try P256.KeyAgreement.PublicKey(x963Representation: mobilePub)

            let deviceKey = P256.KeyAgreement.PrivateKey()
            let devicePub = deviceKey.publicKey.x963Representation
            let deviceNonce = randomBytes(PairingV5.nonceBytes)
            let transcript = try PairingV5.buildTranscript(
                deviceID: deviceID, nodeID: nodeID, mac: mac,
                firmwareVersion: firmwareVersion,
                mobilePub: Base64URL.encode(mobilePub),
                devicePub: Base64URL.encode(devicePub),
                mobileNonce: Base64URL.encode(mobileNonce),
                deviceNonce: Base64URL.encode(deviceNonce))
            let transcriptHash = Data(SHA256.hash(data: Data(transcript.utf8)))
            let shared = try deviceKey.sharedSecretFromKeyAgreement(with: peer)
            let ecdhSecret = shared.withUnsafeBytes { Data($0) }
            let keys = PairingV5.deriveSessionKeys(
                ecdhSecret: ecdhSecret, mobileNonce: mobileNonce,
                deviceNonce: deviceNonce, transcriptHash: transcriptHash)

            receiveKey = keys.receiveKey
            sendKey = keys.sendKey
            sessionIDBase64URL = Base64URL.encode(keys.sessionID)
            receiveCounter = 0
            sendCounter = 0
            stateValue = .waitClientFinished
            deadline = clock() + PairingV5.clientFinishedTimeout
            return .object([
                "type": .string("pairing_ready"),
                "version": .number(Double(PairingV5.version)),
                "device_id": .string(deviceID),
                "node_id": .string(nodeID),
                "mac": .string(mac),
                "model": .string(PairingV5.model),
                "firmware_version": .string(firmwareVersion),
                "pairing_auth": .string(PairingV5.authCommunity),
                "pairing_auth_epoch": .number(0),
                "pairing_policy": .string(PairingV5.policyApp),
                "device_pub": .string(Base64URL.encode(devicePub)),
                "device_nonce": .string(Base64URL.encode(deviceNonce)),
                "transcript_hash": .string(Base64URL.encode(transcriptHash)),
                "session_id": .string(sessionIDBase64URL),
            ])
        } catch {
            resetLocked()
            throw TransportError.pairingFailed(PairingV5.errorInvalidHello)
        }
    }

    /// Open one mobile-to-device `pairing_encrypted` record. Any failure
    /// (wrong session, skipped or replayed counter, bad tag, expiry)
    /// clears the session, as the firmware does.
    func decrypt(_ envelope: JSONValue) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        if expireLocked() || stateValue == .idle {
            resetLocked()
            throw TransportError.pairingFailed(PairingV5.errorDecrypt)
        }
        do {
            guard envelope.string("session_id") == sessionIDBase64URL,
                  let receiveKey
            else { throw TransportError.decryptFailed }
            let counter = try PairingV5.parseCounter(envelope.string("counter"))
            guard counter == receiveCounter else { throw TransportError.decryptFailed }
            guard let ciphertextText = envelope.string("ciphertext"),
                  let tagText = envelope.string("tag")
            else { throw TransportError.decryptFailed }
            let ciphertext = try Base64URL.decode(
                ciphertextText, maxChars: PairingV5.maxCiphertextB64Chars)
            let tag = try Base64URL.decode(tagText)
            guard tag.count == PairingV5.tagBytes else { throw TransportError.decryptFailed }
            let nonce = try AES.GCM.Nonce(data: PairingV5.recordNonce(
                direction: PairingV5.directionToDevice, counter: counter))
            let sealed = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            let plaintext = try AES.GCM.open(
                sealed, using: receiveKey,
                authenticating: PairingV5.recordAAD(
                    sessionIDBase64URL: sessionIDBase64URL,
                    direction: PairingV5.directionToDevice, counter: counter))
            guard let text = String(data: plaintext, encoding: .utf8) else {
                throw TransportError.decryptFailed
            }
            receiveCounter += 1
            return text
        } catch {
            resetLocked()
            throw TransportError.pairingFailed(PairingV5.errorDecrypt)
        }
    }

    /// Confirm the session after the first decrypted record. `command`
    /// must be exactly `{"action": "pairing_client_finished"}` and must
    /// have been the first record. Returns the new generation, or 0
    /// (after clearing the session) if the record is invalid.
    func handleClientFinished(_ command: JSONValue) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let ok = command == .object(["action": .string("pairing_client_finished")])
            && !expireLocked()
            && stateValue == .waitClientFinished
            && receiveCounter == 1
        guard ok else {
            resetLocked()
            return 0
        }
        generation += 1
        stateValue = .ready
        deadline = clock() + PairingV5.confirmedTimeout
        return generation
    }

    /// Enter provisioning from a confirmed session; returns its generation.
    func markProvisioning() -> Int {
        lock.lock()
        defer { lock.unlock() }
        if !expireLocked(), stateValue == .ready {
            generation += 1
            stateValue = .provisioning
            deadline = clock() + PairingV5.provisioningTimeout
        }
        return stateValue == .provisioning ? generation : 0
    }

    func extendProvisioning(generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let valid = provisioningLocked(generation: generation)
        if valid { deadline = clock() + PairingV5.provisioningTimeout }
        return valid
    }

    /// Run `commit` under the pairing lock if the session is still valid.
    /// `commit` must only persist local state; no network or BLE calls.
    func commitProvisioning(generation: Int, commit: () -> Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return provisioningLocked(generation: generation) && commit()
    }

    /// Seal a device-to-mobile record. Returns `nil` when there is no
    /// active session, or when a nonzero `generation` no longer matches.
    func encryptJSON(_ plaintext: String, generation: Int = 0) -> JSONValue? {
        lock.lock()
        defer { lock.unlock() }
        if (generation != 0 && generation != self.generation)
            || expireLocked() || stateValue == .idle {
            return nil
        }
        guard let sendKey else { return nil }
        let counter = sendCounter
        do {
            let nonce = try AES.GCM.Nonce(data: PairingV5.recordNonce(
                direction: PairingV5.directionFromDevice, counter: counter))
            let sealed = try AES.GCM.seal(
                Data(plaintext.utf8), using: sendKey, nonce: nonce,
                authenticating: PairingV5.recordAAD(
                    sessionIDBase64URL: sessionIDBase64URL,
                    direction: PairingV5.directionFromDevice, counter: counter))
            sendCounter += 1
            return .object([
                "type": .string("pairing_encrypted"),
                "session_id": .string(sessionIDBase64URL),
                "counter": .string(String(counter)),
                "ciphertext": .string(Base64URL.encode(sealed.ciphertext)),
                "tag": .string(Base64URL.encode(sealed.tag)),
            ])
        } catch {
            return nil
        }
    }

    /// Encrypted `{"type":"status","status":...}` record. On
    /// `pairing_confirmed` the SDK token rides along when present (apps
    /// read only type and status, so older ones ignore the token).
    func encryptStatus(_ status: String, generation: Int = 0) -> JSONValue? {
        var message: [String: JSONValue] = [
            "type": .string("status"),
            "status": .string(status),
        ]
        if let sdkToken, !sdkToken.isEmpty, status == "pairing_confirmed" {
            message["sdk_token"] = .string(sdkToken)
        }
        guard let plaintext = try? JSONValue.object(message).serializedString() else {
            return nil
        }
        return encryptJSON(plaintext, generation: generation)
    }

    // MARK: Internals (lock held)

    private func provisioningLocked(generation: Int) -> Bool {
        generation != 0 && generation == self.generation
            && !expireLocked() && stateValue == .provisioning
    }

    private func resetLocked() {
        generation += 1
        clearLocked()
    }

    private func clearLocked() {
        stateValue = .idle
        deadline = 0
        receiveKey = nil
        sendKey = nil
        sessionIDBase64URL = ""
        receiveCounter = 0
        sendCounter = 0
    }

    /// Drop the keys on expiry but keep the generation, so the owner of
    /// the expired session can still recognise it and close the connection.
    private func expireLocked() -> Bool {
        if stateValue == .idle || clock() <= deadline { return false }
        clearLocked()
        return true
    }
}
