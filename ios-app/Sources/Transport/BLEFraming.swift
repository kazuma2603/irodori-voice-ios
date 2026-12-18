import Foundation

/// Chunked framing for messages larger than one BLE packet
/// (`ble_framing.py`). Both directions use the same frame: `0xFE`, chunk
/// index, total chunks, then a payload fragment. A write or notification
/// that does not start with `0xFE` is a complete, unchunked message.
enum BLEFraming {
    static let chunkMagic: UInt8 = 0xFE
    static let headerBytes = 3
    static let maxPacketBytes = 160
    static let maxChunks = 255
    static let maxMessageBytes = 8192
    static let defaultATTMTU = 23
    /// Pause between notifications when sending a chunked message.
    static let chunkStaggerSeconds: TimeInterval = 0.05

    /// Split `data` into framed packets that fit one notification at `mtu`.
    /// Note this always frames, even a one-chunk message, exactly like the
    /// Python `encode_chunks`.
    static func encodeChunks(_ data: Data, mtu: Int = defaultATTMTU) throws -> [Data] {
        let notifyMax = min(mtu > 3 ? mtu - 3 : 20, maxPacketBytes)
        let usable = notifyMax - headerBytes
        guard usable > 0 else { throw TransportError.invalidResponse("BLE MTU too small") }
        var fragments: [Data] = []
        if data.isEmpty {
            fragments = [Data()]
        } else {
            var offset = 0
            while offset < data.count {
                let end = min(offset + usable, data.count)
                fragments.append(data.subdata(in: offset..<end))
                offset = end
            }
        }
        guard fragments.count <= maxChunks else {
            throw TransportError.invalidResponse(
                "message needs \(fragments.count) chunks (max \(maxChunks))")
        }
        let total = UInt8(fragments.count)
        return fragments.enumerated().map { index, fragment in
            var packet = Data([chunkMagic, UInt8(index), total])
            packet.append(fragment)
            return packet
        }
    }
}

/// Reassemble chunked writes, strictly in order (`ChunkAssembler`).
/// Index 0, or a change in the total, starts a new message. An
/// out-of-order chunk or an oversize message discards what has been
/// collected.
final class BLEChunkAssembler {
    private let maxBytes: Int
    private var buffer = Data()
    private var total = 0
    private var next = 0

    init(maxBytes: Int = BLEFraming.maxMessageBytes) {
        self.maxBytes = maxBytes
    }

    func reset() {
        buffer = Data()
        total = 0
        next = 0
    }

    /// Add one write; returns a complete message once one is available.
    func feed(_ packet: Data) -> Data? {
        guard packet.count >= BLEFraming.headerBytes,
              packet[packet.startIndex] == BLEFraming.chunkMagic
        else { return packet }
        let bytes = [UInt8](packet)
        let index = Int(bytes[1])
        let totalChunks = Int(bytes[2])
        let fragment = packet.subdata(in: (packet.startIndex + BLEFraming.headerBytes)..<packet.endIndex)
        if totalChunks == 0 {
            reset()
            return nil
        }
        if index == 0 || totalChunks != total {
            reset()
            total = totalChunks
        }
        if index != next || index >= total {
            reset()
            return nil
        }
        if buffer.count + fragment.count > maxBytes {
            reset()
            return nil
        }
        buffer.append(fragment)
        next = index + 1
        if next < total { return nil }
        let message = buffer
        reset()
        return message
    }
}
