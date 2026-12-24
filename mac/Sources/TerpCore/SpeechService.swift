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
        case .grok: "Your microphone audio is sent to xAI while you talk."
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
