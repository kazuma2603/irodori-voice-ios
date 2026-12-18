import Foundation

/// One encrypted session with a Muse VM (`link_client.py:LinkSession`):
/// `wss://<noise_host>/v1/noise?vm_id=<vm_id>` upgrade with the per-VM
/// bearer, Noise XX handshake, `POST /api/gadget/control` control
/// stream with `link.register`, and application requests
/// (`/chat/stream`, `/chat/subscribe`, TTS) as Noise streams.
///
/// Known gaps versus the reference (docs/TRANSPORT-STATUS.md):
/// - WebSocket upgrade redirects: URLSession does not expose the
///   reference's same-origin redirect policy for the upgrade; a
///   redirect that would carry the bearer to another origin is not
///   explicitly refused here.
/// - Invoke concurrency is not capped at 4; command handlers run as
///   tasks as they arrive.
/// - HTTP stream buffering is bounded by chunk count, not exact bytes.
enum LinkOutcome: String, Sendable {
    case closed        // connection ended; reconnect normally
    case authRejected  // edge refused the VM bearer; re-fetch VMs
    case forbidden     // authenticated but not allowed right now
    case unreachable   // edge couldn't reach the VM (asleep); wake it
    case unpaired      // the Muse removed this device
    case stopped
}

/// How the gadget describes itself in `link.register`
/// (protocols/DEVICE.md). `modelID` must not use the reserved `muse-`
/// prefix for a third-party gadget; `platform` is `"linux"` in the
/// reference client — the correct value for iOS is UNVERIFIED, so it
/// is a parameter with an explicit default to revisit.
struct DeviceDescription: Sendable {
    var nodeID: String
    var displayName: String
    var version: String
    /// `commands_v2`: name -> spec {description, required, optional, timeout_ms?}
    var commands: [String: JSONValue] = [:]
    var modelID: String = "irodori-iphone"
    var modelName: String = "Irodori iPhone"
    var platform: String = "ios" // UNVERIFIED: reference sends "linux"
    var guide: String?

    func registerMessage(requestID: String) -> JSONValue {
        var commands = self.commands
        if guide != nil {
            commands["device.guide"] = .object([
                "description": .string("Return this device's guide."),
                "required": .object([:]),
                "optional": .object([:]),
            ])
        }
        return .object([
            "type": .string("req"),
            "id": .string(requestID),
            "method": .string("link.register"),
            "params": .object([
                "node_id": .string(nodeID),
                "display_name": .string(displayName),
                "platform": .string(platform),
                "version": .string(version),
                "device_family": .string("gadget"),
                "model_id": .string(modelID),
                "metadata": .object(["model_name": .string(modelName)]),
                "is_wakeup_supported": .bool(false),
                "commands_v2": .object(commands),
            ]),
        ])
    }
}

/// Splits the control stream into u32-LE length-prefixed JSON messages.
/// Empty messages are keepalives.
final class ControlMessageDecoder {
    static let maxInboundMessage = 4 * 1024 * 1024
    private var buffer = Data()
    private var pendingError: Error?

    func check() throws {
        if let pendingError { throw pendingError }
    }

    func feed(_ data: Data) throws -> [JSONValue] {
        try check()
        buffer.append(data)
        var messages: [JSONValue] = []
        while buffer.count >= 4 {
            let length = buffer.withUnsafeBytes { raw -> Int in
                Int(UInt32(littleEndian: raw.loadUnaligned(as: UInt32.self)))
            }
            if length > Self.maxInboundMessage {
                pendingError = TransportError.invalidResponse(
                    "inbound message too large: \(length)")
                buffer = Data()
                if messages.isEmpty { try check() }
                break
            }
            if buffer.count < 4 + length { break }
            let raw = buffer.subdata(in: (buffer.startIndex + 4)..<(buffer.startIndex + 4 + length))
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + 4 + length))
            if raw.isEmpty { continue } // keepalive
            if let message = try? JSONValue.parse(raw), message.objectValue != nil {
                messages.append(message)
            } // malformed control messages are dropped
        }
        return messages
    }

    static func encodeMessage(_ message: JSONValue) throws -> Data {
        let data = try message.serializedData()
        var out = Data()
        var length = UInt32(data.count).littleEndian
        withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
        out.append(data)
        return out
    }
}

/// A simple FIFO async lock. Encryption advances the Noise nonce, so
/// the lock is acquired before encrypting: concurrent requests and
/// cancelled sends cannot reorder ciphertext.
actor AsyncLock {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            locked = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

/// An opened `/chat/subscribe` NDJSON stream.
struct ChatSubscription {
    let events: AsyncThrowingStream<JSONValue, Error>
    let cancel: () -> Void
}

final class LinkSession: NSObject, @unchecked Sendable {
    static let noisePath = "/v1/noise"
    static let controlPath = "/api/gadget/control"
    static let chatPath = "/chat/stream"
    static let gadgetMePath = "/api/gadget/me"
    static let appID = "musegadget"
    static let requestTimeout: TimeInterval = 60
    static let maxResponseBytes = 1024 * 1024
    static let handshakeTimeout: TimeInterval = 20
    static let pingInterval: TimeInterval = 20
    static let maxControlMessageBytes = 256 * 1024
    static let maxChatEventBytes = 256 * 1024
    static let maxStreamBufferBytes = 1024 * 1024
    static let maxTTSBufferBytes = 8 * 1024 * 1024
    static let maxVoiceBytes = 2 * 1024 * 1024
    static let maxImageBytes = 2 * 1024 * 1024
    static let imageMIMETypes = ["image/jpeg", "image/png", "image/gif", "image/webp"]
    static let requestChunkBytes = 16 * 1024
    static let maxInlineRequestBytes = 64 * 1024

    typealias CommandHandler = @Sendable (String, JSONValue, Int?) async -> JSONValue

    private let url: URL
    private let vmAuthToken: String
    private let device: DeviceDescription
    private let commandHandler: CommandHandler
    private let registerDevice: Bool

    private let lock = NSLock()
    private let sendLock = AsyncLock()
    private var webSocket: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private var transport: NoiseTransport?
    private var running = false
    private var closed = false
    private var stopRequested = false
    private var used = false
    private var controlStreamID: Int64 = 0
    private var registerID = ""
    private var registeredAt: Date?
    private var registrationError: Error?
    private var registrationWaiters: [CheckedContinuation<Void, Error>] = []
    private var frameHandlers: [Int64: (ServiceFrame) -> Void] = [:]
    private var failHandlers: [Int64: (Error) -> Void] = [:]
    private var openContinuation: CheckedContinuation<Void, Error>?
    private var pingTask: Task<Void, Never>?

    /// The name the user gave their Muse, read once after registration.
    private(set) var museName: String?

    init(noiseHost: String, vmID: String, vmAuthToken: String,
         device: DeviceDescription,
         registerDevice: Bool = true,
         commandHandler: @escaping CommandHandler = { _, _, _ in
             .object(["ok": .bool(false), "error": .string("command failed")])
         }) {
        self.url = Self.noiseURL(noiseHost: noiseHost, vmID: vmID)
        self.vmAuthToken = vmAuthToken
        self.device = device
        self.registerDevice = registerDevice
        self.commandHandler = commandHandler
        super.init()
    }

    static func noiseURL(noiseHost: String, vmID: String) -> URL {
        // Matches JavaScript's encodeURIComponent, as the firmware does.
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        let encoded = vmID.addingPercentEncoding(withAllowedCharacters: allowed) ?? vmID
        return URL(string: "wss://\(noiseHost)\(noisePath)?vm_id=\(encoded)")!
    }

    var isRegistered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return registeredAt != nil
    }

    // MARK: Lifecycle

    /// Connect, register, and serve until `stop()` or the link ends.
    func run() async -> LinkOutcome {
        lock.lock()
        if used {
            lock.unlock()
            return .closed
        }
        used = true
        lock.unlock()
        do {
            let ws = try await openWebSocket()
            lock.lock()
            webSocket = ws
            lock.unlock()
            let noiseTransport = try await handshake(ws)
            lock.lock()
            transport = noiseTransport
            running = true
            lock.unlock()
            if registerDevice {
                try await openControlStream()
            }
            startPing()
            let outcome = try await readLoop(ws)
            await teardown()
            return outcome
        } catch let error as UpgradeRejected {
            await teardown()
            return error.status == 401 ? .authRejected : .forbidden
        } catch is VMUnreachable {
            await teardown()
            return .unreachable
        } catch {
            await teardown()
            lock.lock()
            let stopped = stopRequested
            lock.unlock()
            return stopped ? .stopped : .closed
        }
    }

    func stop() {
        lock.lock()
        stopRequested = true
        let ws = webSocket
        lock.unlock()
        ws?.cancel(with: .normalClosure, reason: nil)
    }

    /// Wait for the registration ACK, not merely an open WebSocket.
    func waitRegistered(timeout: TimeInterval = handshakeTimeout) async throws {
        guard registerDevice else {
            throw TransportError.invalidResponse("device registration is disabled on this session")
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                guard let self else { throw TransportError.notConnected }
                try await withCheckedThrowingContinuation { continuation in
                    self.lock.lock()
                    if self.registeredAt != nil {
                        self.lock.unlock()
                        continuation.resume()
                    } else if let error = self.registrationError {
                        self.lock.unlock()
                        continuation.resume(throwing: error)
                    } else if self.closed {
                        self.lock.unlock()
                        continuation.resume(
                            throwing: TransportError.connectionClosed("session ended before registration"))
                    } else {
                        self.registrationWaiters.append(continuation)
                        self.lock.unlock()
                    }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw TransportError.connectionClosed("registration timed out")
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private struct UpgradeRejected: Error { let status: Int }
    private struct VMUnreachable: Error { let status: Int }

    private func openWebSocket() async throws -> URLSessionWebSocketTask {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(vmAuthToken)", forHTTPHeaderField: "Authorization")
        request.setValue(MuseAPIClient.userAgent(), forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = Self.handshakeTimeout
        let session = URLSession(
            configuration: .ephemeral, delegate: self, delegateQueue: nil)
        lock.lock()
        urlSession = session
        lock.unlock()
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 128 * 1024
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                guard let self else { throw TransportError.notConnected }
                try await withCheckedThrowingContinuation { continuation in
                    self.lock.lock()
                    self.openContinuation = continuation
                    self.lock.unlock()
                    task.resume()
                }
            }
            group.addTask {
                try await Task.sleep(
                    nanoseconds: UInt64(Self.handshakeTimeout * 1_000_000_000))
                throw TransportError.connectionClosed("Noise upgrade timed out")
            }
            defer { group.cancelAll() }
            do {
                try await group.next()
            } catch {
                if let status = (task.response as? HTTPURLResponse)?.statusCode {
                    if status == 401 || status == 403 {
                        throw UpgradeRejected(status: status)
                    }
                    if [502, 503, 504].contains(status) {
                        throw VMUnreachable(status: status)
                    }
                }
                throw error
            }
        }
        return task
    }

    private func handshake(_ ws: URLSessionWebSocketTask) async throws -> NoiseTransport {
        let initiator = NoiseXXInitiator()
        try initiator.initialize()
        try await ws.send(.data(try initiator.writeMessage1()))
        let message = try await withThrowingTaskGroup(
            of: URLSessionWebSocketTask.Message.self
        ) { group in
            group.addTask { try await ws.receive() }
            group.addTask {
                try await Task.sleep(
                    nanoseconds: UInt64(Self.handshakeTimeout * 1_000_000_000))
                throw TransportError.connectionClosed("Noise handshake timed out")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
        guard case .data(let message2) = message else {
            throw TransportError.connectionClosed("Noise handshake got a text frame")
        }
        try initiator.readMessage2(message2)
        // The bearer token authenticated us at the upgrade; message 3
        // carries an empty payload.
        try await ws.send(.data(try initiator.writeMessage3()))
        let (send, receive) = try initiator.split()
        return NoiseTransport(send: send, receive: receive)
    }

    private func openControlStream() async throws {
        let encrypted = try await sendEncrypted {
            try self.requireTransport().startStreamRequest(
                method: "POST", path: Self.controlPath, service: .gadget)
        } frames: { $0.frames }
        lock.lock()
        controlStreamID = encrypted.streamID
        registerID = UUID().uuidString
        let requestID = registerID
        lock.unlock()
        let message = device.registerMessage(requestID: requestID)
        if try ControlMessageDecoder.encodeMessage(message).count
            > Self.maxControlMessageBytes {
            throw TransportError.invalidResponse(
                "link.register exceeds the VM's control message budget")
        }
        try await sendControl(message)
    }

    private func startPing() {
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds: UInt64(Self.pingInterval * 1_000_000_000))
                guard let self else { return }
                self.lock.lock()
                let ws = self.webSocket
                let isRunning = self.running
                self.lock.unlock()
                guard isRunning, let ws else { return }
                ws.sendPing { _ in }
            }
        }
    }

    private func teardown() async {
        pingTask?.cancel()
        lock.lock()
        running = false
        let wasClosed = closed
        closed = true
        let waiters = registrationWaiters
        registrationWaiters = []
        let fails = Array(failHandlers.values)
        frameHandlers = [:]
        failHandlers = [:]
        let ws = webSocket
        lock.unlock()
        if registeredAt == nil {
            for waiter in waiters {
                waiter.resume(throwing: TransportError.connectionClosed(
                    "session ended before registration"))
            }
        }
        if !wasClosed {
            for fail in fails {
                fail(TransportError.connectionClosed("session ended"))
            }
        }
        ws?.cancel(with: .normalClosure, reason: nil)
        urlSession?.invalidateAndCancel()
    }

    // MARK: Sending

    private func requireTransport() throws -> NoiseTransport {
        lock.lock()
        defer { lock.unlock() }
        guard let transport, !closed else { throw TransportError.notConnected }
        return transport
    }

    /// Encrypt under the send lock, then write every frame. Delivery
    /// failure after encryption is ambiguous: the cipher state is
    /// never reused and the session is marked closed.
    private func sendEncrypted<T>(
        _ encrypt: () throws -> T, frames: (T) -> [Data]
    ) async throws -> T {
        await sendLock.acquire()
        do {
            lock.lock()
            let isClosed = closed
            let ws = webSocket
            lock.unlock()
            guard !isClosed, let ws else { throw TransportError.connectionClosed("session closed") }
            let result = try encrypt()
            for frame in frames(result) {
                try await ws.send(.data(frame))
            }
            await sendLock.release()
            return result
        } catch {
            lock.lock()
            closed = true
            running = false
            let fails = Array(failHandlers.values)
            frameHandlers = [:]
            failHandlers = [:]
            let ws = webSocket
            lock.unlock()
            for fail in fails {
                fail(TransportError.connectionClosed("send failed"))
            }
            ws?.cancel(with: .normalClosure, reason: nil)
            await sendLock.release()
            throw error
        }
    }

    /// Send one control message (`link.register`, `link.result`).
    func sendControl(_ message: JSONValue) async throws {
        guard registerDevice else {
            throw TransportError.invalidResponse("no device control stream on this session")
        }
        let data = try ControlMessageDecoder.encodeMessage(message)
        lock.lock()
        let streamID = controlStreamID
        lock.unlock()
        _ = try await sendEncrypted {
            try self.requireTransport().encryptBodyChunk(
                streamID: streamID, data: data, service: .gadget)
        } frames: { $0 }
    }

    // MARK: Device-originated requests

    /// Post a user message as coming from this device. `sessionID`
    /// targets a side chat; without it the message goes to the main
    /// chat. The response is only the ack; the reply appears in the
    /// chat event stream.
    func sendChat(
        _ message: String, sessionID: String? = nil,
        outputModality: String = "text", device deviceKind: String? = nil
    ) async throws -> JSONValue {
        var body: [String: JSONValue] = [
            "message": .string(message),
            "output_modality": .string(outputModality),
            "device_id": .string(device.nodeID),
        ]
        if let sessionID { body["session_id"] = .string(sessionID) }
        if let deviceKind { body["device"] = .string(deviceKind) }
        return try await postChat(body)
    }

    /// Post a WAV voice note (at most 2 MiB), optionally with text.
    /// Muse reads only the items of a request that has any, so the
    /// text goes first as its own item.
    func sendVoice(
        wav: Data, sessionID: String? = nil, message: String = "",
        outputModality: String? = nil, device deviceKind: String? = nil
    ) async throws -> JSONValue {
        guard !wav.isEmpty, wav.count <= Self.maxVoiceBytes else {
            throw TransportError.voiceNoteTooLarge
        }
        let voice: JSONValue = .object([
            "type": .string("file"),
            "mime_type": .string("audio/wav"),
            "filename": .string("voice_note.wav"),
            "data_base64": .string(wav.base64EncodedString()),
        ])
        var items: [JSONValue] = []
        if !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(.object(["type": .string("text"), "text": .string(message)]))
        }
        items.append(voice)
        var body: [String: JSONValue] = [
            "message": .string(message),
            "device_id": .string(device.nodeID),
            "items": .array(items),
        ]
        if let sessionID { body["session_id"] = .string(sessionID) }
        if let outputModality { body["output_modality"] = .string(outputModality) }
        if let deviceKind { body["device"] = .string(deviceKind) }
        return try await postChat(body)
    }

    func sendImage(
        _ image: Data, mimeType: String, sessionID: String? = nil,
        message: String = "", filename: String? = nil,
        outputModality: String = "text"
    ) async throws -> JSONValue {
        guard Self.imageMIMETypes.contains(mimeType), !image.isEmpty,
              image.count <= Self.maxImageBytes
        else {
            throw TransportError.invalidResponse("images must be JPEG, PNG, GIF or WebP, at most 2 MiB")
        }
        var imageItem: [String: JSONValue] = [
            "type": .string("image"),
            "mime_type": .string(mimeType),
            "data_base64": .string(image.base64EncodedString()),
        ]
        if let filename { imageItem["filename"] = .string(filename) }
        var items: [JSONValue] = []
        if !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(.object(["type": .string("text"), "text": .string(message)]))
        }
        items.append(.object(imageItem))
        var body: [String: JSONValue] = [
            "message": .string(message),
            "output_modality": .string(outputModality),
            "device_id": .string(device.nodeID),
            "items": .array(items),
        ]
        if let sessionID { body["session_id"] = .string(sessionID) }
        return try await postChat(body)
    }

    private func httpHeaders(_ headers: [NoiseHeader] = []) -> [NoiseHeader] {
        headers + [
            NoiseHeader(key: "x-request-id", value: UUID().uuidString),
            NoiseHeader(key: "x-app-id", value: Self.appID),
        ]
    }

    private func postChat(_ body: [String: JSONValue]) async throws -> JSONValue {
        lock.lock()
        let isRunning = running
        lock.unlock()
        guard isRunning else { throw TransportError.notConnected }
        return try await bufferedRequest(
            method: "POST", path: Self.chatPath,
            body: JSONValue.object(body).serializedData(),
            headers: httpHeaders([NoiseHeader(key: "Content-Type", value: "application/json")]),
            timeout: Self.requestTimeout, service: .daemon)
    }

    /// Muse's acknowledgement in a send result. Throws
    /// `requestRejected` when Muse refused, `invalidResponse` when it
    /// accepted without an acknowledgement.
    static func acknowledgement(_ result: JSONValue) throws -> JSONValue {
        guard result.bool("ok") == true else {
            throw TransportError.requestRejected(result["status"].numberValue.map(Int.init))
        }
        guard result["response"].objectValue != nil else {
            throw TransportError.invalidResponse("Muse did not acknowledge the request")
        }
        return result["response"]
    }

    // MARK: Buffered requests

    /// One buffered request; returns `{ok, status, response}` with the
    /// response JSON-decoded when possible.
    func bufferedRequest(
        method: String, path: String, body: Data = Data(),
        headers: [NoiseHeader]? = nil, timeout: TimeInterval = requestTimeout,
        service: NoiseService = .daemon
    ) async throws -> JSONValue {
        let request = BufferedRequest(maxBytes: Self.maxResponseBytes)
        var streamID: Int64 = 0
        let uploadInParts = body.count > Self.maxInlineRequestBytes
        do {
            _ = try await sendEncrypted {
                let transport = try self.requireTransport()
                let encrypted: EncryptedFrames
                if uploadInParts {
                    encrypted = try transport.startStreamRequest(
                        method: method, path: path, service: service, headers: headers ?? [])
                } else {
                    encrypted = try transport.encryptHTTPRequest(
                        method: method, path: path, body: body,
                        service: service, headers: headers ?? [])
                }
                streamID = encrypted.streamID
                self.registerHandler(
                    streamID: streamID,
                    onFrame: { frame in request.onFrame(frame) },
                    onFail: { error in request.fail(error) })
                return encrypted
            } frames: { $0.frames }
            if uploadInParts {
                var offset = body.startIndex
                while offset < body.endIndex {
                    let end = min(offset + Self.requestChunkBytes, body.endIndex)
                    let part = Data(body[offset..<end])
                    let isLast = end == body.endIndex
                    _ = try await sendEncrypted {
                        try self.requireTransport().encryptBodyChunk(
                            streamID: streamID, data: part,
                            service: service, endBody: isLast)
                    } frames: { $0 }
                    offset = end
                }
            }
            let (status, responseBody) = try await request.wait(timeout: timeout)
            removeHandler(streamID: streamID)
            let decoded: JSONValue
            if responseBody.isEmpty {
                decoded = .null
            } else if let json = try? JSONValue.parse(responseBody) {
                decoded = json
            } else {
                decoded = .string(String(
                    decoding: responseBody.prefix(2000), as: UTF8.self))
            }
            return .object([
                "ok": .bool((200..<300).contains(status)),
                "status": .number(Double(status)),
                "response": decoded,
            ])
        } catch {
            if streamID != 0 {
                removeHandler(streamID: streamID)
                // Reset the abandoned stream, best effort.
                Task { [weak self] in
                    guard let self else { return }
                    _ = try? await self.sendEncrypted {
                        try self.requireTransport().encryptReset(
                            streamID: streamID, service: service, reason: "request ended")
                    } frames: { $0 }
                }
            }
            throw error
        }
    }

    // MARK: Streaming requests

    private final class HTTPStreamBox: @unchecked Sendable {
        let stream: AsyncThrowingStream<Data, Error>
        private let continuation: AsyncThrowingStream<Data, Error>.Continuation
        private let lock = NSLock()
        private var readyContinuation: CheckedContinuation<Void, Error>?
        private(set) var status = 0
        private(set) var headers: [NoiseHeader] = []
        private(set) var ended = false
        private var finished = false
        var resetRequested = false

        init() {
            var captured: AsyncThrowingStream<Data, Error>.Continuation!
            stream = AsyncThrowingStream(bufferingPolicy: .bufferingOldest(64)) {
                captured = $0
            }
            continuation = captured
        }

        func waitReady(timeout: TimeInterval) async throws {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { [weak self] in
                    guard let self else { throw TransportError.notConnected }
                    try await withCheckedThrowingContinuation { continuation in
                        self.lock.lock()
                        if self.status != 0 {
                            self.lock.unlock()
                            continuation.resume()
                        } else if self.finished {
                            self.lock.unlock()
                            continuation.resume(
                                throwing: TransportError.connectionClosed("stream ended"))
                        } else {
                            self.readyContinuation = continuation
                            self.lock.unlock()
                        }
                    }
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    throw TransportError.connectionClosed("stream response timed out")
                }
                defer { group.cancelAll() }
                try await group.next()
            }
        }

        /// Returns false when the consumer fell behind and the stream
        /// should be reset.
        func onFrame(_ frame: ServiceFrame) -> Bool {
            lock.lock()
            if finished {
                lock.unlock()
                return true
            }
            switch frame.value {
            case .reset:
                ended = true
                finished = true
                let ready = readyContinuation
                readyContinuation = nil
                lock.unlock()
                ready?.resume(throwing: TransportError.connectionClosed(
                    "Muse response stream reset"))
                continuation.finish(throwing: TransportError.connectionClosed(
                    "Muse response stream reset"))
                return true
            case .response(let response):
                status = response.status
                headers = response.headers
                let ready = readyContinuation
                readyContinuation = nil
                let data = response.body
                let isEnded = response.endBody
                if isEnded { ended = true; finished = true }
                lock.unlock()
                ready?.resume()
                return yield(data, ended: isEnded)
            case .bodyChunk(let chunk):
                if status == 0 {
                    finished = true
                    let ready = readyContinuation
                    readyContinuation = nil
                    lock.unlock()
                    let error = TransportError.connectionClosed(
                        "Muse response body arrived without headers")
                    ready?.resume(throwing: error)
                    continuation.finish(throwing: error)
                    return false
                }
                let data = chunk.data
                let isEnded = chunk.endBody
                if isEnded { ended = true; finished = true }
                lock.unlock()
                return yield(data, ended: isEnded)
            default:
                lock.unlock()
                return true
            }
        }

        private func yield(_ data: Data, ended: Bool) -> Bool {
            if !data.isEmpty {
                if case .dropped = continuation.yield(data) {
                    // Consumer fell behind the bounded buffer.
                    continuation.finish(throwing: TransportError.connectionClosed(
                        "Muse response consumer fell behind"))
                    return false
                }
            }
            if ended { continuation.finish() }
            return true
        }

        func fail(_ error: Error) {
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            finished = true
            let ready = readyContinuation
            readyContinuation = nil
            lock.unlock()
            ready?.resume(throwing: error)
            continuation.finish(throwing: error)
        }

        func close() {
            lock.lock()
            finished = true
            let ready = readyContinuation
            readyContinuation = nil
            lock.unlock()
            ready?.resume(throwing: TransportError.connectionClosed("stream closed"))
            continuation.finish()
        }
    }

    /// Open a streaming HTTP request over the Noise session. The
    /// returned box's status/headers are ready on return; cancelling
    /// via `closeStream` resets the stream.
    private func openHTTPStream(
        method: String, path: String, body: Data = Data(),
        headers: [NoiseHeader] = []
    ) async throws -> (box: HTTPStreamBox, streamID: Int64) {
        lock.lock()
        let isRunning = running
        lock.unlock()
        guard isRunning else { throw TransportError.notConnected }
        let box = HTTPStreamBox()
        var streamID: Int64 = 0
        do {
            _ = try await sendEncrypted {
                let encrypted = try self.requireTransport().encryptHTTPRequest(
                    method: method, path: path, body: body,
                    headers: self.httpHeaders(headers))
                streamID = encrypted.streamID
                self.registerHandler(
                    streamID: streamID,
                    onFrame: { [weak self] frame in
                        if !box.onFrame(frame) {
                            box.resetRequested = true
                            Task { [weak self] in
                                await self?.resetStream(streamID: streamID)
                            }
                        }
                    },
                    onFail: { error in box.fail(error) })
                return encrypted
            } frames: { $0.frames }
            try await box.waitReady(timeout: Self.requestTimeout)
            return (box, streamID)
        } catch {
            if streamID != 0 { removeHandler(streamID: streamID) }
            box.close()
            throw error
        }
    }

    private func closeStream(box: HTTPStreamBox, streamID: Int64) {
        removeHandler(streamID: streamID)
        if !box.ended, !box.resetRequested {
            box.resetRequested = true
            Task { [weak self] in await self?.resetStream(streamID: streamID) }
        }
        box.close()
    }

    private func resetStream(streamID: Int64) async {
        lock.lock()
        let isRunning = running
        lock.unlock()
        guard isRunning else { return }
        _ = try? await sendEncrypted {
            try self.requireTransport().encryptReset(
                streamID: streamID, reason: "consumer closed")
        } frames: { $0 }
    }

    /// Look up a side chat without reading its events. `exists` is
    /// false for an ID Muse does not know yet; the first send to that
    /// ID creates the chat.
    func openSideChat(sessionID: String) async throws -> (sessionID: String, exists: Bool) {
        let body = try JSONValue.object(["session_id": .string(sessionID)]).serializedData()
        let (box, streamID) = try await openHTTPStream(
            method: "POST", path: "/chat/subscribe", body: body,
            headers: [
                NoiseHeader(key: "Content-Type", value: "application/json"),
                NoiseHeader(key: "Accept", value: "application/x-ndjson"),
            ])
        defer { closeStream(box: box, streamID: streamID) }
        if (200..<300).contains(box.status) { return (sessionID, true) }
        if box.status == 404 { return (sessionID, false) }
        throw TransportError.httpStatus(box.status, "/chat/subscribe")
    }

    /// Open the NDJSON chat-event subscription. Returns once Muse has
    /// accepted it, so events from then on reach the stream. Only
    /// `{"type":"event",...}` objects are yielded; malformed lines
    /// are dropped, as in the reference.
    func subscribeChat(sessionID: String? = nil) async throws -> ChatSubscription {
        let bodyObject: [String: JSONValue] = sessionID.map {
            ["session_id": .string($0)]
        } ?? [:]
        let (box, streamID) = try await openHTTPStream(
            method: "POST", path: "/chat/subscribe",
            body: JSONValue.object(bodyObject).serializedData(),
            headers: [
                NoiseHeader(key: "Content-Type", value: "application/json"),
                NoiseHeader(key: "Accept", value: "application/x-ndjson"),
            ])
        guard (200..<300).contains(box.status) else {
            let status = box.status
            closeStream(box: box, streamID: streamID)
            throw TransportError.httpStatus(status, "/chat/subscribe")
        }
        let events = AsyncThrowingStream<JSONValue, Error> { continuation in
            let task = Task {
                var buffered = Data()
                do {
                    for try await chunk in box.stream {
                        // Split keeping line boundaries; a chunk may
                        // end mid-line.
                        var start = chunk.startIndex
                        while let newline = chunk[start...].firstIndex(of: 0x0A) {
                            buffered.append(chunk[start...newline])
                            start = chunk.index(after: newline)
                            if buffered.count > Self.maxChatEventBytes {
                                throw TransportError.invalidResponse(
                                    "Muse chat event exceeds 256 KiB")
                            }
                            if let event = Self.chatEvent(buffered) {
                                continuation.yield(event)
                            }
                            buffered = Data()
                        }
                        if start < chunk.endIndex {
                            buffered.append(chunk[start...])
                            if buffered.count > Self.maxChatEventBytes {
                                throw TransportError.invalidResponse(
                                    "Muse chat event exceeds 256 KiB")
                            }
                        }
                    }
                    if !buffered.isEmpty, let event = Self.chatEvent(buffered) {
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return ChatSubscription(events: events) { [weak self] in
            self?.closeStream(box: box, streamID: streamID)
        }
    }

    private static func chatEvent(_ raw: Data) -> JSONValue? {
        let trimmed = raw.filter { $0 != 0x0A && $0 != 0x0D && $0 != 0x20 && $0 != 0x09 }
        guard !trimmed.isEmpty,
              let event = try? JSONValue.parse(raw),
              event.string("type") == "event"
        else { return nil }
        return event
    }

    /// MP3 audio for a voice-modality assistant reply, with the legacy
    /// fallback path on 404.
    func streamTTS(messageID: String) async throws -> AsyncThrowingStream<Data, Error> {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        let encoded = messageID.addingPercentEncoding(withAllowedCharacters: allowed) ?? messageID
        for prefix in ["/api/voice/tts-stream", "/voice/tts-stream"] {
            let (box, streamID) = try await openHTTPStream(
                method: "GET", path: "\(prefix)?message_id=\(encoded)",
                headers: [NoiseHeader(key: "Accept", value: "audio/mpeg")])
            if box.status == 404, prefix == "/api/voice/tts-stream" {
                closeStream(box: box, streamID: streamID)
                continue
            }
            guard (200..<300).contains(box.status) else {
                let status = box.status
                closeStream(box: box, streamID: streamID)
                throw TransportError.httpStatus(status, prefix)
            }
            return AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        for try await chunk in box.stream {
                            continuation.yield(chunk)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                    self.closeStream(box: box, streamID: streamID)
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
        throw TransportError.httpStatus(404, "/voice/tts-stream")
    }

    // MARK: Handler registry

    private func registerHandler(
        streamID: Int64,
        onFrame: @escaping (ServiceFrame) -> Void,
        onFail: @escaping (Error) -> Void
    ) {
        lock.lock()
        frameHandlers[streamID] = onFrame
        failHandlers[streamID] = onFail
        lock.unlock()
    }

    private func removeHandler(streamID: Int64) {
        lock.lock()
        frameHandlers[streamID] = nil
        failHandlers[streamID] = nil
        lock.unlock()
    }

    // MARK: Receiving

    private func readLoop(_ ws: URLSessionWebSocketTask) async throws -> LinkOutcome {
        let decoder = ControlMessageDecoder()
        while true {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await ws.receive()
            } catch {
                lock.lock()
                let stopped = stopRequested
                lock.unlock()
                return stopped ? .stopped : .closed
            }
            guard case .data(let raw) = message else {
                continue // ignore text frames on the Noise connection
            }
            guard let transport = try? requireTransport(),
                  let frame = try transport.decryptFrame(raw)
            else {
                if (try? requireTransport()) == nil { return .closed }
                continue // incomplete chunked frame
            }
            lock.lock()
            let isControl = registerDevice && frame.streamID == controlStreamID
            let handler = frameHandlers[frame.streamID]
            lock.unlock()
            if !isControl {
                handler?(frame)
                continue
            }
            let data: Data
            let ended: Bool
            switch frame.value {
            case .reset:
                return .closed
            case .response(let response):
                guard (200..<300).contains(response.status) else {
                    return response.status == 403 ? .forbidden : .closed
                }
                data = response.body
                ended = response.endBody
            case .bodyChunk(let chunk):
                data = chunk.data
                ended = chunk.endBody
            default:
                continue
            }
            for controlMessage in try decoder.feed(data) {
                if let outcome = handleControl(controlMessage) {
                    return outcome
                }
            }
            try decoder.check()
            if ended { return .closed }
        }
    }

    private func handleControl(_ message: JSONValue) -> LinkOutcome? {
        lock.lock()
        let isRegisterReply = message.string("id") == registerID
            && message["method"] == .null
        lock.unlock()
        if isRegisterReply {
            if message["error"] != .null || message.bool("ok") == false {
                lock.lock()
                registrationError = TransportError.connectionClosed("link registration rejected")
                let waiters = registrationWaiters
                registrationWaiters = []
                lock.unlock()
                for waiter in waiters {
                    waiter.resume(throwing: TransportError.connectionClosed(
                        "link registration rejected"))
                }
                return .forbidden
            }
            lock.lock()
            let first = registeredAt == nil
            registeredAt = Date()
            let waiters = registrationWaiters
            registrationWaiters = []
            lock.unlock()
            for waiter in waiters { waiter.resume() }
            if first {
                Task { [weak self] in await self?.readMuseName() }
            }
            return nil
        }
        if let event = message.string("event"),
           event == "link.unpaired" || event == "node.unpaired" {
            return .unpaired
        }
        if message.string("method") == "link.invoke" {
            Task { [weak self] in await self?.handleInvoke(message) }
        }
        return nil
    }

    private func handleInvoke(_ message: JSONValue) async {
        guard let invokeID = message.string("id"), !invokeID.isEmpty else { return }
        let command = message.string("command") ?? ""
        let params = message["params"].objectValue != nil ? message["params"] : .object([:])
        let timeoutMS = message["timeout_ms"].numberValue.map(Int.init)
        let result: JSONValue
        if command == "device.guide", let guide = device.guide {
            result = .object([
                "ok": .bool(true),
                "payload": .object([
                    "format": .string("markdown"),
                    "guide": .string(guide),
                ]),
            ])
        } else {
            result = await commandHandler(command, params, timeoutMS)
        }
        var reply: [String: JSONValue] = [
            "method": .string("link.result"),
            "id": .string(invokeID),
        ]
        if let fields = result.objectValue {
            for (key, value) in fields { reply[key] = value }
        } else {
            reply["ok"] = .bool(false)
            reply["error"] = .string("command failed")
        }
        try? await sendControl(.object(reply))
    }

    private func readMuseName() async {
        do {
            let reply = try await bufferedRequest(
                method: "GET", path: Self.gadgetMePath,
                headers: httpHeaders(), service: .gadget)
            if reply.bool("ok") == true,
               let name = reply["response"]["result"].string("muse_name"),
               !name.trimmingCharacters(in: .whitespaces).isEmpty {
                lock.lock()
                museName = name
                lock.unlock()
            }
        } catch {
            // A refusal only leaves the name unset; never ends the session.
        }
    }
}

extension LinkSession: URLSessionWebSocketDelegate {
    func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol selectedProtocol: String?
    ) {
        lock.lock()
        let continuation = openContinuation
        openContinuation = nil
        lock.unlock()
        continuation?.resume()
    }

    func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?
    ) {
        lock.lock()
        let continuation = openContinuation
        openContinuation = nil
        lock.unlock()
        continuation?.resume(throwing: TransportError.connectionClosed(
            "Noise upgrade closed (\(closeCode.rawValue))"))
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
    ) {
        guard let error else { return }
        lock.lock()
        let continuation = openContinuation
        openContinuation = nil
        lock.unlock()
        continuation?.resume(throwing: error)
    }
}

/// Collects the response to one buffered request stream.
private final class BufferedRequest: @unchecked Sendable {
    private let maxBytes: Int
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(Int, Data), Error>?
    private var result: Result<(Int, Data), Error>?
    private var status = 0
    private var body = Data()

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    func wait(timeout: TimeInterval) async throws -> (Int, Data) {
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            group.addTask { [weak self] in
                guard let self else { throw TransportError.notConnected }
                return try await withCheckedThrowingContinuation { continuation in
                    self.lock.lock()
                    if let result = self.result {
                        self.lock.unlock()
                        continuation.resume(with: result)
                    } else {
                        self.continuation = continuation
                        self.lock.unlock()
                    }
                }
            }
            group.addTask { [weak self] in
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.fail(TransportError.connectionClosed("request timed out"))
                throw TransportError.connectionClosed("request timed out")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    func fail(_ error: Error) {
        finish(.failure(error))
    }

    func onFrame(_ frame: ServiceFrame) {
        lock.lock()
        if result != nil {
            lock.unlock()
            return
        }
        switch frame.value {
        case .reset(let reset):
            lock.unlock()
            finish(.failure(TransportError.connectionClosed("stream reset: \(reset.reason)")))
        case .response(let response):
            if status != 0 || !(100...599).contains(response.status) {
                lock.unlock()
                finish(.failure(TransportError.invalidResponse(
                    "invalid or duplicate response head")))
                return
            }
            status = response.status
            append(response.body, ended: response.endBody)
        case .bodyChunk(let chunk) where status != 0:
            append(chunk.data, ended: chunk.endBody)
        default:
            lock.unlock()
            finish(.failure(TransportError.invalidResponse("response body before head")))
        }
    }

    /// Lock held on entry; releases it.
    private func append(_ data: Data, ended: Bool) {
        if body.count + data.count > maxBytes {
            lock.unlock()
            finish(.failure(TransportError.invalidResponse("response too large")))
            return
        }
        body.append(data)
        let currentStatus = status
        let currentBody = body
        lock.unlock()
        if ended {
            finish(.success((currentStatus, currentBody)))
        }
    }

    private func finish(_ outcome: Result<(Int, Data), Error>) {
        lock.lock()
        if result != nil {
            lock.unlock()
            return
        }
        result = outcome
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: outcome)
    }
}
