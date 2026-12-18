import Foundation

/// `MuseGadgetClient` over the Swift transport: BLE pairing v5 once
/// (via the Muse app on another phone), then a Noise session to the
/// Muse VM for chat/voice turns with reply following.
///
/// Synthesis (irodori) is out of scope here: replies carry text only
/// (`audio == nil`) until the synthesis transport is decided.
///
/// Not yet ported from the reference service layer
/// (docs/TRANSPORT-STATUS.md): automatic token rotation with its
/// journal, reconnect backoff, VM wake policy, owner-guard semantics
/// for a pairing replaced mid-session. `connect()` is one attempt;
/// callers decide when to retry.
final class GadgetTransportClient: MuseGadgetClient, @unchecked Sendable {
    private(set) var state: GadgetState = .unpaired {
        didSet { onStateChange?(state) }
    }
    var onStateChange: ((GadgetState) -> Void)?

    /// Commands Muse may invoke on this device, if any. Empty by
    /// default: the app is a voice front-end, not a command executor.
    var commands: [String: JSONValue] = [:]
    var commandHandler: LinkSession.CommandHandler?
    var displayName = "IrodoriVoice"
    var version = "0.1.0"
    /// How long one turn may take before giving up on the reply.
    var turnTimeout: TimeInterval = 300

    private let keychain: KeychainStore
    private let api: MuseAPIClient
    private let lock = NSLock()
    private var session: LinkSession?
    private var sessionTask: Task<LinkOutcome, Never>?
    private var pairingRecord: PairingRecord?
    private var identity: DeviceIdentity?

    init(keychain: KeychainStore = .shared, api: MuseAPIClient = MuseAPIClient()) {
        self.keychain = keychain
        self.api = api
        if let record = try? keychain.loadPairing(), record != nil {
            state = .connected // paired; session connects on first use
        }
    }

    var isPaired: Bool {
        (try? keychain.loadPairing()) ?? nil != nil
    }

    // MARK: Pairing

    /// Open BLE setup until the Muse app pairs this device or the
    /// window (600 s, as in `pair.py`) closes. The SDK token, when
    /// given, rides in `pairing_confirmed` and is stored in Keychain
    /// for later token refreshes. It is never logged.
    func pair(sdkToken: String) async throws {
        try await pair(sdkToken: sdkToken.isEmpty ? nil : sdkToken, force: false)
    }

    func pair(sdkToken: String?, force: Bool, timeout: TimeInterval = 600) async throws {
        if !force, isPaired {
            throw TransportError.alreadyPaired
        }
        let identity = try keychain.loadOrCreateIdentity()
        let pairing = PairingSession(
            nodeID: identity.setupNodeID,
            deviceID: identity.deviceID,
            mac: identity.mac,
            firmwareVersion: version,
            sdkToken: sdkToken)
        let peripheral = BLESetupPeripheral(localName: identity.bleName)

        state = .pairing
        defer {
            peripheral.stop()
            if case .pairing = state {
                state = isPaired ? .connected : .unpaired
            }
        }

        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            let gate = ContinuationGate(continuation)
            let controller = PairingSetupController(
                pairing: pairing, identity: identity, firmwareVersion: version,
                transport: peripheral, api: api, keychain: keychain,
                sdkToken: sdkToken,
                onComplete: {
                    // Give the phone time to read auth_ok, then close
                    // setup (1.5 s in the reference).
                    peripheral.disconnect(delay: 1.5)
                    gate.resume()
                })
            peripheral.onMessage = { controller.onMessage($0) }
            peripheral.onDisconnect = { controller.onDisconnect() }
            peripheral.onOpen = { result in
                if case .failure(let error) = result {
                    gate.resume(throwing: error)
                }
            }
            peripheral.open()
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                gate.resume(throwing: TransportError.pairingTimedOut)
            }
        }
        lock.lock()
        self.identity = try? keychain.loadOrCreateIdentity()
        pairingRecord = try? keychain.loadPairing()
        lock.unlock()
        state = .connected
    }

    /// Forget the pairing locally. The identity (and SDK token) stay.
    func unpair() throws {
        disconnect()
        try keychain.deletePairing()
        lock.lock()
        pairingRecord = nil
        lock.unlock()
        state = .unpaired
    }

    // MARK: Connection

    /// Fetch VMs, pick one (preferred, then default, then first), and
    /// open a registered Noise session. One attempt; on
    /// `.unreachable` the caller may wake the VM and retry.
    @discardableResult
    func connect() async throws -> LinkSession {
        lock.lock()
        if let session, session.isRegistered {
            lock.unlock()
            return session
        }
        lock.unlock()

        guard let record = try keychain.loadPairing() else {
            state = .unpaired
            throw TransportError.notPaired
        }
        let identity = try keychain.loadOrCreateIdentity()
        let root = MuseAPIClient.apiRoot(apiURLv2: record.apiURLv2)
        let (vms, status) = await api.fetchVMs(accessToken: record.accessToken, root: root)
        if status == 401 {
            // Device token rejected: a retry won't fix it. The
            // reference unpairs here; we surface it and let the caller
            // decide, because token rotation (which could have
            // refreshed it) is not ported yet.
            throw TransportError.requestRejected(401)
        }
        guard let vm = Self.selectVM(vms, preferredVMID: record.preferredVMID) else {
            throw TransportError.connectionClosed(
                "no VM available (HTTP \(status.map(String.init) ?? "no response"))")
        }
        let noiseHost = record.noiseHost.isEmpty ? Self.host(of: vm.vmURL) : record.noiseHost
        guard !noiseHost.isEmpty, !vm.sessionID.isEmpty else {
            throw TransportError.invalidResponse("pairing record has no noise host / VM id")
        }
        let device = DeviceDescription(
            nodeID: record.nodeID,
            displayName: displayName,
            version: version,
            commands: commands)
        let handler = commandHandler
        let session = LinkSession(
            noiseHost: noiseHost, vmID: vm.sessionID,
            vmAuthToken: vm.vmAuthToken, device: device,
            commandHandler: handler ?? { _, _, _ in
                .object(["ok": .bool(false), "error": .string("command failed")])
            })
        lock.lock()
        self.session = session
        self.pairingRecord = record
        self.identity = identity
        sessionTask = Task { await session.run() }
        lock.unlock()

        do {
            try await session.waitRegistered()
        } catch {
            // Surface wake-worthy unreachability distinctly.
            if let outcome = await sessionOutcomeIfFinished() {
                switch outcome {
                case .unreachable:
                    _ = await api.wakeVM(
                        accessToken: record.accessToken, vmID: vm.sessionID, root: root)
                    throw TransportError.connectionClosed(
                        "VM unreachable; wake requested, retry connect()")
                case .unpaired:
                    try? keychain.deletePairing()
                    state = .unpaired
                    throw TransportError.notPaired
                default:
                    break
                }
            }
            throw error
        }
        state = .connected
        return session
    }

    func disconnect() {
        lock.lock()
        let session = self.session
        self.session = nil
        sessionTask = nil
        lock.unlock()
        session?.stop()
        if isPaired { state = .connected }
    }

    /// Preferred VM while listed, else the default, else the first.
    static func selectVM(_ vms: [MuseVM], preferredVMID: String?) -> MuseVM? {
        let usable = vms.filter { !$0.sessionID.isEmpty }
        if let preferredVMID, !preferredVMID.isEmpty,
           let preferred = usable.first(where: { $0.sessionID == preferredVMID }) {
            return preferred
        }
        return usable.first(where: { $0.isDefault }) ?? usable.first
    }

    private static func host(of urlString: String) -> String {
        URL(string: urlString)?.host ?? ""
    }

    private func sessionOutcomeIfFinished() async -> LinkOutcome? {
        lock.lock()
        let task = sessionTask
        lock.unlock()
        guard let task else { return nil }
        // The registration wait already failed; give the run loop a
        // brief moment to publish its outcome.
        return await withTaskGroup(of: LinkOutcome?.self) { group in
            group.addTask { await task.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    // MARK: Turns

    func sendVoiceNote(wav: Data) async throws -> GadgetReply {
        let session = try await connect()
        state = .thinking
        defer { if case .thinking = state { state = .connected } }
        // Text modality: irodori synthesizes the reply locally, so the
        // reply must come back as text. UNVERIFIED combination
        // (voice note in, text out) — see docs/TRANSPORT-STATUS.md.
        return try await followTurn(session: session) {
            try await session.sendVoice(wav: wav, outputModality: "text")
        }
    }

    func sendText(_ text: String) async throws -> GadgetReply {
        let session = try await connect()
        state = .thinking
        defer { if case .thinking = state { state = .connected } }
        return try await followTurn(session: session) {
            try await session.sendChat(text, outputModality: "text")
        }
    }

    /// Subscribe first, then send, then follow the turn to completion.
    /// Main chat (no session id): a new side chat would need its
    /// subscription opened after creation, and an answer finished
    /// before that is missed (reference caveat).
    private func followTurn(
        session: LinkSession,
        send: () async throws -> JSONValue
    ) async throws -> GadgetReply {
        let subscription = try await session.subscribeChat()
        defer { subscription.cancel() }
        let turn = MuseTurn()
        let feedTask = Task {
            do {
                for try await event in subscription.events {
                    _ = try turn.feed(event)
                }
            } catch {
                // Surfaced via the completion poll timing out or the
                // turn settling; a dead subscription ends the stream.
            }
        }
        defer { feedTask.cancel() }

        let result = try await send()
        let acknowledgement = try LinkSession.acknowledgement(result)
        _ = try turn.acknowledge(acknowledgement)

        let deadline = ProcessInfo.processInfo.systemUptime + turnTimeout
        while true {
            let now = ProcessInfo.processInfo.systemUptime
            if turn.settled(now: now) || turn.complete(now: now) {
                break
            }
            if now >= deadline {
                throw TransportError.turnTimedOut
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }

        // Join bound, non-empty replies in arrival order. How the
        // reference consumers present multiple replies is outside the
        // sources read; this is the conservative reading.
        let replies = turn.replies.filter { $0.bound && !$0.text.isEmpty }
        let text = replies.map { $0.text }.joined(separator: "\n\n")
        guard !text.isEmpty else {
            throw TransportError.emptyReply
        }
        return GadgetReply(
            messageID: replies.last?.messageID
                ?? acknowledgement.string("message_id") ?? "",
            text: text,
            audio: nil)
    }
}

/// Resumes a continuation at most once, from any thread.
private final class ContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func resume() {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }

    func resume(throwing error: Error) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(throwing: error)
    }
}
