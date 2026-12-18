import Foundation

/// Protobuf wire helpers (`noise/_proto.py`), service envelopes
/// (`noise/envelope.py`), transport framing (`noise/framing.py`), and
/// the encrypted transport (`noise/transport.py`).
///
/// Field numbers (from the reference encoders):
/// - NoiseTransportFrame: 1 chunk_id (int64), 2 chunk_index (uint32),
///   3 total_chunks (uint32), 4 payload (bytes)
/// - ServiceRequest: 1 service (enum), 2 payload; ServiceResponse: 1 payload
/// - ServiceFrame: 1 stream_id (int64), 2 request, 3 response,
///   4 body_chunk, 5 reset
/// - ApplicationRequest: 1 verb, 2 path, 3 headers, 4 body, 5 end_body
/// - ApplicationResponse: 1 status (int32), 2 headers, 3 body, 4 end_body
/// - Header: 1 key, 2 value; BodyChunk: 1 data, 2 end_body;
///   Reset: 1 code (int32), 2 reason
enum Proto {
    static let wireVarint = 0
    static let wireFixed64 = 1
    static let wireDelimited = 2
    static let wireFixed32 = 5

    static func encodeVarint(_ value: UInt64) -> Data {
        var value = value
        var out = Data()
        while true {
            let byte = UInt8(value & 0x7F)
            value >>= 7
            if value != 0 {
                out.append(byte | 0x80)
            } else {
                out.append(byte)
                return out
            }
        }
    }

    static func encodeKey(field: Int, wireType: Int) -> Data {
        encodeVarint(UInt64(field << 3 | wireType))
    }

    static func varintField(_ field: Int, _ value: UInt64) -> Data {
        encodeKey(field: field, wireType: wireVarint) + encodeVarint(value)
    }

    static func int64Field(_ field: Int, _ value: Int64) -> Data {
        varintField(field, UInt64(bitPattern: value))
    }

    static func int32Field(_ field: Int, _ value: Int32) -> Data {
        // Sign-extended to 64 bits, as protobuf int32 encoding requires.
        varintField(field, UInt64(bitPattern: Int64(value)))
    }

    static func uint32Field(_ field: Int, _ value: UInt32) -> Data {
        varintField(field, UInt64(value))
    }

    static func boolField(_ field: Int, _ value: Bool) -> Data {
        varintField(field, value ? 1 : 0)
    }

    static func delimitedField(_ field: Int, _ payload: Data) -> Data {
        encodeKey(field: field, wireType: wireDelimited)
            + encodeVarint(UInt64(payload.count)) + payload
    }

    static func stringField(_ field: Int, _ value: String) -> Data {
        delimitedField(field, Data(value.utf8))
    }

    static func bytesField(_ field: Int, _ value: Data) -> Data {
        delimitedField(field, value)
    }
}

struct ProtoReader {
    let data: Data
    var offset: Int

    init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    var isAtEnd: Bool { offset >= data.endIndex }

    mutating func readVarint() throws -> UInt64 {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        for i in 0..<10 {
            guard offset < data.endIndex else {
                throw TransportError.invalidResponse("truncated varint")
            }
            let byte = data[offset]
            offset += 1
            if i == 9, (byte & 0xFE) != 0 {
                throw TransportError.invalidResponse("malformed varint")
            }
            value |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 { return value }
            shift += 7
        }
        throw TransportError.invalidResponse("malformed varint")
    }

    mutating func readKey() throws -> (field: Int, wireType: Int) {
        let key = try readVarint()
        let field = Int(key >> 3)
        let wireType = Int(key & 0x07)
        guard field != 0, field <= (1 << 29) - 1,
              !(19000...19999).contains(field)
        else { throw TransportError.invalidResponse("invalid field number") }
        guard [Proto.wireVarint, Proto.wireFixed64, Proto.wireDelimited, Proto.wireFixed32]
            .contains(wireType)
        else { throw TransportError.invalidResponse("invalid wire type") }
        return (field, wireType)
    }

    mutating func readDelimited() throws -> Data {
        let length = try readVarint()
        guard length <= UInt64(data.endIndex - offset) else {
            throw TransportError.invalidResponse("truncated delimited field")
        }
        let end = offset + Int(length)
        defer { offset = end }
        return Data(data[offset..<end])
    }

    mutating func readString() throws -> String {
        let raw = try readDelimited()
        guard let value = String(data: raw, encoding: .utf8) else {
            throw TransportError.invalidResponse("invalid utf-8 string")
        }
        return value
    }

    mutating func skipField(wireType: Int) throws {
        switch wireType {
        case Proto.wireVarint:
            _ = try readVarint()
        case Proto.wireFixed64:
            guard data.endIndex - offset >= 8 else {
                throw TransportError.invalidResponse("truncated fixed64 field")
            }
            offset += 8
        case Proto.wireDelimited:
            _ = try readDelimited()
        case Proto.wireFixed32:
            guard data.endIndex - offset >= 4 else {
                throw TransportError.invalidResponse("truncated fixed32 field")
            }
            offset += 4
        default:
            throw TransportError.invalidResponse("invalid wire type")
        }
    }

    /// Read a varint field, checking its wire type.
    mutating func readVarintField(wireType: Int, name: String) throws -> UInt64 {
        guard wireType == Proto.wireVarint else {
            throw TransportError.invalidResponse("\(name) wrong wire type")
        }
        return try readVarint()
    }

    mutating func readDelimitedField(wireType: Int, name: String) throws -> Data {
        guard wireType == Proto.wireDelimited else {
            throw TransportError.invalidResponse("\(name) wrong wire type")
        }
        return try readDelimited()
    }
}

// MARK: - Envelope types

enum NoiseService: Int, Sendable {
    case daemon = 0
    case sentinel = 1
    case vault = 2
    case authd = 3
    /// The VM's Gadget API, the surface meant for device credentials.
    case gadget = 6
}

enum NoiseResetCode: Int32, Sendable {
    case unspecified = 0
    case cancelled = 1
    case timeout = 2
    case protocolError = 3
    case refusedStream = 4
    case internalError = 5
    case serviceUnavailable = 6
}

struct NoiseHeader: Equatable, Sendable {
    var key: String
    var value: String
}

struct ApplicationRequest: Sendable {
    var verb: String = ""
    var path: String = ""
    var headers: [NoiseHeader] = []
    var body: Data = Data()
    var endBody: Bool = false
}

struct ApplicationResponse: Sendable {
    var status: Int = 0
    var headers: [NoiseHeader] = []
    var body: Data = Data()
    var endBody: Bool = false
}

struct NoiseBodyChunk: Sendable {
    var data: Data = Data()
    var endBody: Bool = false
}

struct NoiseReset: Sendable {
    var code: NoiseResetCode = .unspecified
    var reason: String = ""
}

enum ServiceFrameValue: Sendable {
    case request(ApplicationRequest)
    case response(ApplicationResponse)
    case bodyChunk(NoiseBodyChunk)
    case reset(NoiseReset)
}

struct ServiceFrame: Sendable {
    var streamID: Int64 = 0
    var value: ServiceFrameValue?
}

// MARK: - Envelope coding

enum NoiseEnvelope {
    static func encodeHeader(_ header: NoiseHeader) -> Data {
        var out = Data()
        if !header.key.isEmpty { out += Proto.stringField(1, header.key) }
        if !header.value.isEmpty { out += Proto.stringField(2, header.value) }
        return out
    }

    static func decodeHeader(_ data: Data) throws -> NoiseHeader {
        var reader = ProtoReader(data)
        var header = NoiseHeader(key: "", value: "")
        while !reader.isAtEnd {
            let (field, wireType) = try reader.readKey()
            switch field {
            case 1:
                let raw = try reader.readDelimitedField(wireType: wireType, name: "Header.key")
                guard let key = String(data: raw, encoding: .utf8) else {
                    throw TransportError.invalidResponse("invalid utf-8 string")
                }
                header.key = key
            case 2:
                let raw = try reader.readDelimitedField(wireType: wireType, name: "Header.value")
                guard let value = String(data: raw, encoding: .utf8) else {
                    throw TransportError.invalidResponse("invalid utf-8 string")
                }
                header.value = value
            default:
                try reader.skipField(wireType: wireType)
            }
        }
        return header
    }

    static func encodeApplicationRequest(_ request: ApplicationRequest) -> Data {
        var out = Data()
        if !request.verb.isEmpty { out += Proto.stringField(1, request.verb) }
        if !request.path.isEmpty { out += Proto.stringField(2, request.path) }
        for header in request.headers {
            out += Proto.delimitedField(3, encodeHeader(header))
        }
        if !request.body.isEmpty { out += Proto.bytesField(4, request.body) }
        if request.endBody { out += Proto.boolField(5, true) }
        return out
    }

    static func decodeApplicationResponse(_ data: Data) throws -> ApplicationResponse {
        var reader = ProtoReader(data)
        var response = ApplicationResponse()
        while !reader.isAtEnd {
            let (field, wireType) = try reader.readKey()
            switch field {
            case 1:
                let raw = try reader.readVarintField(
                    wireType: wireType, name: "ApplicationResponse.status")
                response.status = Int(Int32(truncatingIfNeeded: raw))
            case 2:
                let raw = try reader.readDelimitedField(
                    wireType: wireType, name: "ApplicationResponse.headers")
                response.headers.append(try decodeHeader(raw))
            case 3:
                response.body = try reader.readDelimitedField(
                    wireType: wireType, name: "ApplicationResponse.body")
            case 4:
                response.endBody = try reader.readVarintField(
                    wireType: wireType, name: "ApplicationResponse.end_body") != 0
            default:
                try reader.skipField(wireType: wireType)
            }
        }
        return response
    }

    static func encodeBodyChunk(_ chunk: NoiseBodyChunk) -> Data {
        var out = Data()
        if !chunk.data.isEmpty { out += Proto.bytesField(1, chunk.data) }
        if chunk.endBody { out += Proto.boolField(2, true) }
        return out
    }

    static func decodeBodyChunk(_ data: Data) throws -> NoiseBodyChunk {
        var reader = ProtoReader(data)
        var chunk = NoiseBodyChunk()
        while !reader.isAtEnd {
            let (field, wireType) = try reader.readKey()
            switch field {
            case 1:
                chunk.data = try reader.readDelimitedField(
                    wireType: wireType, name: "BodyChunk.data")
            case 2:
                chunk.endBody = try reader.readVarintField(
                    wireType: wireType, name: "BodyChunk.end_body") != 0
            default:
                try reader.skipField(wireType: wireType)
            }
        }
        return chunk
    }

    static func encodeReset(_ reset: NoiseReset) -> Data {
        var out = Data()
        if reset.code != .unspecified { out += Proto.int32Field(1, reset.code.rawValue) }
        if !reset.reason.isEmpty { out += Proto.stringField(2, reset.reason) }
        return out
    }

    static func decodeReset(_ data: Data) throws -> NoiseReset {
        var reader = ProtoReader(data)
        var reset = NoiseReset()
        while !reader.isAtEnd {
            let (field, wireType) = try reader.readKey()
            switch field {
            case 1:
                let raw = try reader.readVarintField(wireType: wireType, name: "Reset.code")
                guard let code = NoiseResetCode(rawValue: Int32(truncatingIfNeeded: raw)) else {
                    throw TransportError.invalidResponse("unknown reset code")
                }
                reset.code = code
            case 2:
                let raw = try reader.readDelimitedField(wireType: wireType, name: "Reset.reason")
                guard let reason = String(data: raw, encoding: .utf8) else {
                    throw TransportError.invalidResponse("invalid utf-8 string")
                }
                reset.reason = reason
            default:
                try reader.skipField(wireType: wireType)
            }
        }
        return reset
    }

    static func encodeServiceFrame(_ frame: ServiceFrame) -> Data {
        var out = Data()
        if frame.streamID != 0 { out += Proto.int64Field(1, frame.streamID) }
        switch frame.value {
        case .request(let request):
            out += Proto.delimitedField(2, encodeApplicationRequest(request))
        case .response:
            // This client never originates responses.
            break
        case .bodyChunk(let chunk):
            out += Proto.delimitedField(4, encodeBodyChunk(chunk))
        case .reset(let reset):
            out += Proto.delimitedField(5, encodeReset(reset))
        case nil:
            break
        }
        return out
    }

    static func decodeServiceFrame(_ data: Data) throws -> ServiceFrame {
        var reader = ProtoReader(data)
        var frame = ServiceFrame()
        while !reader.isAtEnd {
            let (field, wireType) = try reader.readKey()
            switch field {
            case 1:
                let raw = try reader.readVarintField(
                    wireType: wireType, name: "ServiceFrame.stream_id")
                frame.streamID = Int64(bitPattern: raw)
            case 2:
                // A request frame from the server is a protocol error at
                // the transport layer; keep the bytes undecoded here.
                _ = try reader.readDelimitedField(
                    wireType: wireType, name: "ServiceFrame.request")
                frame.value = .request(ApplicationRequest())
            case 3:
                let raw = try reader.readDelimitedField(
                    wireType: wireType, name: "ServiceFrame.response")
                frame.value = .response(try decodeApplicationResponse(raw))
            case 4:
                let raw = try reader.readDelimitedField(
                    wireType: wireType, name: "ServiceFrame.body_chunk")
                frame.value = .bodyChunk(try decodeBodyChunk(raw))
            case 5:
                let raw = try reader.readDelimitedField(
                    wireType: wireType, name: "ServiceFrame.reset")
                frame.value = .reset(try decodeReset(raw))
            default:
                try reader.skipField(wireType: wireType)
            }
        }
        return frame
    }

    static func encodeServiceRequest(service: NoiseService, payload: Data) -> Data {
        var out = Data()
        if service != .daemon {
            out += Proto.varintField(1, UInt64(service.rawValue))
        }
        if !payload.isEmpty { out += Proto.bytesField(2, payload) }
        return out
    }

    static func decodeServiceResponsePayload(_ data: Data) throws -> Data {
        var reader = ProtoReader(data)
        var payload = Data()
        while !reader.isAtEnd {
            let (field, wireType) = try reader.readKey()
            if field == 1 {
                payload = try reader.readDelimitedField(
                    wireType: wireType, name: "ServiceResponse.payload")
            } else {
                try reader.skipField(wireType: wireType)
            }
        }
        return payload
    }
}

// MARK: - Transport framing (chunking above the cipher)

enum NoiseFraming {
    static let maxChunkPayload = 65489
    static let maxPendingAssemblies = 16
    static let maxTotalChunks = 256
    static let maxAssemblyBytes = 16 * 1024 * 1024
    static let assemblyTTL: TimeInterval = 60

    struct Frame {
        var chunkID: Int64 = 0
        var chunkIndex: UInt32 = 0
        var totalChunks: UInt32 = 1
        var payload: Data = Data()
    }

    static func encodeFrame(_ frame: Frame) -> Data {
        var out = Data()
        if frame.chunkID != 0 { out += Proto.int64Field(1, frame.chunkID) }
        if frame.chunkIndex != 0 { out += Proto.uint32Field(2, frame.chunkIndex) }
        if frame.totalChunks != 0 { out += Proto.uint32Field(3, frame.totalChunks) }
        if !frame.payload.isEmpty { out += Proto.bytesField(4, frame.payload) }
        return out
    }

    static func decodeFrame(_ data: Data) throws -> Frame {
        var reader = ProtoReader(data)
        var frame = Frame()
        while !reader.isAtEnd {
            let (field, wireType) = try reader.readKey()
            switch field {
            case 1:
                let raw = try reader.readVarintField(
                    wireType: wireType, name: "NoiseTransportFrame.chunk_id")
                frame.chunkID = Int64(bitPattern: raw)
            case 2:
                let raw = try reader.readVarintField(
                    wireType: wireType, name: "NoiseTransportFrame.chunk_index")
                guard raw <= UInt64(UInt32.max) else {
                    throw TransportError.invalidResponse("uint32 value out of range")
                }
                frame.chunkIndex = UInt32(raw)
            case 3:
                let raw = try reader.readVarintField(
                    wireType: wireType, name: "NoiseTransportFrame.total_chunks")
                guard raw <= UInt64(UInt32.max) else {
                    throw TransportError.invalidResponse("uint32 value out of range")
                }
                frame.totalChunks = UInt32(raw)
            case 4:
                frame.payload = try reader.readDelimitedField(
                    wireType: wireType, name: "NoiseTransportFrame.payload")
            default:
                try reader.skipField(wireType: wireType)
            }
        }
        return frame
    }

    /// Split one service-request payload into transport frames of at
    /// most `maxChunkPayload` bytes, sharing a random chunk id.
    static func encodeFrames(_ data: Data, chunkID: Int64? = nil) throws -> [Data] {
        let selectedID = chunkID ?? Int64(bitPattern: UInt64.random(in: UInt64.min...UInt64.max))
        let totalChunks = max(1, (data.count + maxChunkPayload - 1) / maxChunkPayload)
        guard totalChunks <= maxTotalChunks else {
            throw TransportError.invalidResponse(
                "payload too large for noise framing (\(data.count) bytes)")
        }
        if data.isEmpty {
            return [encodeFrame(Frame(chunkID: selectedID, chunkIndex: 0, totalChunks: 1))]
        }
        return (0..<totalChunks).map { index in
            let start = data.startIndex + index * maxChunkPayload
            let end = min(start + maxChunkPayload, data.endIndex)
            return encodeFrame(Frame(
                chunkID: selectedID,
                chunkIndex: UInt32(index),
                totalChunks: UInt32(totalChunks),
                payload: Data(data[start..<end])))
        }
    }
}

/// Reassembles chunked transport frames. Any error poisons the decoder.
final class NoiseFrameDecoder: @unchecked Sendable {
    private struct Assembly {
        var chunks: [UInt32: Data] = [:]
        var total: UInt32
        var totalBytes = 0
        var createdAt: Date
    }

    private let lock = NSLock()
    private var pending: [Int64: Assembly] = [:]
    private var poisoned = false

    func decode(_ frameBytes: Data) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if poisoned {
            throw TransportError.invalidResponse("NoiseFrameDecoder: poisoned after prior failure")
        }
        do {
            let frame = try NoiseFraming.decodeFrame(frameBytes)
            guard frame.totalChunks >= 1,
                  frame.totalChunks <= UInt32(NoiseFraming.maxTotalChunks)
            else {
                throw TransportError.invalidResponse("invalid totalChunks: \(frame.totalChunks)")
            }
            guard frame.chunkIndex < frame.totalChunks else {
                throw TransportError.invalidResponse("chunkIndex out of range")
            }
            guard frame.payload.count <= NoiseFraming.maxChunkPayload else {
                throw TransportError.invalidResponse("payload too large for noise frame")
            }
            evictExpiredLocked()
            if pending[frame.chunkID] == nil {
                guard pending.count < NoiseFraming.maxPendingAssemblies else {
                    throw TransportError.invalidResponse("too many pending noise frame assemblies")
                }
                pending[frame.chunkID] = Assembly(total: frame.totalChunks, createdAt: Date())
            }
            var assembly = pending[frame.chunkID]!
            guard assembly.total == frame.totalChunks else {
                pending[frame.chunkID] = nil
                throw TransportError.invalidResponse("inconsistent totalChunks for chunkId")
            }
            guard assembly.chunks[frame.chunkIndex] == nil else {
                pending[frame.chunkID] = nil
                throw TransportError.invalidResponse("duplicate chunkIndex \(frame.chunkIndex)")
            }
            assembly.totalBytes += frame.payload.count
            guard assembly.totalBytes <= NoiseFraming.maxAssemblyBytes else {
                pending[frame.chunkID] = nil
                throw TransportError.invalidResponse("assembly exceeded byte budget")
            }
            assembly.chunks[frame.chunkIndex] = frame.payload
            if UInt32(assembly.chunks.count) < assembly.total {
                pending[frame.chunkID] = assembly
                return nil
            }
            pending[frame.chunkID] = nil
            if assembly.total == 1 { return assembly.chunks[0] }
            var joined = Data()
            for index in 0..<assembly.total {
                joined.append(assembly.chunks[index] ?? Data())
            }
            return joined
        } catch {
            poisoned = true
            throw error
        }
    }

    private func evictExpiredLocked() {
        let now = Date()
        pending = pending.filter {
            now.timeIntervalSince($0.value.createdAt) <= NoiseFraming.assemblyTTL
        }
    }
}

// MARK: - Encrypted transport

struct EncryptedFrames {
    let streamID: Int64
    let frames: [Data]
}

/// Encrypts application requests and decrypts response frames
/// (`NoiseTransport`). Stream ids increase from 1. Any failure kills
/// the transport; the session must be re-established.
final class NoiseTransport: @unchecked Sendable {
    private let sendCipher: NoiseCipherState
    private let receiveCipher: NoiseCipherState
    private let decoder = NoiseFrameDecoder()
    private let lock = NSLock()
    private var nextStreamID: Int64 = 1
    private var dead = false

    init(send: NoiseCipherState, receive: NoiseCipherState) {
        self.sendCipher = send
        self.receiveCipher = receive
    }

    func encryptHTTPRequest(
        method: String, path: String, body: Data = Data(),
        service: NoiseService = .daemon, headers: [NoiseHeader] = []
    ) throws -> EncryptedFrames {
        try sendApplicationRequest(
            method: method, path: path, body: body,
            service: service, headers: headers, endBody: true)
    }

    func startStreamRequest(
        method: String, path: String,
        service: NoiseService = .daemon, headers: [NoiseHeader] = []
    ) throws -> EncryptedFrames {
        try sendApplicationRequest(
            method: method, path: path, body: Data(),
            service: service, headers: headers, endBody: false)
    }

    func encryptBodyChunk(
        streamID: Int64, data: Data,
        service: NoiseService = .daemon, endBody: Bool = false
    ) throws -> [Data] {
        try encrypt(service: service, frame: ServiceFrame(
            streamID: streamID,
            value: .bodyChunk(NoiseBodyChunk(data: data, endBody: endBody))))
    }

    func encryptReset(
        streamID: Int64, service: NoiseService = .daemon,
        reason: String = "", code: NoiseResetCode = .cancelled
    ) throws -> [Data] {
        try encrypt(service: service, frame: ServiceFrame(
            streamID: streamID,
            value: .reset(NoiseReset(code: code, reason: reason))))
    }

    /// Decrypt one WebSocket binary message. Returns `nil` while a
    /// chunked frame is still incomplete.
    func decryptFrame(_ ciphertext: Data) throws -> ServiceFrame? {
        lock.lock()
        defer { lock.unlock() }
        try assertAliveLocked()
        do {
            let plainFrame = try receiveCipher.decryptWithAD(Data(), ciphertext: ciphertext)
            guard let reassembled = try decoder.decode(plainFrame) else { return nil }
            let payload = try NoiseEnvelope.decodeServiceResponsePayload(reassembled)
            guard !payload.isEmpty else {
                throw TransportError.invalidResponse("empty ServiceResponse payload")
            }
            let frame = try NoiseEnvelope.decodeServiceFrame(payload)
            if case .request = frame.value {
                throw TransportError.invalidResponse(
                    "NoiseTransport: unexpected request frame from server")
            }
            return frame
        } catch {
            dead = true
            throw error
        }
    }

    private func sendApplicationRequest(
        method: String, path: String, body: Data,
        service: NoiseService, headers: [NoiseHeader], endBody: Bool
    ) throws -> EncryptedFrames {
        lock.lock()
        let streamID = nextStreamID
        nextStreamID += 1
        lock.unlock()
        let request = ApplicationRequest(
            verb: method, path: path, headers: headers, body: body, endBody: endBody)
        let frames = try encrypt(
            service: service,
            frame: ServiceFrame(streamID: streamID, value: .request(request)))
        return EncryptedFrames(streamID: streamID, frames: frames)
    }

    private func encrypt(service: NoiseService, frame: ServiceFrame) throws -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        try assertAliveLocked()
        do {
            let frameBytes = NoiseEnvelope.encodeServiceFrame(frame)
            let requestBytes = NoiseEnvelope.encodeServiceRequest(
                service: service, payload: frameBytes)
            let protoFrames = try NoiseFraming.encodeFrames(requestBytes)
            return try protoFrames.map {
                try sendCipher.encryptWithAD(Data(), plaintext: $0)
            }
        } catch {
            dead = true
            throw error
        }
    }

    private func assertAliveLocked() throws {
        if dead {
            throw TransportError.invalidResponse("NoiseTransport: dead after prior failure")
        }
    }
}
