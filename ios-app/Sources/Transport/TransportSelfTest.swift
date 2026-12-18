import CryptoKit
import Foundation

/// Offline self-tests for the transport primitives. Nothing here runs
/// automatically; call `TransportSelfTest.runAll()` from a debug UI or
/// a unit-test target. Each check returns a failure description, or
/// `nil` on success.
///
/// STATUS: written but NOT YET EXECUTED — this port was produced
/// without a Swift toolchain available. First build must run these.
/// The pairing vector is the public synthetic `community_app_gadget_v5`
/// entry of `tests/vectors/link_pairing_v5.json` (the variant this
/// client actually offers: community, `confirm_app`, `gadget-` node).
enum TransportSelfTest {
    static func runAll() -> [String] {
        [
            pairingVector(),
            bleFramingRoundTrip(),
            noiseLoopback(),
            noiseWireRoundTrip(),
            museTurnReplyExtraction(),
        ].compactMap { $0 }
    }

    /// Transcript, key schedule, session id, and the client-finished
    /// record decryption, byte for byte against the published vector.
    static func pairingVector() -> String? {
        do {
            let transcript = try PairingV5.buildTranscript(
                deviceID: "hatch-link:02:00:00:00:00:01",
                nodeID: "gadget-000001",
                mac: "02:00:00:00:00:01",
                firmwareVersion: "1.0.0",
                mobilePub: "BGsX0fLhLEJH-Lzm5WOkQPJ3A32BLeszoPShOUXYmMKWT-NC4v4af5uO5-tKfA-eFivOM1drMV7Oy7ZAaDe_UfU",
                devicePub: "BHzyexiNA09-ilI4AwS1GsPAiWnid_IbNaYLSPxHZpl4B3dVENuO0EApPZrGn3Qw27p9reY86YIpngS3nSJ4c9E",
                mobileNonce: "AAECAwQFBgcICQoLDA0ODw",
                deviceNonce: "EBESExQVFhcYGRobHB0eHw")
            let transcriptHash = Data(SHA256.hash(data: Data(transcript.utf8)))
            guard Base64URL.encode(transcriptHash) == "27SKEWpzZK00ZrQq6zUe1W2Idy3lOjJMFSKV6D4y2i4"
            else { return "pairing vector: transcript_hash mismatch" }

            guard let ecdh = Data(hexString:
                "7cf27b188d034f7e8a52380304b51ac3c08969e277f21b35a60b48fc47669978")
            else { return "pairing vector: bad hex fixture" }
            let keys = PairingV5.deriveSessionKeys(
                ecdhSecret: ecdh,
                mobileNonce: try Base64URL.decode("AAECAwQFBgcICQoLDA0ODw"),
                deviceNonce: try Base64URL.decode("EBESExQVFhcYGRobHB0eHw"),
                transcriptHash: transcriptHash)
            guard Base64URL.encode(keys.sessionID) == "nvTyapSqQyZdB05npJn8Hw"
            else { return "pairing vector: session_id mismatch" }
            let receiveKeyData = keys.receiveKey.withUnsafeBytes { Data($0) }
            let sendKeyData = keys.sendKey.withUnsafeBytes { Data($0) }
            guard receiveKeyData.hexString
                    == "e033245f7ea3e1100cd630157578d84a4bb1c45464d79d60e7da06e5f3d1e06e",
                  sendKeyData.hexString
                    == "65d2fb0eedf91d7c72527a97530fe96103ca85c4a3495bd944e74c31d548d8c2"
            else { return "pairing vector: directional keys mismatch" }

            // Decrypt the vector's client-finished record (m2d, counter 0).
            let ciphertext = try Base64URL.decode(
                "3M6fs3n6CsoKHYqTwICzefAmxtmWQpcxPDEscMbMsODAzADA")
            let tag = try Base64URL.decode("q9aJrjbfUkpsijVR5qLiaQ")
            let sealed = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: PairingV5.recordNonce(
                    direction: PairingV5.directionToDevice, counter: 0)),
                ciphertext: ciphertext, tag: tag)
            let plaintext = try AES.GCM.open(
                sealed, using: keys.receiveKey,
                authenticating: PairingV5.recordAAD(
                    sessionIDBase64URL: "nvTyapSqQyZdB05npJn8Hw",
                    direction: PairingV5.directionToDevice, counter: 0))
            guard String(data: plaintext, encoding: .utf8)
                    == "{\"action\":\"pairing_client_finished\"}"
            else { return "pairing vector: client_finished plaintext mismatch" }
            return nil
        } catch {
            return "pairing vector: threw \(error)"
        }
    }

    static func bleFramingRoundTrip() -> String? {
        do {
            let message = Data((0..<1000).map { UInt8($0 % 251) })
            let packets = try BLEFraming.encodeChunks(message, mtu: 185)
            let assembler = BLEChunkAssembler()
            var assembled: Data?
            for packet in packets {
                if let complete = assembler.feed(packet) { assembled = complete }
            }
            guard assembled == message else { return "BLE framing: round trip mismatch" }
            // Unchunked passthrough.
            guard assembler.feed(Data("hello".utf8)) == Data("hello".utf8)
            else { return "BLE framing: unchunked passthrough failed" }
            return nil
        } catch {
            return "BLE framing: threw \(error)"
        }
    }

    /// Full XX handshake against the in-process responder, then a
    /// transport request/response exchange through both NoiseTransports
    /// (response side hand-built, as the VM would).
    static func noiseLoopback() -> String? {
        do {
            let initiator = NoiseXXInitiator()
            let responder = NoiseXXResponder()
            try initiator.initialize()
            try responder.initialize()
            let message1 = try initiator.writeMessage1()
            let message2 = try responder.readMessage1AndWriteMessage2(message1)
            _ = try initiator.readMessage2(message2)
            let message3 = try initiator.writeMessage3()
            try responder.readMessage3(message3)
            guard initiator.handshakeHash == responder.handshakeHash
            else { return "Noise loopback: handshake hash mismatch" }
            let (initiatorSend, initiatorReceive) = try initiator.split()
            let (responderSend, responderReceive) = try responder.split()

            let client = NoiseTransport(send: initiatorSend, receive: initiatorReceive)
            let encrypted = try client.encryptHTTPRequest(
                method: "POST", path: "/chat/stream", body: Data("{}".utf8))
            // Server side: decrypt + reassemble + decode the envelope.
            var requestPayload: Data?
            let decoder = NoiseFrameDecoder()
            for frame in encrypted.frames {
                let plain = try responderReceive.decryptWithAD(Data(), ciphertext: frame)
                if let complete = try decoder.decode(plain) { requestPayload = complete }
            }
            guard let requestPayload else { return "Noise loopback: no request payload" }
            var reader = ProtoReader(requestPayload)
            var servicePayload: Data?
            while !reader.isAtEnd {
                let (field, wireType) = try reader.readKey()
                if field == 2 {
                    servicePayload = try reader.readDelimitedField(
                        wireType: wireType, name: "ServiceRequest.payload")
                } else {
                    try reader.skipField(wireType: wireType)
                }
            }
            guard let servicePayload,
                  let requestFrame = try? NoiseEnvelope.decodeServiceFrame(servicePayload),
                  requestFrame.streamID == encrypted.streamID
            else { return "Noise loopback: request frame mismatch" }

            // Server reply: ServiceResponse(ServiceFrame(response)).
            let responseFrame = ServiceFrame(
                streamID: encrypted.streamID,
                value: .response(ApplicationResponse(
                    status: 200, body: Data("{\"ok\":true}".utf8), endBody: true)))
            let responseBytes = Proto.bytesField(
                1, NoiseEnvelope.encodeServiceFrame(responseFrame))
            for protoFrame in try NoiseFraming.encodeFrames(responseBytes) {
                let ciphertext = try responderSend.encryptWithAD(Data(), plaintext: protoFrame)
                if let decoded = try client.decryptFrame(ciphertext) {
                    guard case .response(let response) = decoded.value,
                          response.status == 200, response.endBody
                    else { return "Noise loopback: response mismatch" }
                    return nil
                }
            }
            return "Noise loopback: response never completed"
        } catch {
            return "Noise loopback: threw \(error)"
        }
    }

    static func noiseWireRoundTrip() -> String? {
        do {
            // Chunked framing above 64 KiB.
            let big = Data(repeating: 0xAB, count: 200_000)
            let frames = try NoiseFraming.encodeFrames(big)
            let decoder = NoiseFrameDecoder()
            var joined: Data?
            for frame in frames.reversed() { // out of order must still assemble
                if let complete = try decoder.decode(frame) { joined = complete }
            }
            guard joined == big else { return "Noise framing: chunk assembly mismatch" }
            return nil
        } catch {
            return "Noise framing: threw \(error)"
        }
    }

    /// Minimal MuseTurn path: ack, streamed delta, final row.
    static func museTurnReplyExtraction() -> String? {
        do {
            let turn = MuseTurn()
            _ = try turn.acknowledge(.object([
                "message_id": .string("user-1"),
                "session_id": .string("chat-1"),
            ]))
            _ = try turn.feed(.object([
                "type": .string("event"),
                "event": .string("delta.text_append"),
                "payload": .object([
                    "session_id": .string("chat-1"),
                    "message_id": .string("assistant-1"),
                    "parent_message_id": .string("user-1"),
                    "text": .string("hel"),
                ]),
            ]))
            _ = try turn.feed(.object([
                "type": .string("event"),
                "event": .string("message.assistant"),
                "payload": .object([
                    "session_id": .string("chat-1"),
                    "message_id": .string("assistant-msg-assistant-1"),
                    "parent_message_id": .string("user-1"),
                    "display_text": .string("hello"),
                ]),
            ]))
            guard turn.replies.count == 1,
                  turn.replies.first?.text == "hello",
                  turn.replies.first?.done == true,
                  turn.replies.first?.bound == true
            else { return "MuseTurn: reply extraction mismatch \(turn.replies)" }
            return nil
        } catch {
            return "MuseTurn: threw \(error)"
        }
    }
}
