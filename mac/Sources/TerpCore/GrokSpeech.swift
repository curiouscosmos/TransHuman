import AVFoundation
import Foundation

/// Stateless client for Grok (xAI) Text-to-Speech over HTTPS.
public enum GrokTTS {
    static let voicesURL = URL(string: "https://api.x.ai/v1/tts/voices")!
    static let synthesizeURL = URL(string: "https://api.x.ai/v1/tts")!

    static func voicesRequest(key: String) throws -> URLRequest {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Down("Add your xAI API key in Settings first.") }
        var req = URLRequest(url: voicesURL, timeoutInterval: 15)
        req.httpMethod = "GET"
        req.setValue("Bearer " + trimmed, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        return req
    }

    static func synthesizeRequest(_ text: String, voice: String, key: String) throws -> URLRequest {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Down("Add your xAI API key in Settings first.") }
        var req = URLRequest(url: synthesizeURL, timeoutInterval: 25)
        req.httpMethod = "POST"
        req.setValue("Bearer " + trimmed, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "text": text,
            "voice_id": voice.isEmpty ? "eve" : voice,
            "language": "en",
            "output_format": [
                "codec": "mp3",
                "sample_rate": 24000,
                "bit_rate": 128000,
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    static func parseVoices(_ data: Data) -> [GrokVoice] {
        guard let raw = try? JSONSerialization.jsonObject(with: data) else { return GrokVoice.defaults }
        let items: [[String: Any]]
        if let dict = raw as? [String: Any], let list = dict["voices"] as? [[String: Any]] {
            items = list
        } else if let list = raw as? [[String: Any]] {
            items = list
        } else {
            return GrokVoice.defaults
        }

        let fallbackAbout = Dictionary(uniqueKeysWithValues: GrokVoice.defaults.map { ($0.id.lowercased(), $0.about) })
        var seen = Set<String>()
        var parsed: [GrokVoice] = []
        for item in items {
            let rawId = (item["voice_id"] as? String) ?? (item["id"] as? String) ?? ""
            let id = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id.lowercased()).inserted else { continue }
            let rawName = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = rawName.isEmpty ? id.capital : rawName
            let rawAbout = ((item["tone"] as? String) ?? (item["description"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let about = rawAbout.isEmpty ? (fallbackAbout[id.lowercased()] ?? "") : rawAbout
            parsed.append(GrokVoice(id: id, name: name, about: about))
        }
        return parsed.isEmpty ? GrokVoice.defaults : parsed
    }

    static func httpError(_ code: Int, data: Data) -> Down {
        switch code {
        case 300..<400:
            return Down("xAI tried to redirect the request.")
        case 401, 403:
            return Down("xAI did not accept the API key.")
        case 429:
            return Down("xAI says that is too much right now.")
        default:
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let message = (obj["error"] as? [String: Any])?["message"] as? String
                    ?? (obj["error"] as? String)
                    ?? (obj["message"] as? String)
                if let message, !message.isEmpty {
                    return Down("xAI had a problem: \(message.cut(120))")
                }
            }
            return Down("xAI had a problem (\(code)).")
        }
    }

    private static func urlError(_ error: URLError) -> Down {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .dnsLookupFailed:
            return Down("Could not reach xAI. Check your internet connection.")
        case .timedOut:
            return Down("xAI took too long to answer.")
        default:
            return Down("Could not reach xAI right now.")
        }
    }

    /// Lists available Grok voices. Also acts as a zero-cost API key validation check.
    public static func voices(key: String) async throws -> [GrokVoice] {
        let req = try voicesRequest(key: key)
        do {
            let (data, response) = try await URLSession.shared.data(for: req, delegate: NoRedirectDelegate())
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { throw httpError(code, data: data) }
            return parseVoices(data)
        } catch let e as Down {
            throw e
        } catch let e as URLError where e.code != .cancelled {
            throw urlError(e)
        }
    }

    /// Synthesizes text to 24 kHz MP3 audio bytes via xAI.
    public static func synthesize(_ text: String, voice: String, key: String) async throws -> Data {
        let req = try synthesizeRequest(text, voice: voice, key: key)
        do {
            let (data, response) = try await URLSession.shared.data(for: req, delegate: NoRedirectDelegate())
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { throw httpError(code, data: data) }
            guard !data.isEmpty else { throw Down("xAI returned empty audio.") }
            return data
        } catch let e as Down {
            throw e
        } catch let e as URLError where e.code != .cancelled {
            throw urlError(e)
        }
    }

    /// Splits long texts on sentence boundaries so each TTS request stays well below xAI's character limit and starts quickly.
    public static func chunks(_ text: String, limit: Int = 3500) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let cap = max(1, limit)
        if trimmed.count <= cap { return [trimmed] }

        var out: [String] = []
        var remaining = trimmed[...]

        while !remaining.isEmpty {
            remaining = remaining.drop(while: { $0.isWhitespace })
            guard !remaining.isEmpty else { break }
            if remaining.count <= cap {
                out.append(String(remaining))
                break
            }

            let endIdx = remaining.index(remaining.startIndex, offsetBy: cap)
            let window = remaining[..<endIdx]

            // Prefer splitting at a sentence boundary or newline within the window.
            var cutIdx: Substring.Index?
            var idx = window.endIndex
            while idx > window.startIndex {
                idx = window.index(before: idx)
                let ch = window[idx]
                if ch == "\n" {
                    cutIdx = window.index(after: idx)
                    break
                }
                if ch == "." || ch == "!" || ch == "?" {
                    let next = window.index(after: idx)
                    if next == window.endIndex || window[next].isWhitespace {
                        cutIdx = next
                        break
                    }
                }
            }

            // Fall back to a word boundary.
            if cutIdx == nil, let space = window.lastIndex(where: \.isWhitespace), space > window.startIndex {
                cutIdx = window.index(after: space)
            }

            // Hard split if there is no whitespace in the entire window.
            let splitAt = cutIdx ?? endIdx
            let piece = remaining[..<splitAt].trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { out.append(piece) }
            remaining = remaining[splitAt...]
        }

        return out
    }
}

/// Streaming WebSocket client for Grok (xAI) Speech-to-Text (16 kHz mono signed 16-bit PCM).
public final class GrokSTT: @unchecked Sendable {
    public static let audioFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    static let frameBytes = 3200 // 100 ms at 16 kHz, 1 channel, 16-bit PCM

    public struct Transcript: Equatable, Sendable {
        public let text: String
        public let start: Double?
        public let end: Double?
        public let isFinal: Bool
        public let speechFinal: Bool

        public init(text: String, start: Double? = nil, end: Double? = nil, isFinal: Bool = false, speechFinal: Bool = false) {
            self.text = text
            self.start = start
            self.end = end
            self.isFinal = isFinal
            self.speechFinal = speechFinal
        }
    }

    public enum Event: Equatable, Sendable {
        case ready
        case transcript(Transcript)
        case error(String)
        case ignored
    }

    public var onTranscript: @Sendable (Transcript) -> Void = { _ in }
    public var onError: @Sendable (String) -> Void = { _ in }

    private let key: String
    private let lock = NSLock()
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var receiver: Task<Void, Never>?
    private var sender: Task<Void, Never>?
    private var pinger: Task<Void, Never>?
    private var outbound: AsyncStream<Data>.Continuation?
    private var pending = Data()
    private var readyWaiter: CheckedContinuation<Void, Error>?
    private var startError: Error?
    private var isReady = false
    private var closed = false

    public init(key: String) {
        self.key = key
    }

    static func request(key: String) throws -> URLRequest {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw Down("Add your xAI API key in Settings, or switch speech recognition to On this Mac.")
        }
        let url = URL(string: "wss://api.x.ai/v1/stt?model=grok-voice-transcribe-2.0&encoding=pcm&sample_rate=16000&interim_results=true&endpointing=400&language=en")!
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Bearer " + trimmed, forHTTPHeaderField: "Authorization")
        return req
    }

    /// Parses a JSON message received from the xAI STT WebSocket.
    public static func parse(_ text: String) -> Event {
        parse(Data(text.utf8))
    }

    public static func parse(_ data: Data) -> Event {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .ignored }
        let payload = (root["data"] as? [String: Any]) ?? root
        let type = ((root["type"] as? String) ?? (payload["type"] as? String) ?? (root["event"] as? String) ?? "").lowercased()

        if type == "transcript.created" {
            return .ready
        }

        if type == "error" || root["error"] != nil || payload["error"] != nil {
            let msg = extractError(root) ?? extractError(payload) ?? "xAI speech recognition returned an error."
            return .error(msg)
        }

        let isTranscriptType = type == "transcript.partial" || type == "transcript" || type == "transcript.done"
        let text = (payload["text"] as? String) ?? (payload["transcript"] as? String) ?? (root["text"] as? String) ?? (root["transcript"] as? String)
        guard isTranscriptType || (type.isEmpty && text != nil) else { return .ignored }

        let speechFinal = (payload["speech_final"] as? Bool) ?? (root["speech_final"] as? Bool) ?? (type == "transcript.done")
        let isFinal = (payload["is_final"] as? Bool) ?? (root["is_final"] as? Bool) ?? speechFinal

        let (wordStart, wordEnd) = wordBounds((payload["words"] as? [[String: Any]]) ?? (root["words"] as? [[String: Any]]))
        let start = wordStart ?? number(payload["start"]) ?? number(root["start"])
        let end = wordEnd
            ?? number(payload["end"])
            ?? number(root["end"])
            ?? start.flatMap { s in (number(payload["duration"]) ?? number(root["duration"])).map { s + $0 } }

        return .transcript(Transcript(text: text ?? "", start: start, end: end, isFinal: isFinal, speechFinal: speechFinal))
    }

    private static func extractError(_ dict: [String: Any]) -> String? {
        if let err = dict["error"] as? [String: Any], let m = err["message"] as? String, !m.isEmpty { return m }
        if let err = dict["error"] as? String, !err.isEmpty { return err }
        if let m = dict["message"] as? String, !m.isEmpty { return m }
        return nil
    }

    private static func number(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        return nil
    }

    private static func wordBounds(_ words: [[String: Any]]?) -> (Double?, Double?) {
        guard let words, !words.isEmpty else { return (nil, nil) }
        let start = words.compactMap { number($0["start"]) }.first
        var end: Double?
        for w in words.reversed() {
            if let e = number(w["end"]) { end = e; break }
            if let s = number(w["start"]), let d = number(w["duration"]) { end = s + d; break }
        }
        return (start, end)
    }

    /// Connects to xAI STT and waits up to 6 seconds for the server ready event.
    public func connect() async throws {
        let req = try Self.request(key: key)
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
        let ws = session.webSocketTask(with: req)
        let (stream, cont) = AsyncStream<Data>.makeStream()

        lock.withLock {
            self.session = session
            self.socket = ws
            self.outbound = cont
            self.pending.removeAll(keepingCapacity: false)
            self.startError = nil
            self.isReady = false
            self.closed = false
        }

        ws.resume()

        let sendTask = Task { [weak self] in
            for await frame in stream {
                guard let self, !Task.isCancelled else { break }
                do {
                    try await ws.send(.data(frame))
                } catch {
                    self.handleFailure(error, ws: ws)
                    break
                }
            }
        }

        let recvTask = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.receiveLoop(ws)
        }

        let pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self, !Task.isCancelled, !self.isClosed else { break }
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    ws.sendPing { error in
                        if let error { self.handleFailure(error, ws: ws) }
                        c.resume()
                    }
                }
            }
        }

        lock.withLock {
            self.sender = sendTask
            self.receiver = recvTask
            self.pinger = pingTask
        }

        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            _ = self?.failReady(Down("xAI speech recognition did not respond in time."))
        }
        defer { timeout.cancel() }

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    let immediate: Result<Void, Error>? = lock.withLock {
                        if let err = startError { return .failure(err) }
                        if closed { return .failure(CancellationError()) }
                        if isReady { return .success(()) }
                        readyWaiter = cont
                        return nil
                    }
                    if let immediate {
                        cont.resume(with: immediate)
                    }
                }
            } onCancel: {
                self.close()
            }
        } catch {
            close()
            throw error
        }
    }

    /// Buffers raw 16 kHz Int16 PCM bytes and transmits them in ~100 ms (3,200-byte) WebSocket frames.
    public func sendPCM(_ data: Data) {
        guard !data.isEmpty else { return }
        let (frames, cont): ([Data], AsyncStream<Data>.Continuation?) = lock.withLock {
            guard !closed, let cont = outbound else { return ([], nil) }
            pending.append(data)
            var ready: [Data] = []
            while pending.count >= Self.frameBytes {
                ready.append(Data(pending.prefix(Self.frameBytes)))
                pending.removeFirst(Self.frameBytes)
            }
            return (ready, cont)
        }
        guard let cont else { return }
        for frame in frames { cont.yield(frame) }
    }

    /// Sends any remaining buffered PCM bytes (< 100 ms) immediately, e.g. when the VAD gate closes after speech.
    public func flush() {
        let (tail, cont): (Data?, AsyncStream<Data>.Continuation?) = lock.withLock {
            guard !closed, !pending.isEmpty, let cont = outbound else { return (nil, nil) }
            let data = pending
            pending.removeAll(keepingCapacity: false)
            return (data, cont)
        }
        if let tail, let cont { cont.yield(tail) }
    }

    public func close() {
        let (ws, sess, sendTask, recvTask, pingTask, cont, waiter) = lock.withLock {
            () -> (URLSessionWebSocketTask?, URLSession?, Task<Void, Never>?, Task<Void, Never>?, Task<Void, Never>?, AsyncStream<Data>.Continuation?, CheckedContinuation<Void, Error>?) in
            let wasClosed = closed
            closed = true
            let out = (socket, session, sender, receiver, pinger, outbound, readyWaiter)
            socket = nil; session = nil; sender = nil; receiver = nil; pinger = nil; outbound = nil; readyWaiter = nil
            pending.removeAll(keepingCapacity: false)
            return wasClosed ? (nil, nil, nil, nil, nil, nil, out.6) : out
        }
        waiter?.resume(throwing: CancellationError())
        cont?.finish()
        pingTask?.cancel()
        sendTask?.cancel()
        recvTask?.cancel()
        if let ws {
            ws.send(.string(#"{"type":"audio.done"}"#)) { _ in }
            ws.cancel(with: .normalClosure, reason: nil)
        }
        sess?.invalidateAndCancel()
    }

    private var isClosed: Bool { lock.withLock { closed } }

    private func markReady() {
        let waiter: CheckedContinuation<Void, Error>? = lock.withLock {
            guard !closed else { return nil }
            isReady = true
            let w = readyWaiter
            readyWaiter = nil
            return w
        }
        waiter?.resume()
    }

    private func failReady(_ error: Error) -> Bool {
        let (waiter, wasReady): (CheckedContinuation<Void, Error>?, Bool) = lock.withLock {
            let already = isReady
            if !already && startError == nil { startError = error }
            let w = readyWaiter
            readyWaiter = nil
            return (w, already)
        }
        waiter?.resume(throwing: error)
        return wasReady
    }

    private func receiveLoop(_ ws: URLSessionWebSocketTask) async {
        while !Task.isCancelled && !isClosed {
            do {
                let message = try await ws.receive()
                let event: Event
                switch message {
                case .string(let text): event = Self.parse(text)
                case .data(let data): event = Self.parse(data)
                @unknown default: event = .ignored
                }
                switch event {
                case .ready:
                    markReady()
                case .transcript(let t):
                    markReady()
                    onTranscript(t)
                case .error(let msg):
                    let err = Down("xAI speech error: \(msg.cut(120))")
                    let wasReady = failReady(err)
                    if wasReady && !isClosed {
                        close()
                        onError(err.description)
                    }
                    return
                case .ignored:
                    break
                }
            } catch {
                handleFailure(error, ws: ws)
                return
            }
        }
    }

    private func handleFailure(_ error: Error, ws: URLSessionWebSocketTask) {
        guard !isClosed else { return }
        let code = (ws.response as? HTTPURLResponse)?.statusCode ?? 0
        let msg: String
        switch code {
        case 401, 403:
            msg = "xAI did not accept the API key."
        case 429:
            msg = "xAI says that is too much right now."
        default:
            if let urlErr = error as? URLError, [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .networkConnectionLost].contains(urlErr.code) {
                msg = "Could not reach xAI. Check your internet connection."
            } else {
                msg = "xAI speech recognition disconnected. Try again."
            }
        }
        let wasReady = failReady(Down(msg))
        if wasReady && !isClosed {
            close()
            onError(msg)
        }
    }
}
