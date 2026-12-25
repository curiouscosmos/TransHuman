import AVFoundation
import Accelerate
import Speech

/// How loud each part of the sound is right now, for everything on screen that moves with a voice.
public final class Levels: @unchecked Sendable {
    public static let count = 24
    private let lock = NSLock()
    private var bands = [Float](repeating: 0, count: count), loud: Float = 0
    public init() {}
    public var now: [Float] { lock.withLock { bands } }
    public var loudness: Float { lock.withLock { loud } }
    #if DEBUG
    public func pretend() { lock.withLock { bands = (0..<Self.count).map { 0.2 + 0.5 * abs(sin(Float($0) * 0.9 + 0.6)) * (1 - Float($0) / 34) }; loud = 0.6 } }
    #endif
    public func rest() { lock.withLock { bands = bands.map { _ in 0 }; loud = 0 } }

    private let setup = vDSP.FFT(log2n: 10, radix: .radix2, ofType: DSPSplitComplex.self)!
    private let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: 1024, isHalfWindow: false)

    func take(_ samples: UnsafeBufferPointer<Float>, rate: Double) {
        guard samples.count >= 256 else { return }
        let level = vDSP.rootMeanSquare(samples)
        var x = [Float](repeating: 0, count: 1024)
        let n = min(1024, samples.count)
        for i in 0..<n { x[i] = samples[samples.count - n + i] }
        x = vDSP.multiply(x, window)
        var re = [Float](repeating: 0, count: 512), im = re, power = re
        re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
            var s = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
            x.withUnsafeBytes { vDSP.convert(interleavedComplexVector: Array($0.bindMemory(to: DSPComplex.self)), toSplitComplexVector: &s) }
            setup.forward(input: s, output: &s)
            vDSP.squareMagnitudes(s, result: &power)
        } }
        var out = [Float](repeating: 0, count: Self.count)
        let low = 90.0, high = min(6500, rate * 0.47)
        for b in 0..<Self.count {                       // equal steps for the ear, not for the numbers
            let f0 = low * pow(high / low, Double(b) / Double(Self.count)), f1 = low * pow(high / low, Double(b + 1) / Double(Self.count))
            let i0 = min(510, max(1, Int(f0 / rate * 1024))), i1 = min(511, max(i0 + 1, Int(f1 / rate * 1024)))
            let db = 10 * log10(power[i0..<i1].reduce(0, +) / Float(i1 - i0) + 1e-9) - 12
            out[b] = min(1, max(0, (db + 34) / 52))
        }
        lock.withLock {
            loud = level
            for b in 0..<Self.count { bands[b] += (out[b] - bands[b]) * (out[b] > bands[b] ? 0.65 : 0.22) }
        }
    }
}

/// Hears English on this Mac, or through an external speech service when opted in. The microphone is open between `start` and `stop`, and never otherwise.
public final class Ears: @unchecked Sendable {
    public enum Engine: Equatable, Sendable {
        case local
        case grok(key: String)
    }

    public let levels = Levels()
    /// Everything heard since the last `cut`, again and again while it grows.
    /// The number tells which `cut` it came after: what was on its way before the last one does not count any more.
    public var heard: @Sendable (String, Int) -> Void = { _, _ in }
    public var age: Int { lock.withLock { cuts } }
    public var broke: @Sendable (String) -> Void = { _ in }
    public var engine: Engine {
        get { lock.withLock { _engine } }
        set {
            lock.withLock {
                _engine = newValue
                if case .grok = newValue { hints = [] }
            }
        }
    }

    private let lock = NSLock(), converting = NSLock()
    private var _engine = Engine.local
    private var audio: AVAudioEngine?, analyzer: SpeechAnalyzer?, feed: AsyncStream<AnalyzerInput>.Continuation?, reader: Task<Void, Never>?
    private var grok: GrokSTT?, grokStart: CMTime?, gate = SpeechGate()
    private var converter: AVAudioConverter?, format: AVAudioFormat?
    private struct Piece { let raw: String, text: String, start: CMTime, end: CMTime }          // as it was heard, and what of it was not dealt with yet
    private var kept: [Piece] = [], seen: [Piece] = [], from = CMTime.zero, hard = CMTime.zero, clock = CMTime.zero, told = CMTime.zero, _muted = false, _speaking = false, _externalGating = true, cuts = 0
    private var line: Task<Void, Never>?, watch: NSObjectProtocol?, hints: [String] = []
    var storedHints: [String] { lock.withLock { hints } }
    public var muted: Bool {
        get { lock.withLock { _muted } }
        set {
            lock.withLock {
                _muted = newValue
                if newValue { gate.reset() }
            }
            if newValue { levels.rest() }
        }
    }
    /// True while Terp is speaking its own reply (and during the brief post-speech echo window).
    /// External STT gates audio during playback so Terp's own voice is not streamed or billed.
    public var speaking: Bool {
        get { lock.withLock { _speaking } }
        set {
            let remote: GrokSTT? = lock.withLock {
                let changed = _speaking != newValue
                _speaking = newValue
                if newValue && changed {
                    let wasOpen = gate.isOpen
                    gate.reset()
                    return wasOpen ? grok : nil
                }
                return nil
            }
            remote?.flush()
        }
    }
    /// Enables silence (VAD) and TTS-playback gating for external STT streams (default true).
    public var externalGating: Bool {
        get { lock.withLock { _externalGating } }
        set { lock.withLock { _externalGating = newValue; if !newValue { gate.reset() } } }
    }

    public init() {}

    public static func locale() async -> Locale? {
        let mine = Locale.current.language.languageCode?.identifier == "en" ? Locale.current : Locale(identifier: "en_US")
        if let l = await SpeechTranscriber.supportedLocale(equivalentTo: mine) { return l }
        return await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en_US"))
    }

    /// Makes sure the speech model is on this Mac. macOS downloads it once.
    public static func prepare() async throws {
        guard SpeechTranscriber.isAvailable, let l = await locale() else { throw Down("This Mac cannot turn speech into text by itself. You can still type.") }
        let t = SpeechTranscriber(locale: l, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        if let r = try await AssetInventory.assetInstallationRequest(supporting: [t]) { try await r.downloadAndInstall() }
    }

    private func listen() async throws -> AVAudioFormat {
        switch lock.withLock({ _engine }) {
        case .local:
            try await Self.prepare()
            guard let l = await Self.locale() else { throw Down("English speech is not available on this Mac.") }
            let t = SpeechTranscriber(locale: l, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
            let a = SpeechAnalyzer(modules: [t], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
            guard let f = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t]) else { throw Down("The speech model did not load.") }
            try? await a.setContext(Self.context(lock.withLock { hints }))
            try await a.prepareToAnalyze(in: f)
            let (stream, put) = AsyncStream<AnalyzerInput>.makeStream()
            lock.withLock { analyzer = a; feed = put; grok = nil; grokStart = nil; format = f; kept = []; seen = []; from = .zero; hard = .zero; clock = .zero; told = .zero }
            reader = Task { [weak self] in
                do { for try await r in t.results { self?.got(String(r.text.characters), r.range, r.isFinal) } }
                catch is CancellationError {} catch { self?.broke("I stopped hearing you. Try again.") }
            }
            try await a.start(inputSequence: stream)
            return f
        case .grok(let key):
            guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Down("Add your xAI API key in Settings, or switch speech recognition to On this Mac.")
            }
            let client = GrokSTT(key: key)
            client.onTranscript = { [weak self] t in self?.got(t) }
            client.onError = { [weak self] msg in self?.broke(msg) }
            try await client.connect()
            let f = GrokSTT.audioFormat
            lock.withLock { analyzer = nil; feed = nil; grok = client; grokStart = nil; gate = SpeechGate(); format = f; kept = []; seen = []; from = .zero; hard = .zero; clock = .zero; told = .zero }
            return f
        }
    }

    private static let attach: Set<Character> = [",", ".", "!", "?", ";", ":", "'", "’", ")", "]"]
    static func join(_ parts: [String]) -> String {
        var out = ""
        for part in parts where !part.isEmpty {
            if out.isEmpty {
                out = part
            } else if out.last?.isWhitespace == true || part.first?.isWhitespace == true || (part.first.map { attach.contains($0) } == true) {
                out += part
            } else {
                out += " " + part
            }
        }
        return out
    }

    func advanceClock(seconds: Double) {
        lock.withLock { clock = clock + CMTime(seconds: seconds, preferredTimescale: 1000) }
    }

    func got(_ t: GrokSTT.Transcript) {
        let trimmed = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let done = t.isFinal || t.speechFinal
        guard !trimmed.isEmpty else {
            if done { lock.withLock { grokStart = nil } }
            return
        }
        let range: CMTimeRange = lock.withLock {
            let now = clock
            let start: CMTime
            if let s = t.start {
                start = CMTime(seconds: max(0, s), preferredTimescale: 1000)
            } else {
                if grokStart == nil { grokStart = now }
                start = grokStart!
            }
            let end: CMTime
            if let e = t.end {
                end = max(start, CMTime(seconds: max(0, e), preferredTimescale: 1000))
            } else {
                end = max(start, now)
            }
            if done { grokStart = nil }
            return CMTimeRange(start: start, end: end)
        }
        got(trimmed, range, done)
    }

    func got(_ raw: String, _ range: CMTimeRange, _ final: Bool) {
        let new: (String, Int)? = lock.withLock {
            let slack = CMTime(value: 1, timescale: 40)
            if range.start < hard - slack { return nil }                // words from before a question are no answer to it, not even in part
            guard let text = left(raw, range.start, range.end, final) else { return nil }
            told = max(told, range.end)
            let piece = Piece(raw: raw, text: text, start: range.start, end: range.end)
            seen.append(piece); if seen.count > 400 { seen.removeFirst(200) }
            let now = Self.join(kept.map(\.text) + [text]).flat
            if final { kept.append(piece) }
            return (now, cuts)
        }
        if let (all, age) = new, !all.isEmpty { heard(Words.mend(all), age) }
    }

    /// What of this piece was not dealt with yet. It may have begun before that, so that old words are in it.
    private func left(_ raw: String, _ start: CMTime, _ end: CMTime, _ final: Bool) -> String? {
        Self.rest(raw, start.seconds, end.seconds, from: from.seconds, final: final, old: seen.last { $0.end <= from + CMTime(value: 1, timescale: 40) && abs(($0.start - start).seconds) < 0.3 }?.raw)
    }
    /// `old`: how the same piece read when it was dealt with. "Next song" that is heard once more, a little longer, is not a second command.
    static func rest(_ text: String, _ start: Double, _ end: Double, from: Double, final: Bool, old: String?) -> String? {
        let slack = 0.025
        if end <= from + slack { return nil }
        if from - start <= slack { return text }
        guard final else { return nil }                     // what is still open will be cut in two
        if let old {
            let a = Words.clean(old), all = text.split(whereSeparator: \.isWhitespace).map(String.init)
            var had: [String] = [], i = 0
            while i < all.count, had.count < a.count || Words.clean(all[i]).isEmpty { had += Words.clean(all[i]); i += 1 }          // "… Undo." is one word in two pieces
            if !a.isEmpty, had == a { return i < all.count ? " " + all[i...].joined(separator: " ") : nil }
        }
        return from - start > end - from ? nil : text
    }

    /// Up to where the words told so far go.
    public var place: CMTime { lock.withLock { told } }
    /// What was heard so far has been dealt with. From here on, only what comes next counts. With a `place`, only up to there: what was said after it stays, and is told again.
    /// `question`: nothing that began before now may count.
    /// Gives what is left. `tell`: also through `heard`.
    @discardableResult public func cut(_ place: CMTime? = nil, question: Bool = false, tell: Bool = true) -> String {
        let (a, at, rest, age) = lock.withLock { () -> (SpeechAnalyzer?, CMTime, String, Int) in
            // What was told may end a little after the sound that was counted.
            let now = max(clock, told); from = max(from, min(place ?? now, now)); cuts += 1
            kept = place == nil ? [] : kept.compactMap { p in left(p.raw, p.start, p.end, true).map { Piece(raw: p.raw, text: $0, start: p.start, end: p.end) } }
            if let i = seen.lastIndex(where: { $0.end <= from }), i > 0 { seen.removeFirst(i) }
            if question { hard = from; gate.reset() }
            return (analyzer, min(from, clock), Self.join(kept.map(\.text)).flat, cuts)
        }
        let more = rest.isEmpty ? "" : Words.mend(rest)
        if tell, !more.isEmpty { heard(more, age) }
        Task { try? await a?.finalize(through: at) }
        return more
    }

    /// Names on the screen and of the apps here, so that they are written the way they are spelled. They stay on this Mac and are never sent to external STT providers.
    public func expect(_ names: [String]) {
        let a = lock.withLock { () -> SpeechAnalyzer? in
            guard _engine == .local else { hints = []; return nil }
            hints = names
            return analyzer
        }
        guard let a else { return }
        Task { try? await a.setContext(Self.context(names)) }
    }
    private static func context(_ names: [String]) -> AnalysisContext {
        let c = AnalysisContext()
        c.contextualStrings[.general] = ["Terp", "TerpPilot", "Safari", "Finder", "Xcode", "Excalidraw", "GitHub", "YouTube", "Codex", "Claude"] + names
        return c
    }

    private func take(_ b: AVAudioPCMBuffer) {
        let (f, put, remote, isPlayback, gating) = lock.withLock { (format, feed, grok, _speaking, _externalGating) }
        guard let f, put != nil || remote != nil else { return }
        let quiet = muted
        var rms: Float = 0
        if !quiet, let c = b.floatChannelData {
            let samples = UnsafeBufferPointer(start: c[0], count: Int(b.frameLength))
            rms = vDSP.rootMeanSquare(samples)
            levels.take(samples, rate: b.format.sampleRate)
        }
        guard !quiet else { return }

        // For external STT, gate out Terp's own TTS playback before doing any format conversion.
        if put == nil, let remote, gating, isPlayback {
            let shouldFlush = lock.withLock { () -> Bool in
                let wasOpen = gate.isOpen
                gate.reset()
                return wasOpen
            }
            if shouldFlush { remote.flush() }
            return
        }

        converting.lock(); defer { converting.unlock() }
        var out = b
        if b.format != f {
            if converter?.inputFormat != b.format || converter?.outputFormat != f { converter = AVAudioConverter(from: b.format, to: f); converter?.primeMethod = .none }
            guard let c = converter, let made = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(Double(b.frameLength) * f.sampleRate / b.format.sampleRate) + 32) else { return }
            var given = false
            c.convert(to: made, error: nil) { _, s in if given { s.pointee = .noDataNow; return nil }; given = true; s.pointee = .haveData; return b }
            out = made
        }
        guard out.frameLength > 0 else { return }
        if let put {
            lock.withLock { clock = clock + CMTime(value: CMTimeValue(out.frameLength), timescale: CMTimeScale(f.sampleRate)) }
            put.yield(AnalyzerInput(buffer: out))
        } else if let remote, let ch = out.int16ChannelData {
            let bytesPerFrame = MemoryLayout<Int16>.size * Int(f.channelCount)
            let rawPCM = Data(bytes: ch[0], count: Int(out.frameLength) * bytesPerFrame)
            let duration = Double(out.frameLength) / f.sampleRate
            let decision: SpeechGate.Decision = lock.withLock {
                guard _externalGating else { return SpeechGate.Decision(send: rawPCM, didClose: false) }
                return gate.process(pcm: rawPCM, rms: rms, duration: duration, playbackActive: _speaking)
            }
            if !decision.send.isEmpty {
                let sentFrames = decision.send.count / bytesPerFrame
                lock.withLock { clock = clock + CMTime(value: CMTimeValue(sentFrames), timescale: CMTimeScale(f.sampleRate)) }
                remote.sendPCM(decision.send)
            }
            if decision.didClose { remote.flush() }
        }
    }

    // Opening and closing take their turns, in the order they were asked for: a quick double tap must not open twice, or leave the microphone on.
    private func inTurn<T: Sendable>(_ f: @escaping @Sendable () async -> T) -> Task<T, Never> {
        lock.withLock {
            let before = line, t = Task { await before?.value; return await f() }
            line = Task { _ = await t.value }
            return t
        }
    }
    public func open() -> Task<Result<Void, Error>, Never> { inTurn { do { try await self.start(); return .success(()) } catch { await self.end(); return .failure(error) } } }
    @discardableResult public func close() -> Task<Void, Never> { inTurn { await self.end() } }
    public func stop() async { await close().value }

    private func start() async throws {
        await end()
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw Down("Allow the microphone in System Settings, Privacy & Security, then try again.") }
        _ = try await listen()
        let e = AVAudioEngine()
        audio = e
        try tap(e)
        // Headphones in or out, another microphone, a call that takes over: the engine stops by itself then, and nobody would notice.
        watch = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e, queue: nil) { [weak self] _ in self?.again(e) }
    }
    private func again(_ e: AVAudioEngine) {
        _ = inTurn {
            guard self.audio === e else { return }
            for wait in [0.1, 0.4, 1.0] {
                try? await Task.sleep(for: .seconds(wait))
                e.inputNode.removeTap(onBus: 0); e.stop()
                if (try? self.tap(e)) != nil { return }
            }
            await self.end()
            self.broke("The microphone went away. Press the key to try again.")
        }
    }
    private func tap(_ e: AVAudioEngine) throws {
        let i = e.inputNode, f = i.outputFormat(forBus: 0)
        guard f.sampleRate > 0, f.channelCount > 0 else { throw Down("No microphone found. Plug one in, then try again.") }
        i.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] b, _ in self?.take(b) }        // nil: whatever the microphone gives at that moment
        e.prepare()
        do { try e.start() } catch { i.removeTap(onBus: 0); throw Down("The microphone could not be opened.") }
    }

    /// The same path with a recording instead of the microphone, at real speed. For tests.
    public func play(_ file: URL, silence: Double = 1.5) async throws {
        _ = try await listen()
        let f = try AVAudioFile(forReading: file), size: AVAudioFrameCount = 1024
        while f.framePosition < f.length {
            guard let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: size) else { return }
            try f.read(into: b, frameCount: size)
            take(b)
            try await Task.sleep(for: .seconds(Double(b.frameLength) / f.processingFormat.sampleRate))
        }
        for _ in 0..<Int(silence * f.processingFormat.sampleRate / Double(size)) {
            guard let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: size) else { return }
            b.frameLength = size
            take(b)
            try await Task.sleep(for: .seconds(Double(size) / f.processingFormat.sampleRate))
        }
    }

    private func end() async {
        if let watch { NotificationCenter.default.removeObserver(watch) }
        watch = nil
        audio?.inputNode.removeTap(onBus: 0); audio?.stop(); audio = nil
        let (a, p, g) = lock.withLock {
            let x = (analyzer, feed, grok)
            analyzer = nil; feed = nil; grok = nil; grokStart = nil; gate.reset(); format = nil; kept = []; seen = []
            return x
        }
        p?.finish()
        reader?.cancel(); reader = nil
        await a?.cancelAndFinishNow()
        g?.close()
        converting.withLock { converter = nil }
        levels.rest()
    }
}
