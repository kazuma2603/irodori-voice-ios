# Swift transport status

Swift port of the Linux SDK subset needed by the iPhone app:
community pairing v5 over BLE, Noise XX session to the Muse VM,
`POST /chat/stream` (`send_voice`/`send_text`), `/chat/subscribe`
reply following, device-token storage in Keychain.

Code: `ios-app/Sources/Transport/`. This document is the honest
ledger of what is implemented from specification, what is assumed,
and what is not done. **Nothing here has been compiled or run yet**:
the port was written without a Swift toolchain available, and the
repo has no Xcode project yet. `TransportSelfTest.runAll()` is the
first thing to execute on first build.

Sources read (text only, nothing executed): `linux/src/musegadget/`
`pairing.py`, `pair.py`, `ble_framing.py`, `ble_server.py`,
`identity.py`, `link_client.py`, `muse_api.py`, `muse_turn.py`,
`noise/` (all files), `linux/tests/vectors/link_pairing_v5.json`,
and `protocols/` (mainly `README.md` setup section and `DEVICE.md`).
Not read, by assignment scope: `ble_setup.py` (setup dispatch),
`config.py`, `service.py` (reconnect/rotation), `server_hosts.py`
(host allowlist), `streaming.py`, `device_guide.py`, `tls.py`.
Several gaps below trace directly to those exclusions.

## Implemented from specification

### Identity (`KeychainStore.swift`, from `identity.py`)
Random locally-administered MAC-shaped identity, generated once,
kept across unpairing. `node_id = gadget-<last 6 hex, lowercase>`
for a new pairing; a stored pairing's node id is never renamed.
`device_id = hatch-link:<mac>`, BLE name `MuseGadget<XXXXXX>`.
Identity, pairing record, and SDK token are Keychain generic
passwords, `AfterFirstUnlockThisDeviceOnly`. Pairing record fields
mirror `pair.py:_verify_and_save`.

### Pairing v5 crypto (`PairingV5.swift`, from `pairing.py`)
Community mode only: `pairing_auth="none"`, epoch 0,
`pairing_policy="confirm_app"`, model `hatch_link`, suite
`p256-hkdf-sha256-aes-gcm-v1`. Canonical transcript (18 lines),
P-256 ECDH (CryptoKit), HKDF-SHA256 key schedule
(salt = SHA256(mobile_nonce‖device_nonce‖transcript_hash),
info `hatch-link ble setup v1`, directional expand infos
`mobile->device`/`device->mobile`), session id derivation,
AES-256-GCM records with nonce `direction‖0‖0‖0‖counter_u64be` and
AAD `hatch-link ble setup v1|<session_id>|m2d|d2m|<counter>`.
Strict counter/base64url parsing, replay rejection, session
clearing on any decrypt failure, generation tokens, and the
60 s / 120 s / 120 s deadlines all mirror the reference.
`pairing_ready` fields and the encrypted `pairing_confirmed`
status (with `sdk_token` when present) are byte-level from
`pairing.py`. Self-test checks transcript hash, both directional
keys, session id, and client-finished decryption against the
public `community_app_gadget_v5` vector.

### BLE framing + peripheral (`BLEFraming.swift`, `BLEPeripheral.swift`)
Chunk framing `0xFE, index, total, fragment`, max packet 160,
max 255 chunks, max message 8192, strict in-order reassembly
(`ble_framing.py`). GATT service `7fdd3d1c-…`, RX `4d593029-…`
(write/write-without-response), TX `d75dc4ca-…` (read/notify),
advertising local name + service UUID, 50 ms chunk stagger,
notify backpressure via `peripheralManagerIsReady`, MTU from
`central.maximumUpdateValueLength + 3` (assumed 163 before that).

### Muse device API (`MuseAPIClient.swift`, from `muse_api.py`)
`GET /fetch_vms` (Bearer device token, `X-API-Version: 1.0.0`,
`vm_list` parsing, `vm_ws_url`/`vm_url`, `vm_auth_token`),
`vm_session_id` derivation (vm_id, else first host label),
`POST /device_token/refresh` (`Bearer hatch_refresh:<raw>`,
prefix de-duplication, `device_id` body, optional `sdk_token`,
`payload` unwrapping, `may_have_rotated` rule), `POST /vm/wake`
with Retry-After parsing (delta-seconds and HTTP-date).
Token-carrying requests follow ≤5 redirects, same-origin only,
POST only on 307/308.

### Noise (`NoiseXX.swift`, `NoiseWire.swift`, from `noise/`)
`Noise_XX_25519_AESGCM_SHA256`, empty prologue/payloads, initiator
state machine with phase checks, low-order X25519 rejection,
CipherState with monotonic nonce (`0‖0‖0‖0‖counter_u64be`),
poison-on-failure, split. Protobuf envelope field numbers,
service types (daemon 0 … gadget 6), reset codes, transport
framing (65489-byte chunks, random chunk id, ≤256 chunks,
≤16 pending assemblies, 16 MiB assembly cap, 60 s TTL,
poison-on-error). A responder is included for loopback self-test
only, as in the reference.

### Link session (`LinkSession.swift`, from `link_client.py`)
`wss://<noise_host>/v1/noise?vm_id=<id>` with per-VM Bearer,
20 s handshake timeout, binary-only handshake frames, control
stream `POST /api/gadget/control` on the gadget service,
`link.register` (node/display/platform/version/`device_family:
"gadget"`/model/metadata/`commands_v2`), u32-LE length-prefixed
control JSON, registration ACK handling, `link.unpaired`,
`link.invoke` → `link.result`, `device.guide` answer,
`GET /api/gadget/me` muse-name read. `send_chat` / `send_voice`
(WAV ≤2 MiB, base64 file item, text item first) / `send_image`
bodies and headers (`x-request-id`, `x-app-id: musegadget`) match
the reference. Buffered requests with >64 KiB body chunking
(16 KiB), 1 MiB response cap, stream reset on abandonment.
`/chat/subscribe` NDJSON (256 KiB event cap, only `type:"event"`
yielded), `open_side_chat` existence check, TTS stream with
`/api/voice/tts-stream` → `/voice/tts-stream` 404 fallback.
Encryption happens under a send lock so nonces cannot reorder;
send failure poisons the session.

### Reply following (`MuseTurn.swift`, from `muse_turn.py`)
Faithful port: held pre-ack events (≤64, ≤64 KiB pending text),
ack binding (`message_id`/`reply_to_message_id`, owns-chat thread
confirmation), follow-up binding, status/message event handling,
parent-chain binding, self-parent pieces, ignored messages,
`assistant-msg-` canonical id unification, final-text rules
(`display_text` > own transcript row > non-empty `content`;
empty means emptied on purpose; commentary never counts;
`display_text_ready:false` drafts), control-character stripping,
`complete`/`settled` timing (3 s quiet, 30 s follow-up, 1 s
empty-reply grace), `ReplayScope` retirement. Size bounds
(32 messages, 64 KiB text, 512-byte ids) preserved.

### Client glue (`GadgetTransportClient.swift`)
`MuseGadgetClient` conformance: `pair(sdkToken:)` opens a 600 s
BLE setup window; `connect()` fetches VMs, selects preferred →
default → first, opens and registers a session, wakes the VM on
unreachable and asks the caller to retry; `sendVoiceNote` /
`sendText` subscribe first, send, acknowledge, and poll the turn
to `settled`/`complete` (300 s cap). Replies are text-only
(`audio == nil`); irodori synthesis transport is still undecided
(see ARCHITECTURE.md) and out of this layer's scope.

## Assumed — inferred shapes, not verified

These are isolated and marked `ASSUMED` in code. Each needs one
check against the real Muse app or `ble_setup.py`:

1. **Setup dispatch envelope** (`PairingSetupController.swift`):
   plaintext commands as `{"action":"get_device_info"}` and
   `{"action":"pairing_client_hello", …hello fields…}`; encrypted
   commands as `{"action":"wifi_scan"}` /
   `{"action":"provision_v2", …}`. Only `pairing_client_finished`
   (exact dict), `pairing_ready`, `pairing_encrypted`, and status
   records are known exactly.
2. **`device_info` response shape**: flat fields with
   `"type":"device_info"`, pairing fields exact, plus inferred
   `node_id`, `firmware_version`, `network_ready:true`,
   `wifi:"optional"`. Whether the app accepts `wifi:"optional"`
   from a `confirm_app`/`hatch_link` device, and then sends the
   endpoints (`username`/`api_url_v2`/`noise_host`) with a
   token-only `provision_v2`, is unknown. The Linux client instead
   offers a fake open network in `wifi_scan` and ignores the SSID
   it gets back; this port does both (declares optional *and*
   offers "the current connection"), which may be wrong in either
   direction.
3. **`wifi_scan_result` shape**: `{"type":"wifi_scan_result",
   "networks":[{"ssid":"the current connection","secure":false}]}`.
   Only the type name and the `secure` field are documented.
4. **Error status strings** for unknown actions / malformed
   provisioning (`error_unknown_action`, `error_invalid_provision`)
   are invented placeholders; `auth_failed`, `error_storage`,
   `auth_ok`, `error_pairing_confirm_required`,
   `error_pairing_invalid_hello`, `error_pairing_decrypt` are from
   the sources. Plaintext error envelope `{"type":"status",…}` is
   also assumed.
5. **`platform:"ios"`** in `link.register` (reference sends
   `"linux"`; DEVICE.md does not enumerate platform values).
   `model_id:"irodori-iphone"` / `model_name:"Irodori iPhone"`
   follow DEVICE.md rules (no reserved `muse-` prefix) but are
   this app's own choice.
6. **Voice note with `output_modality:"text"`**: `send_voice`
   allows setting modality, and text is what irodori synthesis
   needs, but the combination is untested against a VM.
7. **Multiple replies** are joined with blank lines in arrival
   order; reference consumers' presentation was out of scope.
8. **`api_url_v2` acceptance**: https-only here. The reference
   restricts pairing-named hosts to an allowlist
   (`server_hosts.py`, not read). Until ported, a pairing that
   names another https host would send the device token there.
9. **Disconnect detection** on BLE is TX-unsubscribe; iOS has no
   peripheral disconnect callback. Session reset policy on
   disconnect (only when unconfirmed) is a conservative guess.

## Platform limits (iOS)

- **No manufacturer data in peripheral advertising.** The
  reference advertises company `0xFFFF` + paired-flag byte; iOS
  allows only local name + service UUIDs. Whether the Muse app
  discovers/pairs without the flag is the single biggest unknown.
  If it does not, BLE pairing from this app is impossible and
  pairing must happen another way (e.g. import a pairing made by
  a Linux/ESP32 gadget — not implemented, and token sharing has
  its own problems).
- **No way to drop a central**; after `auth_ok` we stop
  advertising and rely on the app disconnecting.
- Background BLE advertising is heavily restricted (service UUIDs
  move to an overflow area, name dropped); pairing is a
  foreground operation. Background Noise sessions need the usual
  background-mode/entitlement decisions, not made here.
- `Info.plist` needs `NSBluetoothAlwaysUsageDescription` (and the
  existing microphone key). No Xcode project exists yet, so none
  of this is wired.

## Not implemented

- **Token rotation service**: 3-hour rotation, `.rotation.json`
  journal, retry scheduling, unpair-on-401 policy (`service.py`,
  not read). `MuseAPIClient.refreshDeviceToken` is one attempt
  with the reference's wire format and a warning; nothing calls
  it automatically. Access tokens will eventually expire and
  `connect()` will surface HTTP 401 until rotation is ported.
- **Reconnect loop / backoff / wake policy** (30 s wake throttle,
  per-VM holds, Retry-After backoff growth). `connect()` is one
  attempt plus one wake request on unreachable.
- **Owner guard**: a pairing replaced/unpaired mid-session does
  not stop an in-flight session's sends or invokes.
- **Invoke concurrency cap** (reference: 4) and command timeout
  enforcement; handler result size is not cut to the 256 KiB
  control budget.
- **WebSocket upgrade redirect policy**: same-origin-only is not
  enforced for the upgrade (URLSession does not expose it the way
  the reference's websockets subclass does). HTTP API redirects
  are enforced.
- **Exact stream buffer accounting**: bounded by 64 chunks, not
  the reference's byte budgets (1 MiB chat / 8 MiB TTS).
- **TLS trust-store check** (`tls.py`): iOS system trust is used
  as-is; the compromised-root refusal has no iOS equivalent here.
- **Realtime voice call, video, wake word, error report,
  `device.set_vm`, side-chat turns in the glue** (subscribe/send
  support session ids; `GadgetTransportClient` uses main chat).
- **UI wiring**: `ContentView` still uses `StubGadgetClient`;
  pairing has no UI. Swapping in `GadgetTransportClient` and a
  pair button is a small, deliberate next step.
- **SDK token validation**: Linux validates the token format
  before pairing (`config.sdk_token`); format rules were out of
  scope, so any non-empty string is accepted and stored.

## Verification checklist (first build)

1. Create the Xcode project including `Sources/Transport/*.swift`;
   add Bluetooth + microphone usage descriptions.
2. Run `TransportSelfTest.runAll()` — pairing vector, BLE framing,
   Noise loopback, chunk assembly, MuseTurn extraction must all
   pass before anything touches a network.
3. Pair against the real Muse app; capture the actual setup
   dispatch shapes and fix the `ASSUMED` items above. Confirm
   discovery works without manufacturer data.
4. With a pairing saved, `connect()` and check `link.register`
   acceptance (especially `platform`), then a text turn and a
   voice-note turn end to end.
5. Only then wire `ContentView` to `GadgetTransportClient`.
