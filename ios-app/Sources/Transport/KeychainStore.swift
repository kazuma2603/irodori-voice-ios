import Foundation
import Security

/// Device identity, mirroring `identity.py`.
///
/// A random, locally administered MAC-shaped value generated once and kept
/// across unpairing. It is not read from a network interface (iOS would not
/// expose one anyway) and never exposes a real hardware address. The node
/// id and the BLE name end in the same six hex digits.
struct DeviceIdentity: Equatable, Sendable {
    let mac: String
    /// Node id stored with the current pairing, if any. A stored id is
    /// never renamed; tokens were issued for it.
    var pairedNodeID: String?

    var suffix: String {
        String(mac.replacingOccurrences(of: ":", with: "").suffix(6))
    }

    /// The id a new pairing offers and stores: `gadget-xxxxxx` (lowercase).
    var setupNodeID: String { "gadget-" + suffix }

    /// The id Muse knows this device by: the pairing's, else a new pairing's.
    var nodeID: String { pairedNodeID ?? setupNodeID }

    /// `hatch-link:<mac>` — a server-facing literal, do not rename.
    var deviceID: String { "hatch-link:" + mac }

    /// `MuseGadgetXXXXXX` (no separator, as the Linux client advertises;
    /// the apps also take `MuseGadget-XXXXXX` and read the node id from
    /// `get_device_info`, never from the name).
    var bleName: String { "MuseGadget" + suffix.uppercased() }

    static func generateMAC(randomBytes: (Int) -> Data = secureRandomBytes) -> String {
        var octets = [UInt8](randomBytes(6))
        octets[0] = (octets[0] & 0xFC) | 0x02 // unicast, locally administered
        return octets.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    static func isValidMAC(_ mac: String) -> Bool {
        let parts = mac.split(separator: ":")
        return parts.count == 6 && parts.allSatisfy {
            $0.count == 2 && $0.allSatisfy { $0.isHexDigit && !$0.isUppercase }
        }
    }
}

func secureRandomBytes(_ count: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
    precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
    return Data(bytes)
}

/// What a completed pairing stores. Field names follow the record
/// `pair.py:_verify_and_save` writes (plus the SDK token, which Linux
/// keeps in a separate state file; here it is a separate Keychain item).
struct PairingRecord: Codable, Equatable, Sendable {
    var accessToken: String
    var refreshToken: String
    var tokenType: String = "device"
    var username: String = ""
    var apiURL: String = ""
    var apiURLv2: String = ""
    var noiseHost: String = ""
    var accessTokenSavedAt: Int = 0
    var nodeID: String
    var preferredVMID: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case tokenType = "token_type"
        case username
        case apiURL = "api_url"
        case apiURLv2 = "api_url_v2"
        case noiseHost = "noise_host"
        case accessTokenSavedAt = "access_token_saved_at"
        case nodeID = "node_id"
        case preferredVMID = "preferred_vm_id"
    }
}

/// Keychain persistence for identity, pairing, and the SDK token.
///
/// Items are generic passwords, `ThisDeviceOnly` (never synced or backed
/// up to another device), accessible after first unlock so a background
/// reconnect after the phone has been unlocked once can read them.
/// Nothing here logs values.
final class KeychainStore: @unchecked Sendable {
    static let shared = KeychainStore()

    private let service = "irodori.muse-transport"
    private let lock = NSLock()

    private enum Account: String {
        case identityMAC = "identity.mac"
        case pairing = "pairing.json"
        case sdkToken = "sdk-token"
    }

    // MARK: Identity

    /// Load the identity, creating and persisting it on first use, with the
    /// node id of the current pairing attached (as `load_or_create` does).
    func loadOrCreateIdentity() throws -> DeviceIdentity {
        lock.lock()
        defer { lock.unlock() }
        let mac: String
        if let stored = try readString(.identityMAC), DeviceIdentity.isValidMAC(stored) {
            mac = stored
        } else {
            mac = DeviceIdentity.generateMAC()
            try writeString(mac, .identityMAC)
        }
        var identity = DeviceIdentity(mac: mac)
        identity.pairedNodeID = try loadPairingLocked()?.nodeID
        return identity
    }

    // MARK: Pairing

    func loadPairing() throws -> PairingRecord? {
        lock.lock()
        defer { lock.unlock() }
        return try loadPairingLocked()
    }

    private func loadPairingLocked() throws -> PairingRecord? {
        guard let data = try readData(.pairing) else { return nil }
        return try JSONDecoder().decode(PairingRecord.self, from: data)
    }

    /// Save a pairing record. Callers replacing an existing pairing must
    /// have verified the new credentials first (see PairingSetupController);
    /// this write itself is a single Keychain update.
    func savePairing(_ record: PairingRecord) throws {
        lock.lock()
        defer { lock.unlock() }
        try writeData(try JSONEncoder().encode(record), .pairing)
    }

    /// Remove the pairing (unpair / revoked token). The identity survives,
    /// as on Linux. The SDK token is kept: it identifies the gadget build,
    /// not the owner. (Linux `KEEP_FILES` behaves the same way.)
    func deletePairing() throws {
        lock.lock()
        defer { lock.unlock() }
        try delete(.pairing)
    }

    // MARK: SDK token

    func loadSDKToken() throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return try readString(.sdkToken)
    }

    func saveSDKToken(_ token: String?) throws {
        lock.lock()
        defer { lock.unlock() }
        if let token, !token.isEmpty {
            try writeString(token, .sdkToken)
        } else {
            try delete(.sdkToken)
        }
    }

    // MARK: Raw Keychain

    private func baseQuery(_ account: Account) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.rawValue,
        ]
    }

    private func readData(_ account: Account) throws -> Data? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess: return item as? Data
        case errSecItemNotFound: return nil
        default: throw TransportError.keychain(status)
        }
    }

    private func readString(_ account: Account) throws -> String? {
        guard let data = try readData(account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func writeData(_ data: Data, _ account: Account) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(baseQuery(account) as CFDictionary,
                                         attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw TransportError.keychain(updateStatus)
        }
        var addQuery = baseQuery(account)
        for (key, value) in attributes { addQuery[key] = value }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw TransportError.keychain(addStatus)
        }
    }

    private func writeString(_ value: String, _ account: Account) throws {
        try writeData(Data(value.utf8), account)
    }

    private func delete(_ account: Account) throws {
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw TransportError.keychain(status)
        }
    }
}
