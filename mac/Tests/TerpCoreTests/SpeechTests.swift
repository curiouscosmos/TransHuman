import CoreMedia
import Foundation
import Testing
@testable import TerpCore

@Suite struct SpeechTests {
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(String, Int)] = []
        var all: [(String, Int)] { lock.withLock { items } }
        var texts: [String] { lock.withLock { items.map(\.0) } }
        func add(_ text: String, _ age: Int) { lock.withLock { items.append((text, age)) } }
    }

    // MARK: - Grok STT JSON parser

    @Test func grokSTTParserEvents() {
        #expect(GrokSTT.parse(#"{"type":"transcript.created","session_id":"abc"}"#) == .ready)

        let partial = GrokSTT.parse(#"{"type":"transcript.partial","text":"open cal","is_final":false,"start":0.2,"duration":0.6}"#)
        #expect(partial == .transcript(.init(text: "open cal", start: 0.2, end: 0.8, isFinal: false, speechFinal: false)))

        let finalWords = GrokSTT.parse(#"{"type":"transcript.partial","text":"open Calculator","is_final":true,"speech_final":true,"words":[{"word":"open","start":0.25,"duration":0.3},{"word":"Calculator","start":0.6,"end":1.35}]}"#)
        #expect(finalWords == .transcript(.init(text: "open Calculator", start: 0.25, end: 1.35, isFinal: true, speechFinal: true)))

        let done = GrokSTT.parse(#"{"type":"transcript.done","transcript":"next song","words":[{"word":"next","start":1.0,"duration":0.25},{"word":"song","start":1.25,"duration":0.5}]}"#)
        #expect(done == .transcript(.init(text: "next song", start: 1.0, end: 1.75, isFinal: true, speechFinal: true)))

        let wrapped = GrokSTT.parse(#"{"type":"transcript","data":{"transcript":"volume up","is_final":true,"start":2.0,"end":2.9}}"#)
        #expect(wrapped == .transcript(.init(text: "volume up", start: 2.0, end: 2.9, isFinal: true, speechFinal: false)))

        let wrappedCreated = GrokSTT.parse(#"{"data":{"type":"transcript.created"}}"#)
        #expect(wrappedCreated == .ready)

        #expect(GrokSTT.parse(#"{"type":"error","message":"Unauthorized"}"#) == .error("Unauthorized"))
        #expect(GrokSTT.parse(#"{"error":{"message":"Quota exceeded"}}"#) == .error("Quota exceeded"))
        #expect(GrokSTT.parse(#"{"type":"keepalive"}"#) == .ignored)
        #expect(GrokSTT.parse("not valid json {{{") == .ignored)
    }

    @Test func grokSTTRequestValidation() throws {
        #expect(throws: Down.self) { try GrokSTT.request(key: "   ") }

        let req = try GrokSTT.request(key: "xai-test-key")
        let url = try #require(req.url)
        #expect(url.scheme == "wss")
        #expect(url.host == "api.x.ai")
        #expect(url.path == "/v1/stt")
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(items["model"] == "grok-voice-transcribe-2.0")
        #expect(items["encoding"] == "pcm")
        #expect(items["sample_rate"] == "16000")
        #expect(items["interim_results"] == "true")
        #expect(items["endpointing"] == "400")
        #expect(items["language"] == "en")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer xai-test-key")
    }

    // MARK: - Grok STT + Ears integration

    @Test func grokMultiChunkSpacing() {
        let ears = Ears()
        let got = Collector()
        ears.heard = { got.add($0, $1) }

        ears.got(GrokSTT.Transcript(text: "open", start: 0.1, end: 0.5, isFinal: true, speechFinal: false))
        ears.got(GrokSTT.Transcript(text: "calculator", start: 0.6, end: 1.2, isFinal: true, speechFinal: true))

        #expect(got.texts == ["open", "open calculator"])
        #expect(Ears.join(["Hello", ", world"]) == "Hello, world")
        #expect(Ears.join(["open", "calculator"]) == "open calculator")
    }

    @Test func grokApprovalQuestionCutBlocksPreQuestionSpeech() {
        let ears = Ears()
        let got = Collector()
        ears.heard = { got.add($0, $1) }

        // User spoke before an approval prompt appeared at t = 2.0
        ears.advanceClock(seconds: 2.0)
        ears.cut(question: true)

        // Late explicit-timestamp transcript from before the question must be ignored
        ears.got(GrokSTT.Transcript(text: "yes", start: 1.2, end: 2.2, isFinal: true, speechFinal: true))
        #expect(got.texts.isEmpty)

        // Speech starting after the question is accepted
        ears.advanceClock(seconds: 1.0)
        ears.got(GrokSTT.Transcript(text: "no", start: 2.4, end: 2.9, isFinal: true, speechFinal: true))
        #expect(got.texts == ["no"])
    }

    @Test func grokApprovalQuestionCutBlocksOmittedTimestampPreQuestionSpeech() {
        let ears = Ears()
        let got = Collector()
        ears.heard = { got.add($0, $1) }

        // Utterance starts at t = 1.0 without server timestamps
        ears.advanceClock(seconds: 1.0)
        ears.got(GrokSTT.Transcript(text: "yes", start: nil, end: nil, isFinal: false, speechFinal: false))
        #expect(got.texts == ["yes"])

        // Question appears at t = 2.0
        ears.advanceClock(seconds: 1.0)
        ears.cut(question: true)

        // Late finalization of the pre-question utterance (still without timestamps) must be blocked
        ears.advanceClock(seconds: 0.3)
        ears.got(GrokSTT.Transcript(text: "yes do it", start: nil, end: nil, isFinal: true, speechFinal: true))
        #expect(got.texts == ["yes"])

        // New utterance starting after the question (t = 2.5) is accepted
        ears.advanceClock(seconds: 0.2)
        ears.got(GrokSTT.Transcript(text: "no", start: nil, end: nil, isFinal: true, speechFinal: true))
        #expect(got.texts == ["yes", "no"])
    }

    @Test func grokEarlyReflexSlicingPreventsDuplicateCommand() {
        let ears = Ears()
        ears.got(GrokSTT.Transcript(text: "Next song", start: 0.2, end: 1.0, isFinal: false, speechFinal: false))
        #expect(ears.cut(CMTime(seconds: 1.0, preferredTimescale: 1000)) == "")

        ears.got(GrokSTT.Transcript(text: "Next song, open Notes", start: 0.2, end: 2.4, isFinal: true, speechFinal: true))
        #expect(ears.cut(CMTime(seconds: 1.0, preferredTimescale: 1000)) == "open Notes")
        #expect(ears.cut(CMTime(seconds: 2.4, preferredTimescale: 1000)) == "")
    }

    @Test func expectHintsStayOffExternalSTT() {
        let ears = Ears()
        ears.expect(["SecretButton", "BankBalance"])
        #expect(ears.storedHints == ["SecretButton", "BankBalance"])

        // Switching to Grok clears any previously stored hints
        ears.engine = .grok(key: "xai-test")
        #expect(ears.storedHints.isEmpty)

        // New hints are ignored while engine is .grok
        ears.expect(["AccountNumber", "PasswordField"])
        #expect(ears.storedHints.isEmpty)
    }

    // MARK: - Grok TTS requests, voice catalog, errors & chunker

    @Test func grokTTSRequests() throws {
        #expect(throws: Down.self) { try GrokTTS.synthesizeRequest("Hello", voice: "eve", key: "") }
        #expect(throws: Down.self) { try GrokTTS.voicesRequest(key: "   ") }

        let vReq = try GrokTTS.voicesRequest(key: "xai-key")
        #expect(vReq.httpMethod == "GET")
        #expect(vReq.url?.absoluteString == "https://api.x.ai/v1/tts/voices")
        #expect(vReq.value(forHTTPHeaderField: "Authorization") == "Bearer xai-key")

        let sReq = try GrokTTS.synthesizeRequest("Hello world.", voice: "ara", key: "xai-key")
        #expect(sReq.httpMethod == "POST")
        #expect(sReq.url?.absoluteString == "https://api.x.ai/v1/tts")
        #expect(sReq.value(forHTTPHeaderField: "Authorization") == "Bearer xai-key")
        #expect(sReq.value(forHTTPHeaderField: "Content-Type") == "application/json")

        let bodyData = try #require(sReq.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(body["text"] as? String == "Hello world.")
        #expect(body["voice_id"] as? String == "ara")
        #expect(body["language"] as? String == "en")
        let fmt = try #require(body["output_format"] as? [String: Any])
        #expect(fmt["codec"] as? String == "mp3")
        #expect(fmt["sample_rate"] as? Int == 24000)
        #expect(fmt["bit_rate"] as? Int == 128000)

        // Empty voice defaults to "eve"
        let defaultReq = try GrokTTS.synthesizeRequest("Hi", voice: "", key: "xai-key")
        let defaultData = try #require(defaultReq.httpBody)
        let defaultBody = try #require(try JSONSerialization.jsonObject(with: defaultData) as? [String: Any])
        #expect(defaultBody["voice_id"] as? String == "eve")
    }

    @Test func grokTTSVoiceListParser() {
        let json = """
        {
          "voices": [
            {"voice_id": "eve", "name": "Eve", "tone": "Bright and lively"},
            {"voice_id": "rex", "name": "Rex"},
            {"voice_id": "nova"},
            {"voice_id": "eve", "name": "Duplicate Eve"}
          ]
        }
        """
        let voices = GrokTTS.parseVoices(Data(json.utf8))
        #expect(voices.count == 3)
        #expect(voices[0] == GrokVoice(id: "eve", name: "Eve", about: "Bright and lively"))
        #expect(voices[1] == GrokVoice(id: "rex", name: "Rex", about: "Confident and clear"))
        #expect(voices[2] == GrokVoice(id: "nova", name: "Nova", about: ""))

        // Invalid or empty payloads fall back cleanly to built-in defaults
        #expect(GrokTTS.parseVoices(Data("{}".utf8)) == GrokVoice.defaults)
        #expect(GrokTTS.parseVoices(Data("invalid".utf8)) == GrokVoice.defaults)
        #expect(GrokVoice.defaults.map(\.id) == ["eve", "ara", "rex", "sal", "leo"])
    }

    @Test func grokTTSChunking() {
        #expect(GrokTTS.chunks("   \n  ").isEmpty)
        #expect(GrokTTS.chunks("Short sentence.", limit: 100) == ["Short sentence."])

        // Long text (> 3,500 chars) splits on sentence boundaries without dropping words
        let sentence = "This is a clear test sentence for Grok speech synthesis."
        let longText = Array(repeating: sentence, count: 120).joined(separator: " ")
        #expect(longText.count > 3500)
        let parts = GrokTTS.chunks(longText, limit: 3500)
        #expect(parts.count >= 2)
        #expect(parts.allSatisfy { $0.count <= 3500 && $0.hasSuffix(".") })
        #expect(parts.joined(separator: " ") == longText)

        // Word boundary & hard split fallback
        let noPunct = Array(repeating: "word", count: 30).joined(separator: " ")
        let wordParts = GrokTTS.chunks(noPunct, limit: 25)
        #expect(wordParts.allSatisfy { $0.count <= 25 })
        #expect(wordParts.joined(separator: " ") == noPunct)

        let solid = String(repeating: "a", count: 55)
        let solidParts = GrokTTS.chunks(solid, limit: 20)
        #expect(solidParts.map(\.count) == [20, 20, 15])
        #expect(solidParts.joined() == solid)
    }

    @Test func grokHTTPErrorMessages() {
        #expect(GrokTTS.httpError(401, data: Data()).description.contains("API key"))
        #expect(GrokTTS.httpError(403, data: Data()).description.contains("API key"))
        #expect(GrokTTS.httpError(429, data: Data()).description.contains("too much"))
        #expect(GrokTTS.httpError(302, data: Data()).description.contains("redirect"))
        #expect(GrokTTS.httpError(500, data: Data(#"{"error":{"message":"backend down"}}"#.utf8)).description.contains("backend down"))
    }

    // MARK: - Enum & model coding

    @Test func speechEnumsRoundTrip() throws {
        let encoder = JSONEncoder(), decoder = JSONDecoder()

        for mode in SpeechMode.allCases {
            let data = try encoder.encode(mode)
            #expect(try decoder.decode(SpeechMode.self, from: data) == mode)
        }
        #expect(SpeechMode.local.title == "On this Mac")
        #expect(SpeechMode.external.title == "External")

        for provider in ExternalSpeechProvider.allCases {
            let data = try encoder.encode(provider)
            #expect(try decoder.decode(ExternalSpeechProvider.self, from: data) == provider)
        }
        #expect(ExternalSpeechProvider.grok.keychainAccount == "xai")
        #expect(ExternalSpeechProvider.grok.sttNotice.contains("xAI"))
        #expect(ExternalSpeechProvider.grok.ttsNotice.contains("xAI"))
    }

    // MARK: - Wake & stop-listening phrases

    @Test func phraseClampingEnforcesMax20Chars() {
        #expect(Words.maxPhraseLength == 20)
        #expect(Words.clampPhrase("Hey Wiki") == "Hey Wiki")
        #expect(Words.clampPhrase("12345678901234567890") == "12345678901234567890")
        #expect(Words.clampPhrase("12345678901234567890EXTRA") == "12345678901234567890")
        #expect(Words.clampPhrase("Hey\nWiki\r\nnow") == "Hey Wiki now")
    }

    @Test func wakePhraseExtraction() {
        // Standalone wake phrase
        #expect(Words.extractAfterWake("Hey Wiki", phrase: "Hey Wiki") == "")
        #expect(Words.extractAfterWake("hey, wiki!", phrase: "Hey Wiki") == "")
        #expect(Words.extractAfterWake("Hey-Wiki...", phrase: "Hey Wiki") == "")

        // Inline command preserves original casing and punctuation
        #expect(Words.extractAfterWake("Hey Wiki, open Calculator", phrase: "Hey Wiki") == "open Calculator")
        #expect(Words.extractAfterWake("Hey, Wiki! Search YouTube for Lo-Fi", phrase: "Hey Wiki") == "Search YouTube for Lo-Fi")

        // Ambient speech before wake phrase still triggers in standby (leadingOnly: false)
        #expect(Words.extractAfterWake("yeah so hey wiki turn volume to 30", phrase: "Hey Wiki") == "turn volume to 30")

        // Leading-only mode avoids stripping wake phrase from the middle of a command when already awake
        #expect(Words.extractAfterWake("write a note saying Hey Wiki", phrase: "Hey Wiki", leadingOnly: true) == nil)
        #expect(Words.extractAfterWake("okay hey wiki open Notes", phrase: "Hey Wiki", leadingOnly: true) == "open Notes")

        // Whole-word boundary safety & non-matches
        #expect(Words.extractAfterWake("Hey Wikipedia", phrase: "Hey Wiki") == nil)
        #expect(Words.extractAfterWake("Hello world", phrase: "Hey Wiki") == nil)
        #expect(Words.extractAfterWake("Hey Wiki", phrase: "") == nil)
        #expect(Words.extractAfterWake("Hey Wiki", phrase: "   ") == nil)

        // Custom wake phrases
        #expect(Words.extractAfterWake("Computer, play jazz", phrase: "Computer") == "play jazz")
        #expect(Words.extractAfterWake("Yo Jarvis open Xcode", phrase: "Yo Jarvis") == "open Xcode")
    }

    @Test func stopListeningPhraseMatching() {
        // Default "Stop listening" and natural lead/trail phrasing
        #expect(Words.matchesStopPhrase("Stop listening", phrase: "Stop listening"))
        #expect(Words.matchesStopPhrase("Okay, stop listening please.", phrase: "Stop listening"))
        #expect(Words.matchesStopPhrase("All right, stop listening", phrase: "Stop listening"))
        #expect(Words.matchesStopPhrase("Yeah, can you stop listening now", phrase: "Stop listening"))
        #expect(Words.matchesStopPhrase("Hey Wiki, stop listening", phrase: "Stop listening"))
        #expect(Words.matchesStopPhrase("Terp, stop listening please", phrase: "Stop listening"))

        // Custom phrases (including ones that contain filler words or single-word phrases like "Stop")
        #expect(Words.matchesStopPhrase("Bye Wiki", phrase: "Bye Wiki"))
        #expect(Words.matchesStopPhrase("please over and out thanks", phrase: "Over and out"))
        #expect(Words.matchesStopPhrase("Okay now", phrase: "Okay now"))
        #expect(Words.matchesStopPhrase("Stop", phrase: "Stop"))

        // Rejects questions, commands mentioning the phrase, unrelated sentences, and empty phrases
        #expect(!Words.matchesStopPhrase("Did it stop listening?", phrase: "Stop listening"))
        #expect(!Words.matchesStopPhrase("Did it stop listening", phrase: "Stop listening"))
        #expect(!Words.matchesStopPhrase("How do I stop listening", phrase: "Stop listening"))
        #expect(!Words.matchesStopPhrase("How do I stop listening to this podcast", phrase: "Stop listening"))
        #expect(!Words.matchesStopPhrase("Write a note that says stop listening", phrase: "Stop listening"))
        #expect(!Words.matchesStopPhrase("Stop", phrase: "Stop listening"))
        #expect(!Words.matchesStopPhrase("Please don't stop", phrase: "Stop"))
        #expect(!Words.matchesStopPhrase("Stop listening", phrase: ""))
        #expect(!Words.matchesStopPhrase("Stop listening", phrase: "   "))
    }

    // MARK: - Silence gating (VAD) & TTS-playback gating

    @Test func speechGateSuppressesSilenceAndFlushesPreRollOnSpeech() {
        var gate = SpeechGate(minThreshold: 0.010, noiseMultiplier: 2.5, hysteresis: 0.7, hangoverSeconds: 0.75, preRollBytes: 6, initialNoiseFloor: 0.004)
        let s1 = Data([1, 2, 3, 4])
        let s2 = Data([5, 6, 7, 8])
        let voice = Data([9, 10, 11, 12])

        // Quiet chunks stay gated and only populate the bounded 6-byte pre-roll buffer
        let d1 = gate.process(pcm: s1, rms: 0.002, duration: 0.1, playbackActive: false)
        #expect(d1 == .init(send: Data(), didClose: false))
        #expect(!gate.isOpen)

        let d2 = gate.process(pcm: s2, rms: 0.003, duration: 0.1, playbackActive: false)
        #expect(d2 == .init(send: Data(), didClose: false))
        #expect(!gate.isOpen)

        // Speech onset opens the gate and prepends the last 6 bytes of pre-roll ([3,4,5,6,7,8]) ahead of voice
        let d3 = gate.process(pcm: voice, rms: 0.05, duration: 0.1, playbackActive: false)
        #expect(gate.isOpen)
        #expect(d3 == .init(send: Data([3, 4, 5, 6, 7, 8, 9, 10, 11, 12]), didClose: false))
    }

    @Test func speechGateHangoverClosesAfterTrailingSilence() {
        var gate = SpeechGate(minThreshold: 0.010, noiseMultiplier: 2.5, hysteresis: 0.7, hangoverSeconds: 0.75, preRollBytes: 4, initialNoiseFloor: 0.004)
        let chunk = Data([1, 2, 3, 4])

        // Open gate with speech
        _ = gate.process(pcm: chunk, rms: 0.06, duration: 0.1, playbackActive: false)
        #expect(gate.isOpen)

        // 0.7s of silence stays open so server endpointing (400ms) can finalize
        for _ in 0..<7 {
            let d = gate.process(pcm: chunk, rms: 0.001, duration: 0.1, playbackActive: false)
            #expect(gate.isOpen)
            #expect(d == .init(send: chunk, didClose: false))
        }

        // At 0.8s of silence, gate transitions open -> closed with didClose = true
        let closing = gate.process(pcm: chunk, rms: 0.001, duration: 0.1, playbackActive: false)
        #expect(!gate.isOpen)
        #expect(closing == .init(send: chunk, didClose: true))

        // Subsequent silence transmits zero bytes
        let quiet = gate.process(pcm: chunk, rms: 0.001, duration: 0.1, playbackActive: false)
        #expect(!gate.isOpen)
        #expect(quiet == .init(send: Data(), didClose: false))
    }

    @Test func speechGateDropsAudioDuringTTSPlaybackAndClearsPreRoll() {
        var gate = SpeechGate(minThreshold: 0.010, noiseMultiplier: 2.5, hysteresis: 0.7, hangoverSeconds: 0.75, preRollBytes: 8, initialNoiseFloor: 0.004)
        let pre = Data([1, 2, 3, 4])
        let ttsEcho = Data([99, 99, 99, 99])
        let userVoice = Data([7, 8, 9, 10])

        // Open gate first
        _ = gate.process(pcm: pre, rms: 0.05, duration: 0.1, playbackActive: false)
        #expect(gate.isOpen)

        // Loud TTS playback starts -> gate closes immediately with didClose = true and sends nothing
        let d1 = gate.process(pcm: ttsEcho, rms: 0.25, duration: 0.1, playbackActive: true)
        #expect(!gate.isOpen)
        #expect(d1 == .init(send: Data(), didClose: true))

        // Continued loud TTS playback sends nothing and does not populate pre-roll
        let d2 = gate.process(pcm: ttsEcho, rms: 0.30, duration: 0.1, playbackActive: true)
        #expect(!gate.isOpen)
        #expect(d2 == .init(send: Data(), didClose: false))

        // Once playback finishes, user speech opens cleanly with NO leftover TTS echo in pre-roll
        let d3 = gate.process(pcm: userVoice, rms: 0.06, duration: 0.1, playbackActive: false)
        #expect(gate.isOpen)
        #expect(d3 == .init(send: userVoice, didClose: false))
    }

    @Test func speechGateAdaptsNoiseFloorForSteadyHum() {
        var gate = SpeechGate(minThreshold: 0.010, noiseMultiplier: 2.5, hysteresis: 0.7, hangoverSeconds: 0.75, preRollBytes: 4, initialNoiseFloor: 0.005)
        let hum = Data([1, 2])

        // Steady moderate ambient hum (~0.009, below initial 0.0125 threshold) raises noise floor smoothly
        for _ in 0..<80 {
            let d = gate.process(pcm: hum, rms: 0.009, duration: 0.1, playbackActive: false)
            #expect(!gate.isOpen)
            #expect(d.send.isEmpty)
        }
        #expect(gate.noiseFloor > 0.008)
        #expect(gate.threshold > 0.020)

        // Actual speech above adapted threshold still opens the gate
        let speech = gate.process(pcm: hum, rms: 0.04, duration: 0.1, playbackActive: false)
        #expect(gate.isOpen)
        #expect(!speech.send.isEmpty)
    }
}
