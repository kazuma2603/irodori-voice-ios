# IrodoriVoice iOS app skeleton

SwiftUI skeleton for the custom iPhone app. Not yet buildable into a working
Muse client: `MuseGadgetClient` is an interface stub pending the Swift port
of the Linux SDK subset (pairing v5, Noise session, /chat/stream,
/chat/subscribe). See ../docs/ARCHITECTURE.md.

Files:
- `Sources/IrodoriVoiceApp.swift` — app entry
- `Sources/ContentView.swift` — avatar, push-to-talk, reply text, state
- `Sources/MuseGadgetClient.swift` — protocol + stub (TODO: real transport)
- `Sources/VoicePlayer.swift` — AVAudioPlayer wrapper for irodori MP3
- `Sources/Recorder.swift` — push-to-talk WAV recorder (16kHz mono)
- `.github/workflows/ios-unsigned.yml` — GitHub Actions macOS unsigned IPA
  build for AltStore free-ID signing on Windows

Build route (no Mac): push to GitHub, Actions builds unsigned IPA artifact,
download on Windows, install/refresh with AltStore Classic + AltServer.
Free Apple ID signing expires every 7 days.
