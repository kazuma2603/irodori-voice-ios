import CoreBluetooth
import Foundation

/// BLE GATT peripheral for Muse Gadget setup (`ble_server.py` on BlueZ).
///
/// Advertises the setup service and exposes two characteristics: RX (the
/// phone writes commands) and TX (the device notifies responses).
///
/// iOS platform limits, versus the BlueZ reference:
/// - Peripheral advertising data is restricted to the local name and
///   service UUIDs. The manufacturer-data paired flag (company 0xFFFF,
///   one flags byte) that the reference advertises **cannot be sent**
///   from iOS. Whether the Muse app still discovers and pairs a device
///   without it is UNVERIFIED (see docs/TRANSPORT-STATUS.md).
/// - There is no explicit central-disconnect callback; unsubscribe from
///   TX is used as the disconnect signal, which is approximate.
/// - The advertised name may be truncated or moved to the scan response
///   by iOS; `MuseGadgetXXXXXX` is short enough to normally fit.
final class BLESetupPeripheral: NSObject, @unchecked Sendable {
    static let serviceUUID = CBUUID(string: "7fdd3d1c-38ea-46cf-8b46-314ecf5f240c")
    static let rxUUID = CBUUID(string: "4d593029-28a2-4a6e-a1f0-3c2d5e8f9b01")
    static let txUUID = CBUUID(string: "d75dc4ca-7b2b-4e9c-8f0a-1d2e3f4a5b6c")
    /// Manufacturer-data company id of the paired flag. Not sendable from
    /// iOS peripheral advertising; kept here to document the gap.
    static let pairedFlagCompanyID: UInt16 = 0xFFFF

    /// Called with each complete (reassembled) setup message.
    var onMessage: ((Data) -> Void)?
    /// Called when the central unsubscribes (approximate disconnect).
    var onDisconnect: (() -> Void)?
    /// Called once advertising has started, or with the reason it cannot.
    var onOpen: ((Result<Void, TransportError>) -> Void)?

    private let localName: String
    private let queue = DispatchQueue(label: "irodori.ble-setup")
    private var manager: CBPeripheralManager?
    private var txCharacteristic: CBMutableCharacteristic?
    private var assembler = BLEChunkAssembler()
    /// Until a central reports its update length, assume one large enough
    /// for full 160-byte packets, as the reference does.
    private var mtu = BLEFraming.maxPacketBytes + 3
    private var pendingPackets: [Data] = []
    private var opened = false
    private var stopped = false

    init(localName: String) {
        self.localName = localName
        super.init()
    }

    /// Create the peripheral manager; `onOpen` fires when advertising
    /// starts or Bluetooth turns out to be unavailable/unauthorized.
    /// Requires NSBluetoothAlwaysUsageDescription in Info.plist.
    func open() {
        queue.async {
            self.manager = CBPeripheralManager(delegate: self, queue: self.queue)
        }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.manager?.stopAdvertising()
            self.manager?.removeAllServices()
            self.pendingPackets = []
        }
    }

    /// Send one setup message, chunk-framed for the negotiated MTU and
    /// paced like the reference (50 ms stagger between notifications).
    func sendMessage(_ data: Data) {
        queue.async {
            guard let packets = try? BLEFraming.encodeChunks(data, mtu: self.mtu) else {
                return
            }
            self.pendingPackets.append(contentsOf: packets)
            self.drainPackets()
        }
    }

    /// Disconnect after a delay, giving the phone time to read the last
    /// status. iOS gives a peripheral no way to drop a central, so this
    /// only stops advertising and removes the service; the app is
    /// expected to disconnect itself after `auth_ok`.
    func disconnect(delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.manager?.stopAdvertising()
            self?.manager?.removeAllServices()
        }
    }

    // MARK: Internals (queue)

    private func drainPackets() {
        guard let manager, let txCharacteristic else { return }
        while let packet = pendingPackets.first {
            let accepted = manager.updateValue(
                packet, for: txCharacteristic, onSubscribedCentrals: nil)
            if !accepted {
                // Transmit queue full; peripheralManagerIsReady resumes us.
                return
            }
            pendingPackets.removeFirst()
            if !pendingPackets.isEmpty {
                // Pace chunked notifications; re-enter after the stagger.
                queue.asyncAfter(deadline: .now() + BLEFraming.chunkStaggerSeconds) { [weak self] in
                    self?.drainPackets()
                }
                return
            }
        }
    }

    private func failOpen(_ error: TransportError) {
        guard !opened else { return }
        opened = true
        onOpen?(.failure(error))
    }
}

extension BLESetupPeripheral: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn:
            let rx = CBMutableCharacteristic(
                type: Self.rxUUID,
                properties: [.write, .writeWithoutResponse],
                value: nil,
                permissions: [.writeable])
            let tx = CBMutableCharacteristic(
                type: Self.txUUID,
                properties: [.read, .notify],
                value: nil,
                permissions: [.readable])
            txCharacteristic = tx
            let service = CBMutableService(type: Self.serviceUUID, primary: true)
            service.characteristics = [rx, tx]
            peripheral.add(service)
        case .poweredOff:
            failOpen(.bluetoothUnavailable("Bluetooth is turned off"))
        case .unauthorized:
            failOpen(.bluetoothUnavailable("Bluetooth permission not granted"))
        case .unsupported:
            failOpen(.bluetoothUnavailable("Bluetooth LE is not supported on this device"))
        case .resetting, .unknown:
            break // wait for a settled state
        @unknown default:
            break
        }
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        didAdd service: CBMutableService, error: Error?
    ) {
        if let error {
            failOpen(.bluetoothUnavailable("GATT service registration failed: \(error.localizedDescription)"))
            return
        }
        guard !stopped else { return }
        // NOTE: no manufacturer data can be included here on iOS; see the
        // class comment. Local name + service UUID is all we can offer.
        peripheral.startAdvertising([
            CBAdvertisementDataLocalNameKey: localName,
            CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID],
        ])
    }

    func peripheralManagerDidStartAdvertising(
        _ peripheral: CBPeripheralManager, error: Error?
    ) {
        if let error {
            failOpen(.bluetoothUnavailable("advertising failed: \(error.localizedDescription)"))
            return
        }
        guard !opened else { return }
        opened = true
        onOpen?(.success(()))
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        didReceiveWrite requests: [CBATTRequest]
    ) {
        for request in requests {
            mtu = request.central.maximumUpdateValueLength + 3
            if let value = request.value, let message = assembler.feed(value) {
                onMessage?(message)
            }
        }
        // Answer the first request that expects a response, as CoreBluetooth
        // requires; write-without-response requests carry no response need.
        if let first = requests.first {
            peripheral.respond(to: first, withResult: .success)
        }
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        didReceiveRead request: CBATTRequest
    ) {
        // TX is notify-driven; reads return the last value (empty here).
        request.value = Data()
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral, didSubscribeTo characteristic: CBCharacteristic
    ) {
        mtu = central.maximumUpdateValueLength + 3
        drainPackets()
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic
    ) {
        assembler.reset()
        mtu = BLEFraming.maxPacketBytes + 3
        onDisconnect?()
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        drainPackets()
    }
}
