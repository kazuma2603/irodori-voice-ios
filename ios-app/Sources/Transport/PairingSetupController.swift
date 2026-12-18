import Foundation

/// Credentials carried by `provision_v2` (see `pair.py:Credentials` use
/// and protocols/README.md "Gadget setup over Muse Link").
struct ProvisionCredentials {
    var accessToken: String
    var refreshToken: String
    var tokenType: String
    var username: String
    var apiURL: String
    var apiURLv2: String
    var noiseHost: String
    var preferredVMID: String
    var ssid: String
    var password: String
}

/// Setup commands behind the GATT characteristics: plaintext
/// `get_device_info` / `pairing_client_hello`, then encrypted records
/// (`pairing_client_finished`, `wifi_scan`, `provision_v2`) answered with
/// encrypted statuses.
///
/// ⚠️ UNVERIFIED DISPATCH SHAPES: the reference dispatch layer
/// (`ble_setup.py`) was outside the sources read for this port. The
/// shapes below are inferred from `pairing.py` (exact), `pair.py`
/// (credential fields, `auth_failed`/`error_storage`), and
/// protocols/README.md (`device_info` fields, `provision_v2` fields,
/// `wifi_scan_result`, `auth_ok`). Every inferred shape is marked
/// `ASSUMED` and isolated in this file so it can be corrected in one
/// place once checked against the real app or `ble_setup.py`.
/// See docs/TRANSPORT-STATUS.md.
final class PairingSetupController: @unchecked Sendable {
    /// How this device describes its Wi-Fi needs in `device_info`.
    /// The iPhone is already online and needs the endpoints
    /// (`username`/`api_url_v2`/`noise_host`) stored, so it declares
    /// `wifi: "optional"` and treats provisioning as token-only,
    /// ignoring any SSID the app sends (as the Linux client does).
    /// ASSUMED: that the app then sends the endpoints and accepts a
    /// token-only `provision_v2` for a `confirm_app`/`hatch_link`
    /// device. The Linux client instead offers one open network named
    /// "the current connection" in `wifi_scan` and ignores the SSID it
    /// gets back; `wifiScanResult` below mirrors that offer as well.
    static let wifiMode = "optional"

    private let pairing: PairingSession
    private let identity: DeviceIdentity
    private let firmwareVersion: String
    private let transport: BLESetupPeripheral
    private let api: MuseAPIClient
    private let keychain: KeychainStore
    private let sdkToken: String?
    private let onComplete: () -> Void

    private let queue = DispatchQueue(label: "irodori.pairing-setup")
    private var finished = false

    init(pairing: PairingSession, identity: DeviceIdentity, firmwareVersion: String,
         transport: BLESetupPeripheral, api: MuseAPIClient, keychain: KeychainStore,
         sdkToken: String?, onComplete: @escaping () -> Void) {
        self.pairing = pairing
        self.identity = identity
        self.firmwareVersion = firmwareVersion
        self.transport = transport
        self.api = api
        self.keychain = keychain
        self.sdkToken = sdkToken
        self.onComplete = onComplete
    }

    /// One complete setup message from the BLE layer.
    func onMessage(_ data: Data) {
        queue.async { [weak self] in
            self?.handle(data)
        }
    }

    func onDisconnect() {
        // A dropped connection abandons any unconfirmed session; the
        // app may reconnect and start a new hello. (Reference behaviour
        // for a confirmed/provisioning session is in the unread
        // dispatch layer; resetting only an unconfirmed one is the
        // conservative choice.)
        queue.async { [weak self] in
            guard let self, !self.pairing.confirmed else { return }
            self.pairing.reset()
        }
    }

    // MARK: Dispatch (queue)

    private func handle(_ data: Data) {
        guard let message = try? JSONValue.parse(data),
              message.objectValue != nil
        else { return }

        // Plaintext commands. ASSUMED envelope: {"action": ...}.
        // `pairing_encrypted` records are identified by their exact
        // "type" field from pairing.py.
        if message.string("type") == "pairing_encrypted" {
            handleEncrypted(message)
            return
        }
        switch message.string("action") {
        case "get_device_info":
            // Answered at any time, without waiting on the network:
            // the app gives up after about 3 s. This phone is online
            // by construction (it will hold the Noise session itself).
            sendJSON(deviceInfoMessage())
        case "pairing_client_hello":
            do {
                sendJSON(try pairing.handleHello(message))
            } catch let error as TransportError {
                sendJSON(statusMessage(error.errorDescription ?? PairingV5.errorInvalidHello))
            } catch {
                sendJSON(statusMessage(PairingV5.errorInvalidHello))
            }
        default:
            // Unknown plaintext action: ASSUMED error shape. The
            // reference may instead ignore it; do not invent success.
            sendJSON(statusMessage("error_unknown_action"))
        }
    }

    private func handleEncrypted(_ envelope: JSONValue) {
        let plaintext: String
        do {
            plaintext = try pairing.decrypt(envelope)
        } catch {
            sendJSON(statusMessage(PairingV5.errorDecrypt))
            return
        }
        guard let command = try? JSONValue.parse(Data(plaintext.utf8)) else {
            return
        }
        switch command.string("action") {
        case "pairing_client_finished":
            let generation = pairing.handleClientFinished(command)
            if generation != 0 {
                // confirm_app: the app already collected consent, so
                // this confirms directly. Carries sdk_token if present.
                if let record = pairing.encryptStatus("pairing_confirmed", generation: generation) {
                    sendJSON(record)
                }
            }
        case "wifi_scan":
            // ASSUMED shape. Mirrors the Linux offer: one open network,
            // "the current connection"; the SSID the app sends back in
            // provision_v2 is ignored.
            let result: JSONValue = .object([
                "type": .string("wifi_scan_result"),
                "networks": .array([
                    .object([
                        "ssid": .string("the current connection"),
                        "secure": .bool(false),
                    ]),
                ]),
            ])
            if let plaintext = try? result.serializedString(),
               let record = pairing.encryptJSON(plaintext) {
                sendJSON(record)
            }
        case "provision_v2":
            provision(command)
        default:
            if let record = pairing.encryptStatus("error_unknown_action") {
                sendJSON(record)
            }
        }
    }

    // MARK: Provisioning

    private func provision(_ command: JSONValue) {
        guard let credentials = Self.parseCredentials(command) else {
            // ASSUMED status for a malformed provision_v2.
            if let record = pairing.encryptStatus("error_invalid_provision") {
                sendJSON(record)
            }
            return
        }
        let generation = pairing.markProvisioning()
        guard generation != 0 else {
            if let record = pairing.encryptStatus("error_pairing_confirm_required") {
                sendJSON(record)
            }
            return
        }
        // Verify off-queue: fetch_vms with the provisioned token, as
        // pair.py does before saving anything.
        Task { [weak self] in
            guard let self else { return }
            let root = MuseAPIClient.apiRoot(apiURLv2: credentials.apiURLv2)
            let (vms, _) = await self.api.fetchVMs(
                accessToken: credentials.accessToken, root: root)
            self.queue.async {
                self.finishProvisioning(
                    credentials: credentials, generation: generation, verified: !vms.isEmpty)
            }
        }
    }

    private func finishProvisioning(
        credentials: ProvisionCredentials, generation: Int, verified: Bool
    ) {
        guard verified else {
            if let record = pairing.encryptStatus("auth_failed", generation: generation) {
                sendJSON(record)
            }
            return
        }
        let record = PairingRecord(
            accessToken: credentials.accessToken,
            refreshToken: credentials.refreshToken,
            tokenType: credentials.tokenType,
            username: credentials.username,
            apiURL: credentials.apiURL.hasPrefix("https://") ? credentials.apiURL : "",
            apiURLv2: credentials.apiURLv2.hasPrefix("https://") ? credentials.apiURLv2 : "",
            noiseHost: credentials.noiseHost,
            accessTokenSavedAt: Int(Date().timeIntervalSince1970),
            nodeID: identity.setupNodeID,
            preferredVMID: credentials.preferredVMID.isEmpty ? nil : credentials.preferredVMID)
        // Commit under the pairing lock: only local persistence inside.
        let committed = pairing.commitProvisioning(generation: generation) {
            do {
                try keychain.savePairing(record)
                if let sdkToken {
                    try keychain.saveSDKToken(sdkToken)
                }
                return true
            } catch {
                return false
            }
        }
        guard committed else {
            if let status = pairing.encryptStatus("error_storage", generation: generation) {
                sendJSON(status)
            }
            return
        }
        if let status = pairing.encryptStatus("auth_ok", generation: generation) {
            sendJSON(status)
        }
        if !finished {
            finished = true
            onComplete()
        }
    }

    static func parseCredentials(_ command: JSONValue) -> ProvisionCredentials? {
        guard let accessToken = command.string("access_token"), !accessToken.isEmpty,
              let refreshToken = command.string("refresh_token"), !refreshToken.isEmpty,
              command.string("token_type") == "device"
        else { return nil }
        return ProvisionCredentials(
            accessToken: accessToken,
            refreshToken: refreshToken,
            tokenType: "device",
            username: command.string("username") ?? "",
            apiURL: command.string("api_url") ?? "",
            apiURLv2: command.string("api_url_v2") ?? "",
            noiseHost: command.string("noise_host") ?? "",
            preferredVMID: command.string("preferred_vm_id") ?? "",
            ssid: command.string("ssid") ?? "",
            password: command.string("password") ?? "")
    }

    // MARK: Messages

    /// ASSUMED envelope: flat fields with `"type": "device_info"`.
    /// Pairing fields are exact (pairing.py `device_info`); `node_id`,
    /// `firmware_version`, `network_ready`, and `wifi` are inferred
    /// from pair.py/protocols (the app reads the node id from here).
    private func deviceInfoMessage() -> JSONValue {
        var fields = pairing.deviceInfo()
        fields["type"] = .string("device_info")
        fields["node_id"] = .string(identity.setupNodeID)
        fields["firmware_version"] = .string(firmwareVersion)
        fields["network_ready"] = .bool(true)
        fields["wifi"] = .string(Self.wifiMode)
        return .object(fields)
    }

    private func statusMessage(_ status: String) -> JSONValue {
        .object(["type": .string("status"), "status": .string(status)])
    }

    private func sendJSON(_ message: JSONValue) {
        guard let data = try? message.serializedData() else { return }
        transport.sendMessage(data)
    }
}
