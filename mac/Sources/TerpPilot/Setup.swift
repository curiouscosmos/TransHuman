import AppKit
import AVFoundation
import Carbon.HIToolbox
import ScreenCaptureKit
import Security
import TerpCore

enum BrainKind: String, Codable, CaseIterable, Identifiable {
    case apple, chatgpt, claude, antigravity, anthropic, server
    var id: String { rawValue }
    var title: String { switch self { case .apple: "On this Mac"; case .chatgpt: "ChatGPT"; case .claude: "Claude Code"; case .antigravity: "Gemini, through Antigravity"; case .anthropic: "Claude API key"; case .server: "Your own local model" } }
    var about: String {
        switch self {
        case .apple: "Apple Intelligence. Free, and nothing leaves your Mac. Best for short jobs in one window."
        case .chatgpt: "Your ChatGPT plan, through Codex. Best for longer jobs. What you ask, that window's text, other windows' titles and your notes go to OpenAI."
        case .claude: "Claude Code, as you signed it in. Best for longer jobs. What you ask, that window's text, other windows' titles and your notes go to Anthropic."
        case .antigravity: "Your Google plan, through Antigravity. Best for longer jobs. What you ask, that window's text, other windows' titles and your notes go to Google. Terp deletes its own conversations from Antigravity's history after each job."
        case .anthropic: "Billed per use. What you ask, that window's text, other windows' titles and your notes go to Anthropic."
        case .server: "Ollama, LM Studio, vLLM and the like, on this Mac or in your network. Any service that speaks OpenAI's protocol works. What you ask, that window's text, other windows' titles and your notes go to the address you enter. One in your own network reads the window in front while you speak, so that it answers sooner."
        }
    }
    /// Why it cannot be chosen right now, or nothing.
    var missing: String? {
        switch self {
        case .apple: AppleBrain.trouble
        case .chatgpt: CodexBrain.installed ? nil : "Needs the Codex app from OpenAI, signed in."
        case .claude: ClaudeBrain.installed ? nil : "Not found on this Mac. Install Claude Code or the Claude app from claude.com/download."
        case .antigravity: AntigravityBrain.installed ? nil : "Needs agy, the command line program of Google's Antigravity, from antigravity.google."
        default: nil
        }
    }
    /// Brains whose sign-in Terp can start.
    var login: Login? { switch self { case .claude: ClaudeBrain.login; case .antigravity: AntigravityBrain.login; default: nil } }
    var staysHere: Bool { self == .apple }
}

struct Preferences: Codable, Equatable {
    var ready = false                   // first-run setup is done
    var brain = BrainKind.apple
    var chatgptModel = "", claudeModel = "claude-sonnet-5-6", thinkerModel = "claude-opus-5-6", geminiModel = "gemini-4-hydrogen-low", geminiThinker = "gemini-4-neon-medium", serverAddress = "http://127.0.0.1:11434/v1", serverModel = "", serverSees = false, serverThinks = false
    var speaks = true, voice = ""
    var sttMode = SpeechMode.local
    var sttProvider = ExternalSpeechProvider.grok
    var ttsMode = SpeechMode.local
    var ttsProvider = ExternalSpeechProvider.grok
    var grokVoice = "eve"
    var wakeWordEnabled = false
    var wakeWord = "Hey Wiki"
    var stopPhraseEnabled = false
    var stopPhrase = "Stop listening"
    var shortcut = 0
    var bar = false                     // stays on screen while Terp is asleep
    var spot: Spot?                     // where the user dragged it
    var pointer = true, recorded = true, pictures = false

    init() {}
    /// Settings from an older version may lack what is new. Those keep their defaults.
    init(from d: Decoder) throws {
        self.init()
        let c = try d.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ k: CodingKeys, _ v: inout T) { if let x = try? c.decode(T.self, forKey: k) { v = x } }
        get(.ready, &ready); get(.brain, &brain); get(.chatgptModel, &chatgptModel); get(.claudeModel, &claudeModel); get(.thinkerModel, &thinkerModel); get(.geminiModel, &geminiModel); get(.geminiThinker, &geminiThinker); get(.serverAddress, &serverAddress); get(.serverModel, &serverModel); get(.serverSees, &serverSees); get(.serverThinks, &serverThinks)
        get(.speaks, &speaks); get(.voice, &voice); get(.sttMode, &sttMode); get(.sttProvider, &sttProvider); get(.ttsMode, &ttsMode); get(.ttsProvider, &ttsProvider); get(.grokVoice, &grokVoice)
        get(.wakeWordEnabled, &wakeWordEnabled); get(.wakeWord, &wakeWord); get(.stopPhraseEnabled, &stopPhraseEnabled); get(.stopPhrase, &stopPhrase)
        wakeWord = Words.clampPhrase(wakeWord)
        stopPhrase = Words.clampPhrase(stopPhrase)
        get(.shortcut, &shortcut); get(.bar, &bar); get(.spot, &spot); get(.pointer, &pointer); get(.recorded, &recorded); get(.pictures, &pictures)
    }
}

/// Keys live in the Keychain, never in a file.
enum Keychain {
    private static func query(_ name: String) -> [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.onlyterp.TerpPilot", kSecAttrAccount as String: name] }
    static func get(_ name: String) -> String {
        var out: CFTypeRef?
        guard SecItemCopyMatching(query(name).merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return "" }
        return String(decoding: d, as: UTF8.self)
    }
    /// False if macOS did not keep it. The old key stays then.
    static func set(_ name: String, _ value: String) -> Bool {
        if value.isEmpty { return [errSecSuccess, errSecItemNotFound].contains(SecItemDelete(query(name) as CFDictionary)) }
        let new: [String: Any] = [kSecValueData as String: Data(value.utf8), kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let s = SecItemUpdate(query(name) as CFDictionary, new as CFDictionary)
        return s == errSecSuccess || s == errSecItemNotFound && SecItemAdd(query(name).merging(new) { $1 } as CFDictionary, nil) == errSecSuccess
    }
    /// A key belongs to one server. Another address does not get it.
    static func server(_ address: String) -> String {
        guard let c = URLComponents(string: address.trimmingCharacters(in: .whitespaces)), let h = c.host else { return "server" }
        return "server \(c.scheme ?? "")://\(h.lowercased())" + (c.port.map { ":\($0)" } ?? "")
    }
}

/// The key that works in every app. A tap opens or ends a call; holding it is push to talk.
final class Shortcut {
    static let choices: [(name: String, code: Int, mods: Int)] = [("⌃⌥L", kVK_ANSI_L, controlKey | optionKey), ("⌥Space", kVK_Space, optionKey), ("⌃⌥Space", kVK_Space, controlKey | optionKey), ("⇧⌘J", kVK_ANSI_J, shiftKey | cmdKey), ("F6", kVK_F6, 0)]
    var down: () -> Void = {}, up: () -> Void = {}
    private var key: EventHotKeyRef?, handler: EventHandlerRef?

    init() {
        var kinds = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)), EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, e, me in
            let s = Unmanaged<Shortcut>.fromOpaque(me!).takeUnretainedValue()
            GetEventKind(e) == UInt32(kEventHotKeyPressed) ? s.down() : s.up()
            return noErr
        }, 2, &kinds, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
    deinit { if let key { UnregisterEventHotKey(key) }; if let handler { RemoveEventHandler(handler) } }
    /// False if another app holds that key already.
    @discardableResult func use(_ n: Int) -> Bool {
        if let key { UnregisterEventHotKey(key) }
        key = nil
        let c = Self.choices[min(max(0, n), Self.choices.count - 1)]
        return RegisterEventHotKey(UInt32(c.code), UInt32(c.mods), EventHotKeyID(signature: 0x54455250, id: 1), GetApplicationEventTarget(), 0, &key) == noErr
    }
}

/// Spoken replies, made on this Mac or through an external voice service (Grok).
@MainActor final class Voice: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    enum Mode: Equatable {
        case local(voice: String)
        case grok(voice: String, key: String)
    }

    private let mouth = AVSpeechSynthesizer()
    var changed: (Bool) -> Void = { _ in }
    var onError: (String) -> Void = { _ in }
    var fallbackVoice = ""

    private var active = false
    private var queued: [ObjectIdentifier] = [], last = Date.distantPast
    private var said: [ObjectIdentifier: AVSpeechUtterance] = [:]
    private var localWaiters: [ObjectIdentifier: CheckedContinuation<Void, Never>] = [:]

    private struct GrokItem {
        let id = UUID()
        let text: String
        let voice: String
        let key: String
        let fallback: String?
        var task: Task<Data, Error>?
    }
    private var grokQueue: [GrokItem] = []
    private var player: AVAudioPlayer?
    private var playDone: CheckedContinuation<Void, Never>?
    private var playbackLoop: Task<Void, Never>?
    private var generation = 0

    override init() { super.init(); mouth.delegate = self }

    static var all: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") && !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.identifier.contains("eloquence") }
            .sorted { ($0.quality.rawValue, $1.name) > ($1.quality.rawValue, $0.name) }
    }
    static func best(_ id: String) -> AVSpeechSynthesisVoice? {
        AVSpeechSynthesisVoice(identifier: id) ?? all.first { $0.quality != .default } ?? AVSpeechSynthesisVoice(language: "en-US")
    }
    private static let marks = Rule(#"[*_`#]+"#), links = Rule(#"https?://\S+"#)

    /// Several in a row are spoken one after the other.
    func say(_ text: String, mode: Mode, fallback: Bool = true) {
        let cleaned = Self.marks.replace(Self.links.replace(text, "a link"), "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        switch mode {
        case .local(let voice):
            _ = speakLocal(cleaned, voice: voice)
        case .grok(let voice, let key):
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedKey.isEmpty {
                onError("Add your xAI API key in Settings, or switch Voice service to On this Mac.")
                if fallback { _ = speakLocal(cleaned, voice: fallbackVoice) }
                return
            }
            let parts = GrokTTS.chunks(cleaned)
            guard !parts.isEmpty else { return }
            let localFallback = fallback ? fallbackVoice : nil
            for part in parts {
                grokQueue.append(GrokItem(text: part, voice: voice, key: trimmedKey, fallback: localFallback))
            }
            startPrefetches()
            syncActive()
            if playbackLoop == nil {
                playbackLoop = Task { @MainActor [weak self] in
                    await self?.drainGrok()
                }
            }
        }
    }

    @discardableResult
    private func speakLocal(_ text: String, voice: String) -> ObjectIdentifier {
        let u = AVSpeechUtterance(string: text)
        u.voice = Self.best(voice); u.rate = 0.52; u.postUtteranceDelay = 0
        let id = ObjectIdentifier(u), long = 12 + Double(u.speechString.count) * 0.13
        said[id] = u; queued.append(id)
        syncActive()
        mouth.speak(u)
        // Should the voice never report back, Terp must not stay deaf for ever.
        last = max(last, Date()).addingTimeInterval(long)
        let end = last
        Task {
            try? await Task.sleep(for: .seconds(end.timeIntervalSinceNow))
            for _ in 0..<600 where queued.contains(id) && mouth.isSpeaking { try? await Task.sleep(for: .seconds(1)) }          // only a slow voice
            over(id)
        }
        return id
    }

    private func speakLocalAndWait(_ text: String, voice: String, gen: Int) async {
        guard gen == generation else { return }
        let id = speakLocal(text, voice: voice)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            if !queued.contains(id) || gen != generation {
                c.resume()
            } else {
                localWaiters[id] = c
            }
        }
    }

    /// Prefetches up to 2 queued Grok TTS chunks in parallel so consecutive sentences play back-to-back.
    private func startPrefetches() {
        var inFlight = grokQueue.filter { $0.task != nil }.count
        for i in grokQueue.indices where inFlight < 2 {
            guard grokQueue[i].task == nil else { continue }
            let text = grokQueue[i].text, voice = grokQueue[i].voice, key = grokQueue[i].key
            grokQueue[i].task = Task.detached {
                try await GrokTTS.synthesize(text, voice: voice, key: key)
            }
            inFlight += 1
        }
    }

    private func drainGrok() async {
        while !grokQueue.isEmpty {
            let gen = generation
            startPrefetches()
            guard let task = grokQueue[0].task else { break }
            let item = grokQueue[0]
            do {
                let data = try await task.value
                guard gen == generation, !Task.isCancelled else { return }
                if grokQueue.first?.id == item.id { grokQueue.removeFirst() }
                startPrefetches()
                let played = await playMP3(data, gen: gen)
                if !played, gen == generation, !Task.isCancelled {
                    onError("Could not play xAI audio.")
                    if let fb = item.fallback { await speakLocalAndWait(item.text, voice: fb, gen: gen) }
                }
            } catch is CancellationError {
                return
            } catch {
                guard gen == generation, !Task.isCancelled else { return }
                if grokQueue.first?.id == item.id { grokQueue.removeFirst() }
                startPrefetches()
                onError((error as? Down)?.description ?? "xAI voice failed.")
                if let fb = item.fallback { await speakLocalAndWait(item.text, voice: fb, gen: gen) }
            }
        }
        playbackLoop = nil
        syncActive()
    }

    private func playMP3(_ data: Data, gen: Int) async -> Bool {
        guard gen == generation, let p = try? AVAudioPlayer(data: data) else { return false }
        p.delegate = self
        p.prepareToPlay()
        guard p.play() else { return false }
        player = p
        let limit = max(15.0, p.duration + 10.0)
        let watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(limit))
            guard let self, self.player === p else { return }
            self.finishPlayer(p)
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            if self.player !== p || gen != self.generation {
                c.resume()
            } else {
                self.playDone = c
            }
        }
        watchdog.cancel()
        return true
    }

    private func finishPlayer(_ finished: AVAudioPlayer) {
        guard player === finished else { return }
        finished.stop()
        finished.delegate = nil
        player = nil
        let done = playDone
        playDone = nil
        done?.resume()
    }

    private func syncActive() {
        let busy = !queued.isEmpty || !grokQueue.isEmpty || player != nil || playbackLoop != nil
        if busy != active {
            active = busy
            changed(active)
        }
    }

    /// Silent at once. Says so only if there was something to end, because Terp listens anew after speaking.
    func hush() {
        let wasActive = active
        guard wasActive || !queued.isEmpty || !grokQueue.isEmpty || player != nil || playbackLoop != nil else { return }
        generation += 1
        for item in grokQueue { item.task?.cancel() }
        grokQueue = []
        playbackLoop?.cancel()
        playbackLoop = nil
        if let p = player {
            p.stop()
            p.delegate = nil
            player = nil
        }
        if let done = playDone {
            playDone = nil
            done.resume()
        }
        let waiters = localWaiters.values
        localWaiters = [:]
        queued = []; said = [:]; last = .distantPast
        mouth.stopSpeaking(at: .immediate)
        for w in waiters { w.resume() }
        active = false
        if wasActive { changed(false) }
    }

    private func over(_ id: ObjectIdentifier) {
        guard let i = queued.firstIndex(of: id) else { return }
        queued.remove(at: i); said[id] = nil
        if let w = localWaiters.removeValue(forKey: id) { w.resume() }
        if queued.isEmpty { last = .distantPast }
        syncActive()
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { let id = ObjectIdentifier(u); Task { @MainActor in self.over(id) } }
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { let id = ObjectIdentifier(u); Task { @MainActor in self.over(id) } }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { Task { @MainActor in self.finishPlayer(player) } }
    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) { Task { @MainActor in self.finishPlayer(player) } }
}

/// What macOS has to allow, and how to ask for it.
@MainActor @Observable final class Permits {
    var hands = AXIsProcessTrusted()
    var mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    var picture = CGPreflightScreenCaptureAccess()
    func look() {
        let h = AXIsProcessTrusted(), m = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, p = CGPreflightScreenCaptureAccess()
        if h != hands { hands = h }; if m != mic { mic = m }; if p != picture { picture = p }
    }
    var enough: Bool { hands && mic }
    static func open(_ pane: String) { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)")!) }
    /// A new build of the app counts as another app, and macOS keeps the old entry, switched on and without effect. So Terp's own entry goes first; then macOS asks anew.
    func askHands() {
        guard !AXIsProcessTrusted() else { return look() }
        let id = Bundle.main.bundleIdentifier
        Task.detached {
            if let id {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil"); p.arguments = ["reset", "Accessibility", id]
                p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
                if (try? p.run()) != nil { p.waitUntilExit() }
            }
            await MainActor.run { _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) }
        }
    }
    func askMic() { if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { AVCaptureDevice.requestAccess(for: .audio) { _ in Task { @MainActor in self.look() } } } else { Self.open("Microphone") } }
    /// Here, too, the entry of an older build would stand in the way.
    func askPicture() {
        guard !CGPreflightScreenCaptureAccess() else { return look() }
        let id = Bundle.main.bundleIdentifier
        Task.detached {
            if let id {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil"); p.arguments = ["reset", "ScreenCapture", id]
                p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
                if (try? p.run()) != nil { p.waitUntilExit() }
            }
            await MainActor.run { if !CGRequestScreenCaptureAccess() { Self.open("ScreenCapture") } }
        }
    }
}

/// A look at a window, or at a whole display, as it is drawn. The words in it are read on this Mac.
enum Camera {
    /// `keep`: the picture itself may go to the brain. Otherwise only its words are used.
    static func of(_ s: Screen, keep: Bool, hidden: () -> [(pid: pid_t, at: CGRect)] = { [] }, closed: Closed? = nil) async -> Sight? {
        guard !s.isClosed else { return nil }
        let at = s.place ?? s.frame, app = s.bundle, display = s.display
        guard CGPreflightScreenCaptureAccess(), at.width > 1, let all = try? await SCShareableContent.excludingDesktopWindows(!display, onScreenWindowsOnly: true) else { return nil }
        func near(_ f: CGRect) -> Bool { abs(f.minX - at.minX) < 4 && abs(f.minY - at.minY) < 4 && abs(f.width - at.width) < 4 && abs(f.height - at.height) < 4 }
        let filter: SCContentFilter, rect: CGRect
        if display {
            guard let d = all.displays.first(where: { near($0.frame) }) else { return nil }
            // What is private is left out: by its title, and a page by its address, which only accessibility tells.
            let out = hidden(), secret = all.windows.filter { w in
                guard let a = w.owningApplication else { return false }
                return a.processID == getpid() || MacDesktop.offLimits(a.bundleIdentifier) || closed?.cover(app: a.applicationName, bundle: a.bundleIdentifier, title: w.title ?? "", browser: MacDesktop.isBrowser(a.bundleIdentifier)) != nil
                    || out.contains { $0.pid == a.processID && abs($0.at.minX - w.frame.minX) < 4 && abs($0.at.minY - w.frame.minY) < 4 && abs($0.at.width - w.frame.width) < 4 && abs($0.at.height - w.frame.height) < 4 }
            }
            rect = d.frame; filter = SCContentFilter(display: d, excludingWindows: secret)
        } else {
            // Exactly the window that this is about, or none.
            guard !app.isEmpty || s.key < 0, !MacDesktop.offLimits(app), case let hits = all.windows.filter({ s.key < 0 ? Int($0.windowID) == -s.key : $0.owningApplication?.bundleIdentifier == app && near($0.frame) }), let w = hits.count == 1 ? hits[0] : hits.first(where: { $0.title == s.title }) else { return nil }
            rect = w.frame; filter = SCContentFilter(desktopIndependentWindow: w)
        }
        let c = SCStreamConfiguration(), scale = min(2, 1900 / max(rect.width, rect.height))
        c.width = Int(rect.width * scale); c.height = Int(rect.height * scale); c.showsCursor = false; c.ignoreShadowsSingleWindow = true
        guard let i = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: c) else { return nil }
        return await Task.detached { Eyes.read(i, frame: rect, keep: keep) }.value
    }
}
