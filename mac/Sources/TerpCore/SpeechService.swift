import Foundation

/// Where speech recognition or speech synthesis runs.
public enum SpeechMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case local, external
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .local: "On this Mac"
        case .external: "External"
        }
    }
}

/// External providers for speech recognition and speech synthesis.
public enum ExternalSpeechProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case grok
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .grok: "Grok (xAI)"
        }
    }
    public var keychainAccount: String {
        switch self {
        case .grok: "xai"
        }
    }
    public var sttNotice: String {
        switch self {
        case .grok: "Your microphone audio is sent to xAI only when you speak (silence and Terp's replies are gated)."
        }
    }
    public var ttsNotice: String {
        switch self {
        case .grok: "Spoken replies are sent to xAI to turn into speech."
        }
    }
}

/// Metadata for a Grok (xAI) Text-to-Speech voice.
public struct GrokVoice: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let about: String

    public init(id: String, name: String, about: String = "") {
        self.id = id
        self.name = name
        self.about = about
    }

    public static let defaults: [GrokVoice] = [
        GrokVoice(id: "eve", name: "Eve", about: "Energetic and upbeat"),
        GrokVoice(id: "ara", name: "Ara", about: "Warm and conversational"),
        GrokVoice(id: "rex", name: "Rex", about: "Confident and clear"),
        GrokVoice(id: "sal", name: "Sal", about: "Smooth and balanced"),
        GrokVoice(id: "leo", name: "Leo", about: "Authoritative and strong"),
    ]
}

/// Blocks HTTP redirects so API keys and audio/text payloads never leave the expected host.
public final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public override init() { super.init() }
    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

/// Client-side Voice Activity Detection (VAD) and TTS-playback gate for external STT streams.
/// Suppresses room silence and Terp's own spoken replies while keeping a short pre-roll (so word
/// beginnings are never clipped) and a hangover tail (so server-side endpointing can finalize cleanly).
public struct SpeechGate: Sendable {
    public struct Decision: Equatable, Sendable {
        /// PCM bytes to transmit now (empty when gated).
        public let send: Data
        /// True on the exact transition from open to closed so the transport can flush buffered tail bytes.
        public let didClose: Bool
    }

    public let minThreshold: Float
    public let noiseMultiplier: Float
    public let hysteresis: Float
    public let hangoverSeconds: Double
    public let preRollBytes: Int

    public private(set) var isOpen = false
    public private(set) var noiseFloor: Float
    private var hangoverLeft: Double = 0
    private var preRoll = Data()

    public init(
        minThreshold: Float = 0.010,
        noiseMultiplier: Float = 2.5,
        hysteresis: Float = 0.7,
        hangoverSeconds: Double = 0.75,
        preRollBytes: Int = 6400, // ~200 ms at 16 kHz, mono, Int16
        initialNoiseFloor: Float = 0.005
    ) {
        self.minThreshold = minThreshold
        self.noiseMultiplier = noiseMultiplier
        self.hysteresis = hysteresis
        self.hangoverSeconds = hangoverSeconds
        self.preRollBytes = max(0, preRollBytes)
        self.noiseFloor = initialNoiseFloor
    }

    /// Current RMS threshold required to open the gate.
    public var threshold: Float {
        max(minThreshold, noiseFloor * noiseMultiplier)
    }

    /// Drops buffered pre-roll and closes the gate (used on mute, playback start, or approval cuts).
    public mutating func reset() {
        isOpen = false
        hangoverLeft = 0
        preRoll.removeAll(keepingCapacity: false)
    }

    /// Evaluates one chunk of PCM audio with its measured RMS loudness and duration.
    /// - Parameters:
    ///   - pcm: Converted PCM16 bytes for the remote STT stream.
    ///   - rms: Root-mean-square amplitude of the input buffer (`0...1`).
    ///   - duration: Duration of this chunk in seconds.
    ///   - playbackActive: True while Terp is speaking its own reply (or in the post-speech echo window).
    public mutating func process(pcm: Data, rms: Float, duration: Double, playbackActive: Bool) -> Decision {
        if playbackActive {
            let wasOpen = isOpen
            reset()
            return Decision(send: Data(), didClose: wasOpen)
        }

        let openAt = threshold
        let keepAt = openAt * hysteresis

        if isOpen {
            if rms >= keepAt {
                hangoverLeft = hangoverSeconds
                return Decision(send: pcm, didClose: false)
            }
            hangoverLeft -= max(0, duration)
            if hangoverLeft > 0 {
                return Decision(send: pcm, didClose: false)
            }
            // Transition open -> closed after sending the final hangover chunk so server endpointing fires.
            isOpen = false
            hangoverLeft = 0
            preRoll.removeAll(keepingCapacity: false)
            return Decision(send: pcm, didClose: true)
        } else {
            if rms >= openAt {
                isOpen = true
                hangoverLeft = hangoverSeconds
                var payload = preRoll
                preRoll.removeAll(keepingCapacity: false)
                payload.append(pcm)
                return Decision(send: payload, didClose: false)
            }
            // Slowly adapt noise floor while silent so fan/AC hum doesn't hold the gate open.
            let updated = noiseFloor * 0.96 + rms * 0.04
            noiseFloor = min(0.03, max(0.0015, updated))
            appendPreRoll(pcm)
            return Decision(send: Data(), didClose: false)
        }
    }

    private mutating func appendPreRoll(_ pcm: Data) {
        guard preRollBytes > 0, !pcm.isEmpty else { return }
        if pcm.count >= preRollBytes {
            preRoll = Data(pcm.suffix(preRollBytes))
            return
        }
        preRoll.append(pcm)
        if preRoll.count > preRollBytes {
            preRoll.removeFirst(preRoll.count - preRollBytes)
        }
    }
}
