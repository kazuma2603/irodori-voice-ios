import Foundation

/// Minimal dynamic JSON value used across the transport layer.
///
/// The Muse wire protocols are JSON dictionaries whose exact shapes are only
/// partly documented in the SDK sources available to this port, so the
/// transport keeps them dynamic instead of pretending to have a schema.
/// Numbers are `Double`; identifiers and counters on these protocols are
/// strings, and the only numbers we originate are small integers
/// (protocol version, timeouts), which round-trip exactly.
enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    var objectValue: [String: JSONValue]? {
        if case .object(let dict) = self { return dict }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let items) = self { return items }
        return nil
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    /// Convenience accessor for object fields; `.null` when absent.
    subscript(key: String) -> JSONValue {
        objectValue?[key] ?? .null
    }

    func string(_ key: String) -> String? { self[key].stringValue }
    func bool(_ key: String) -> Bool? { self[key].boolValue }

    /// First non-empty string among `keys`, mirroring the Python client's
    /// `payload.get(a) or payload.get(b)` chains.
    func firstString(_ keys: [String]) -> String? {
        for key in keys {
            if let value = string(key), !value.isEmpty { return value }
        }
        return nil
    }

    static func parse(_ data: Data) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: data)
    }

    func serializedData() throws -> Data {
        try JSONEncoder().encode(self)
    }

    /// Compact JSON text with sorted keys. Key order is not significant to
    /// any peer we know of; sorting keeps logs and tests deterministic.
    /// NOTE: the pairing client-finished plaintext is *not* produced through
    /// here when byte-exactness matters (see PairingV5).
    func serializedString() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}

extension JSONValue: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value):
            // Emit integral doubles as integers so `version: 5` stays `5`.
            if value == value.rounded(), abs(value) < 9_007_199_254_740_992 {
                try container.encode(Int64(value))
            } else {
                try container.encode(value)
            }
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

/// Errors surfaced by the Swift transport. Messages never include tokens,
/// pairing secrets, or message bodies.
enum TransportError: Error, LocalizedError {
    case notPaired
    case alreadyPaired
    case pairingFailed(String)
    case pairingTimedOut
    case bluetoothUnavailable(String)
    case invalidHello
    case decryptFailed
    case sessionExpired
    case notConnected
    case connectionClosed(String)
    case httpStatus(Int, String)
    case invalidResponse(String)
    case requestRejected(Int?)
    case emptyReply
    case turnTimedOut
    case voiceNoteTooLarge
    case keychain(OSStatus)
    case unimplemented(String)

    var errorDescription: String? {
        switch self {
        case .notPaired: return "not paired yet"
        case .alreadyPaired: return "already paired"
        case .pairingFailed(let status): return "pairing failed: \(status)"
        case .pairingTimedOut: return "pairing window closed without pairing"
        case .bluetoothUnavailable(let why): return "Bluetooth unavailable: \(why)"
        case .invalidHello: return "error_pairing_invalid_hello"
        case .decryptFailed: return "error_pairing_decrypt"
        case .sessionExpired: return "pairing session expired"
        case .notConnected: return "Muse session is not connected"
        case .connectionClosed(let why): return "connection closed: \(why)"
        case .httpStatus(let status, let path): return "Muse request \(path) failed: HTTP \(status)"
        case .invalidResponse(let why): return "invalid response: \(why)"
        case .requestRejected(let status): return "Muse rejected conversation request: HTTP \(status.map(String.init) ?? "?")"
        case .emptyReply: return "Muse finished without reply text"
        case .turnTimedOut: return "timed out waiting for Muse's reply"
        case .voiceNoteTooLarge: return "voice note must contain at most 2 MiB of WAV audio"
        case .keychain(let status): return "Keychain error \(status)"
        case .unimplemented(let what): return "not implemented: \(what)"
        }
    }
}

/// Unpadded base64url, as used by pairing v5 (`pairing.py:b64url_*`).
enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Mirrors the firmware/Python rejection rules: non-empty, bounded,
    /// `[A-Za-z0-9_-]+`, and length % 4 != 1.
    static func decode(_ text: String, maxChars: Int = 4096) throws -> Data {
        guard !text.isEmpty, text.count <= maxChars, text.count % 4 != 1,
              text.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
              text.unicodeScalars.allSatisfy({ $0.isASCII })
        else { throw TransportError.invalidResponse("invalid base64url") }
        var base64 = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64.append("=") }
        guard let data = Data(base64Encoded: base64) else {
            throw TransportError.invalidResponse("invalid base64url")
        }
        return data
    }
}

extension Data {
    /// Lowercase hex, for identity suffixes and test-vector comparisons.
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    init?(hexString: String) {
        let scalars = Array(hexString.unicodeScalars)
        guard scalars.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(scalars.count / 2)
        var index = 0
        while index < scalars.count {
            guard let high = Character(scalars[index]).hexDigitValue,
                  let low = Character(scalars[index + 1]).hexDigitValue
            else { return nil }
            bytes.append(UInt8(high * 16 + low))
            index += 2
        }
        self = Data(bytes)
    }
}
