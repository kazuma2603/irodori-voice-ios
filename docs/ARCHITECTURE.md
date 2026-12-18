# iPhone irodori voice app — architecture & feasibility

Date: 2026-12-19. SDK snapshot read (not executed): facebookincubator/muse-gadget-sdk
commit 1ac9c405169f719d8cea52755c2105275df2a38e (2026-12-17).

## What the official SDK actually provides

- `ios/musegadgetstest` is **not** a Muse client. It streams the phone camera /
  clips / screen to an ESP32 gadget over Wi-Fi/BLE. Its README states live call
  is in the Muse app only and this app does not implement it.
  It does prove: Mac + Xcode 16+, iOS 17+, free Apple ID (Personal Team) is
  enough to run on your own iPhone, and a free team's app runs for 7 days.
- `linux/` is the real gadget client: BLE pairing with the Muse app
  (community pairing v5), encrypted Noise session to the user's Muse VM,
  `send_chat` / `send_voice` (WAV ≤2MiB), `subscribe_chat` for reply text,
  `stream_tts`, device commands via `link.register`, realtime voice-call.
  Replies are text; speaking them requires your own TTS — exactly the
  irodori-cpu hook.
- `protocols/` defines the BLE musegadgets protocol (mgcommands.h), device
  session through the phone, token proof, UI/video streams.
- Every gadget needs an SDK token from gadgets.muse.ai/settings/sdk-tokens
  and pairing via Muse app Settings > Devices > Developer mode >
  Allow community devices. Token is a secret: never paste it in chat.

## Target architecture (K2wanko-style, adapted to one iPhone)

```
iPhone custom app (SwiftUI)
  mic (AVAudioEngine, push-to-talk) -> WAV
  MuseGadgetClient (Swift port of linux SDK subset)
    - pairing state (device tokens) in Keychain
    - Noise XX session to Muse VM, /chat/stream send_voice
    - /chat/subscribe -> reply text (MuseTurn rules)
  reply text -> synthesis request -> MP3 -> AVAudioPlayer
  avatar image + speaking state animation
Muse VM
  irodori-cpu serve (resident, --add-voice adopted=adopted.voice.gguf)
  vm/irodori_voice_server.py (loopback wrapper, verified)
```

### The hard part: pairing + synthesis transport

1. Pairing: the Linux client pairs by advertising BLE to the official Muse
   app. A custom app on the same iPhone cannot BLE-pair with the official
   app on that same iPhone. Practical options:
   a. Pair once using the Xiaomi 14T Muse app (BLE central) against the
      iPhone app acting as BLE peripheral, then the iPhone app talks to the
      VM directly over the internet with its device tokens.
   b. Pair a Linux gadget elsewhere and reuse/transfer state — fragile,
      not recommended.
   This needs a Swift implementation of pairing v5 + Noise + chat stream.
   It is the main engineering cost; there is no official iOS gadget-client
   SDK to drop in.
2. Synthesis transport: the VM wrapper is loopback-only by design. The reply
   text must reach irodori on the VM and audio must come back through an
   authenticated channel. Candidate: a gadget device command
   (`voice.synthesize`) registered by a small Linux-SDK service running on
   the VM side... but the VM is Muse's own machine; whether a paired gadget
   service may run there long-term is unverified. Safer candidate: Muse
   agent itself, on receiving the gadget message, runs irodori and returns
   audio as a chat attachment / file the app fetches via device-token
   `/fs/raw/` (documented in linux README "History and user-VM files").
   Latency and reliability of that path are unverified.
   Do NOT expose the wrapper via a public tunnel without auth.

## Build / sign / install without a Mac

User has: Windows PC, iPhone 17 Pro Max, Xiaomi 14T. No Mac.

| Route | Build | Sign | Install | Cost | Limits |
|---|---|---|---|---|---|
| GitHub Actions macOS runner + AltStore/SideStore on Windows | unsigned IPA on macOS runner | free Apple ID via AltServer (Windows) | USB/Wi-Fi refresh | free | 7-day expiry, 3 apps/device, 10 App IDs/7d, Developer Mode on |
| Cloud Mac (rented) + Xcode free Personal Team | Xcode | free Apple ID | USB to iPhone from cloud Mac is awkward; usually export IPA + AltStore | rental fee | same 7-day limits |
| GitHub Actions + TestFlight | macOS runner | paid Developer Program ($99/yr) + App Store Connect API key in secrets | TestFlight app | $99/yr | build expires 90 days; no 7-day refresh |
| Paid program + ad hoc | macOS runner/cloud Mac | distribution cert + profile (device UDID registered) | IPA via AltStore/Apple Configurator | $99/yr | profile up to 1 year |

- Xcode only runs on macOS, so *some* Mac (cloud/CI) is required to compile;
  Linux VM / Windows alone cannot build an iOS app.
- Free Personal Team: provisioning profiles expire 7 days after issue;
  rebuild/re-sign to renew. AltStore refreshes over Wi-Fi when AltServer
  runs on the Windows PC on the same network.
- TestFlight requires paid Apple Developer Program membership; free
  accounts cannot use App Store Connect/TestFlight.
- No terms circumvention: AltStore free-ID signing is Apple's own
  Personal Team mechanism; enterprise certs / shared certs are not used.

Recommended: GitHub Actions (macos runner, unsigned archive -> IPA artifact)
+ AltStore Classic on Windows for weekly refresh. Upgrade to paid program +
TestFlight only if the 7-day refresh becomes annoying.

## Verified VM prototype

- `vm/irodori_voice_server.py`: loopback API, resident irodori-cpu serve
  with `--add-voice adopted=~/workspace/irodori/adopted.voice.gguf`,
  seed 77, speed 0.9, adopted languid instructions.
- One-shot `say`: 11.0s for 5.4s audio (model load each time).
- Resident serve: 2.2–2.5s for ~5.8s audio (92,544-byte MP3, 48kHz mono).
- Wrapper cold start incl. model load: 4.6s first synthesis.
- Sample: `vm/prototype-adopted.mp3`.

## Android alternative (Xiaomi 14T)

- APK can be built on Linux/Windows, sideloaded, no 7-day expiry, no Apple
  ID. Community Android gadget runtimes exist; Linux SDK protocol port to
  Kotlin is still required for pairing/chat, same as Swift.
- Downside: user wants iPhone; Xiaomi has no SIM (tethering), extra device
  to carry/charge.

## Next steps (priority)

1. User: decide route — free AltStore 7-day refresh vs paid $99/yr TestFlight.
   No registration/payment done by agent.
2. User: create GitHub account/repo if none (for Actions macOS builds);
   issue SDK token at gadgets.muse.ai and keep it secret (enter only into
   the app/pairing flow, never chat).
3. Agent: implement Swift gadget client subset (pairing v5, Noise, chat
   stream/subscribe) — largest work item; validate against protocol test
   vectors.
4. Agent: decide synthesis transport (agent-generated attachment vs gadget
   command) with a latency test.
5. User: install AltServer on Windows, enable iPhone Developer Mode,
   trust certificate; weekly refresh.

## Update 2026-12-19 (free AltStore route chosen)

User chose free AltStore (7-day refresh). Progress since the table above:

- Swift transport implemented in `ios-app/Sources/Transport/` (~5,500 lines):
  pairing v5, BLE peripheral, Noise XX, link session, send_voice,
  /chat/subscribe, MuseTurn reply extraction, Keychain storage.
  **Not compiled or run yet** — first GitHub Actions build is the first
  compile check. See `docs/TRANSPORT-STATUS.md` for assumed/unverified
  shapes; biggest unknown is iOS BLE advertisement manufacturer data.
- UI wired to `GadgetTransportClient` with a pairing sheet (SDK token
  into Keychain only). Replies are text-only until synthesis relay lands.
- Synthesis relay designed in `docs/SYNTHESIS-RELAY.md`: agent synthesizes
  on the VM into an outbox, app pulls via authenticated `/fs/raw/`.
  VM wrapper hardened (token required, loopback only); relay logic has
  13 passing local tests (`vm/test_relay.py`).
- Unsigned-IPA GitHub Actions workflow + XcodeGen `project.yml` ready;
  user checklist in `docs/ALTSTORE-CHECKLIST.md`.
- K2wanko's signing/install method: not publicly documented
  (`docs/K2WANKO-NOTES.md`). Free AltStore route stands on its own.
