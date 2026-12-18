import SwiftUI

struct ContentView: View {
    @StateObject private var model = VoiceViewModel()
    @State private var showPairing = false

    var body: some View {
        VStack(spacing: 24) {
            // Avatar: replace with the adopted character image asset.
            Image(systemName: "person.crop.circle")
                .resizable()
                .frame(width: 220, height: 220)
                .scaleEffect(model.isSpeaking ? 1.03 : 1.0)
                .animation(.easeInOut(duration: 0.4), value: model.isSpeaking)

            Text(model.replyText.isEmpty ? "…" : model.replyText)
                .font(.body)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            Text(model.statusText)
                .font(.caption)
                .foregroundStyle(.secondary)

            Button {
                model.toggleTalk()
            } label: {
                Label(model.isRecording ? "離して送信" : "押して話す",
                      systemImage: model.isRecording ? "stop.circle.fill" : "mic.circle.fill")
                    .font(.title3)
                    .padding()
            }
            .buttonStyle(.borderedProminent)
            .disabled(!model.isPaired)

            Button(model.isPaired ? "再ペアリング" : "ペアリング") {
                showPairing = true
            }
            .font(.footnote)
        }
        .padding()
        .sheet(isPresented: $showPairing) {
            PairingView(model: model)
        }
    }
}

/// SDK token entry + BLE pairing window. The token goes only into
/// Keychain (via the transport client); it is never logged or sent
/// anywhere except the pairing flow itself. Pair from the Muse app
/// on the *other* phone (Xiaomi): Settings > Devices > Developer
/// mode > Allow community devices.
struct PairingView: View {
    @ObservedObject var model: VoiceViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var sdkToken = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("SDKトークン") {
                    SecureField("mgst_…", text: $sdkToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text("gadgets.muse.ai で発行したトークンを貼ってください。端末のKeychainにだけ保存されます。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section {
                    Button("ペアリング開始（最大10分）") {
                        model.startPairing(sdkToken: sdkToken)
                        sdkToken = ""
                        dismiss()
                    }
                    .disabled(sdkToken.isEmpty || model.isPairing)
                }
                Section("手順") {
                    Text("1. この画面でペアリング開始\n2. Xiaomi側のMuseアプリで 設定 > デバイス > Developer mode > Allow community devices\n3. 一覧の MuseGadget… を選んで承認")
                        .font(.caption)
                }
            }
            .navigationTitle("ペアリング")
        }
    }
}

@MainActor
final class VoiceViewModel: ObservableObject {
    @Published var replyText = ""
    @Published var statusText = "未ペアリング"
    @Published var isRecording = false
    @Published var isSpeaking = false
    @Published var isPaired = false
    @Published var isPairing = false

    private let client = GadgetTransportClient()
    private let recorder = Recorder()
    private let player = VoicePlayer()

    init() {
        isPaired = client.isPaired
        statusText = isPaired ? "ペアリング済み" : "未ペアリング"
        client.onStateChange = { [weak self] state in
            Task { @MainActor in self?.apply(state) }
        }
    }

    private func apply(_ state: GadgetState) {
        switch state {
        case .unpaired:
            isPaired = false
            statusText = "未ペアリング"
        case .pairing:
            isPairing = true
            statusText = "ペアリング待機中…（Xiaomi側で承認）"
        case .connected:
            isPaired = true
            isPairing = false
            statusText = "接続中"
        case .thinking:
            statusText = "考え中…"
        case .speaking:
            statusText = "再生中"
        case .failed(let message):
            isPairing = false
            statusText = "エラー: \(message)"
        }
    }

    func startPairing(sdkToken: String) {
        isPairing = true
        statusText = "ペアリング待機中…（Xiaomi側で承認）"
        Task {
            do {
                try await client.pair(sdkToken: sdkToken, force: client.isPaired)
                isPaired = true
                statusText = "ペアリング完了"
            } catch {
                statusText = "ペアリング失敗: \(error.localizedDescription)"
            }
            isPairing = false
        }
    }

    func toggleTalk() {
        if isRecording {
            isRecording = false
            guard let wav = recorder.stop() else { return }
            statusText = "考え中…"
            Task {
                do {
                    let reply = try await client.sendVoiceNote(wav: wav)
                    replyText = reply.text
                    if let audio = reply.audio {
                        isSpeaking = true
                        try player.play(mp3: audio) { [weak self] in
                            Task { @MainActor in self?.isSpeaking = false }
                        }
                    }
                    statusText = "接続中"
                } catch {
                    statusText = "エラー: \(error.localizedDescription)"
                }
            }
        } else {
            do {
                try recorder.start()
                isRecording = true
                statusText = "録音中…"
            } catch {
                statusText = "マイクエラー: \(error.localizedDescription)"
            }
        }
    }
}
