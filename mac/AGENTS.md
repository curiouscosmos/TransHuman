# For coding agents (macOS)

TerpPilot for Mac is a native Swift voice assistant for macOS 26+ (Apple silicon) with **zero external Swift package dependencies** (`Package.swift` stays dependency-free). It shares no code with the Windows Python/Electron app in the repository root. People: see [README.md](README.md) and [docs/MANUAL.md](docs/MANUAL.md).

## Requirements & Build

- **Platform:** Apple silicon Mac, macOS 26 or later, Xcode 26 / Swift 6.2 toolchain (targets use Swift 5 language mode in `Package.swift`).
- **Build & run tests:**
  ```bash
  cd mac
  swift test                                    # unit tests (TerpCoreTests) — needs no permissions
  swift build -c release --product TerpPilot    # release binary
  ./build.sh                                    # builds mac/build/TerpPilot.app (ad-hoc signed)
  ./build.sh --install                          # builds and installs /Applications/TerpPilot.app
  ./build.sh --dmg                              # also builds mac/build/TerpPilot.dmg
  ```
- **Practice harness (no macOS permissions needed):**
  ```bash
  swift run terp-lab                            # runs the real engine in a practice window (args: page, game, apple, or local ADDRESS MODEL)
  swift run TerpPilot --shots FOLDER            # renders app/bubble screenshots
  swift run TerpPilot --demo FOLDER             # renders demo video
  ```
- **Rebuilds & TCC permissions:** Rebuilding with ad-hoc signing (`./build.sh`) changes the code signature, so macOS drops Accessibility/Screen Recording until the user re-allows them (Terp resets its own stale entry via `tccutil` when **Allow** is clicked). Setting `SIGN_ID="Developer ID Application: ..."` avoids this.

## Architecture & Where Things Are

Keep all engine, protocol, parsing, and safety logic in `TerpCore` (pure logic, no SwiftUI/AppKit UI) so it can be unit-tested via `swift test` without touching the microphone, real windows, or network.

### `Sources/TerpCore/` (Engine)

| File(s) | Purpose |
|---|---|
| `Pilot.swift`, `Step.swift`, `Steps.swift`, `Prompts.swift` | Request loop (plan, act, verify), action steps, and model prompts |
| `Gate.swift`, `Words.swift`, `Rule.swift` | Approval/safety rules (in code, never model-controlled), spoken yes/no/stop parsing, regex helpers |
| `Reflex.swift`, `Phrases.swift`, `Film.swift` | Instant model-free commands, numbered targets, scrolling/search, YouTube controls |
| `Ears.swift`, `SpeechService.swift`, `GrokSpeech.swift` | Audio capture + FFT `Levels`, local Apple `SpeechAnalyzer` STT, external Grok (xAI) WebSocket STT & REST TTS clients, `NoRedirectDelegate` |
| `MacDesktop.swift`, `AXScreen.swift`, `Screen.swift`, `Bare.swift`, `Press.swift`, `Watch.swift` | Accessibility tree reading, window control actions, fallback screen/display handling, change verification, window watchers |
| `Eyes.swift`, `Fingers.swift`, `Keys.swift`, `Grip.swift` | Vision OCR / screenshots, real mouse/keyboard synthesis for games/drawings, key-release safety helper |
| `Closed.swift`, `Vaults.swift` | Private apps/sites ("Never look at") and password manager exclusion |
| `MacServices.swift`, `Store.swift`, `Spot.swift` | Timers, notes, routines, system controls, local JSON storage (`~/Library/Application Support/TerpPilot`) |
| `Brain.swift`, `Brains/` | `Brain` protocol, `Down` user-facing errors, and backends: `AppleBrain`, `CodexBrain`, `ClaudeBrain`, `AntigravityBrain` (`Traces`), `WebBrain` (Anthropic & OpenAI-compatible servers), `Program` |

### `Sources/TerpPilot/` (App & UI)

| File(s) | Purpose |
|---|---|
| `App.swift`, `Main.swift`, `Style.swift` | Entry point, main window navigation, shared design tokens (`Look`, `Block`, `Pill`, `Switch`) |
| `Assistant.swift` | App state coordinator (`@MainActor @Observable`): call lifecycle, shortcut handling, `Ears`/`Voice`/`Pilot`/`Brains` wiring |
| `Setup.swift` | `Preferences` (`settings.json`), macOS `Keychain` helper, global `Shortcut`, `Voice` (local `AVSpeechSynthesizer` + external Grok MP3 prefetch/playback), `Permits`, `Camera` |
| `SettingsPage.swift` | Brain picker, independent STT/TTS local-vs-external settings, Grok voice selector, Keychain API key UI, permissions, privacy list, first-run `Welcome` |
| `CapsuleBar.swift`, `Overlay.swift`, `Field.swift` | Floating bubble bar, pointer/highlight/number overlays, Metal audio visualizer |
| `Shots.swift`, `Demo.swift` | `DEBUG`-only screenshot and demo video generators |

### `Sources/terp-lab/` & `Tests/TerpCoreTests/`

- `Sources/terp-lab/`: Standalone practice windows and game harness (`main.swift`, `Game.swift`).
- `Tests/TerpCoreTests/`: Swift Testing (`import Testing`) unit test suites (`AbilityTests`, `BrainTests`, `CareTests`, `EngineTests`, `FilmTests`, `GuardTests`, `HandsTests`, `SpeechTests`, `StepsTests`).

## Safety, Privacy & Coding Rules

- **Zero external packages:** Keep `Package.swift` free of third-party dependencies. Use native Apple frameworks (`Foundation`, `URLSession`, `AVFoundation`, `Speech`, `Vision`, `SwiftUI`, `Security`, etc.).
- **Keys belong only in Keychain:** Never store API keys in `Preferences` / `settings.json`, never log or print secrets, and never ask the user to paste keys into chat. Always access `Keychain` off the main thread (`Task.detached`) so Keychain prompts never freeze UI.
- **No redirects on authenticated requests:** Any HTTPS/WSS request carrying API keys or user audio/text must block redirects (`NoRedirectDelegate` / `Stay`) so credentials and payloads cannot be redirected to another host.
- **Privacy boundaries stay enforced in code:**
  - Never send `ears.expect(...)` window control names or screen text to external STT providers.
  - Never read or type into password fields or password managers (`Vaults`), and respect `Closed` ("Never look at") windows/sites.
  - Never weaken `Gate` approval rules or `Ears.cut(question: true)` pre-question speech filtering to make a test or flow pass.
- **Approval & permission changes:** Any change to approval/safety logic (`Gate.swift`, `Words.swift`, `Ears.swift` timeline slicing) must include unit tests in `Tests/TerpCoreTests/`.
- **Clean testing:** Never open the live microphone, never make live network calls, and never act on the user's real windows or accounts in `swift test`.
- **Verify before finishing:** Always run `swift test` and `swift build -c release --product TerpPilot` from `mac/` after changes.
- **Commit and push every completed update:** Once an update is complete and verified (`swift test` and release build passing), stage the relevant changes (never untracked `.DS_Store`, `data/`, or secrets), commit with a clear message, and push to GitHub (`git push`).
