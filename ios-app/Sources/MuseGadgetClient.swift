import Foundation

/// Reply delivered by Muse for one gadget turn.
struct GadgetReply {
    let messageID: String
    let text: String
    /// Irodori-synthesized audio (MP3) for `text`, when available.
    let audio: Data?
}

enum GadgetState {
    case unpaired
    case pairing
    case connected
    case thinking
    case speaking
    case failed(String)
}

/// Transport to Muse as a paired gadget.
///
/// TODO (main work item): Swift port of the Linux SDK subset —
/// community pairing v5 over BLE (pair once via the Xiaomi Muse app),
/// Noise XX session to the Muse VM, POST /chat/stream (send_voice),
/// /chat/subscribe reply following (MuseTurn rules), device-token storage
/// in Keychain. Synthesis transport (agent attachment vs device command)
/// is still to be decided; see docs/ARCHITECTURE.md.
protocol MuseGadgetClient: AnyObject {
    var state: GadgetState { get }
    var onStateChange: ((GadgetState) -> Void)? { get set }
    func pair(sdkToken: String) async throws
    func sendVoiceNote(wav: Data) async throws -> GadgetReply
    func sendText(_ text: String) async throws -> GadgetReply
}

final class StubGadgetClient: MuseGadgetClient {
    private(set) var state: GadgetState = .unpaired {
        didSet { onStateChange?(state) }
    }
    var onStateChange: ((GadgetState) -> Void)?

    func pair(sdkToken: String) async throws {
        throw NSError(domain: "IrodoriVoice", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "pairing not implemented yet"])
    }

    func sendVoiceNote(wav: Data) async throws -> GadgetReply {
        throw NSError(domain: "IrodoriVoice", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "transport not implemented yet"])
    }

    func sendText(_ text: String) async throws -> GadgetReply {
        throw NSError(domain: "IrodoriVoice", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "transport not implemented yet"])
    }
}
