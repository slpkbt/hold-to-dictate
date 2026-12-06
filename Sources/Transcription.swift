import Foundation
import AVFoundation
import Security
import Speech

@MainActor
protocol Transcription: AnyObject {
    var consume: (AVAudioPCMBuffer) -> Void { get }
    func finish()
    func cancel()
}

struct CodexAccount: Decodable {
    struct Tokens: Decodable {
        let access_token: String
        let account_id: String?
    }
    let auth_mode: String?
    let tokens: Tokens

    static func load() throws -> CodexAccount {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let directory = ProcessInfo.processInfo.environment["CODEX_HOME"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? home.appendingPathComponent(".codex", isDirectory: true)
        let path = directory.appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: path),
              let account = try? JSONDecoder().decode(Self.self, from: data),
              account.auth_mode == nil || account.auth_mode == "chatgpt",
              !account.tokens.access_token.isEmpty else {
            throw DictationError("Войдите в Codex через ChatGPT с файловым хранилищем входа.")
        }
        return account
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct Transcript {
    private struct Segment {
        let revision: Int
        let text: String
        let isFinal: Bool
    }

    private var order: [String] = []
    private var segments: [String: Segment] = [:]

    var text: String {
        order.compactMap { segments[$0]?.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    mutating func update(_ event: [String: Any], isFinal: Bool) throws {
        guard let id = event["utterance_id"] as? String,
              let text = event["text"] as? String,
              let revision = event["revision"] as? Int else {
            throw DictationError("Codex вернул незнакомый формат текста.")
        }
        if let current = segments[id] {
            guard !current.isFinal, revision > current.revision || (isFinal && revision == current.revision) else {
                return
            }
        } else {
            order.append(id)
        }
        segments[id] = Segment(revision: revision, text: text, isFinal: isFinal)
    }
}

@MainActor
final class CodexTranscription: Transcription {
    private enum Audio { case samples(Data), finish }

    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private let audio: AsyncStream<Audio>
    private let queue: AsyncStream<Audio>.Continuation
    private var work: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var transcript = Transcript()
    private var finished = false
    private var stopping = false
    private let update: (String) -> Void
    private let complete: (Result<String, Error>) -> Void

    let consume: (AVAudioPCMBuffer) -> Void

    init(update: @escaping (String) -> Void, complete: @escaping (Result<String, Error>) -> Void) throws {
        self.update = update
        self.complete = complete

        let account = try CodexAccount.load()
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 12
        session = URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)

        let url = URL(string: "wss://chatgpt.com/backend-api/dictation/stream?dictation_surface=composer&client_type=desktop")!
        var request = URLRequest(url: url)
        request.setValue("Bearer " + account.tokens.access_token, forHTTPHeaderField: "Authorization")
        request.setValue(account.tokens.account_id, forHTTPHeaderField: "ChatGPT-Account-Id")
        request.setValue("chatgpt-dictation, codex-desktop", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        request.setValue("HoldToDictate/" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
                                               as? String ?? "dev"), forHTTPHeaderField: "User-Agent")
        socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 1_048_576

        (audio, queue) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(256))
        let queue = self.queue
        let encoder = PCMEncoder()
        consume = { buffer in
            guard let bytes = encoder.encode(buffer) else { return }
            if case .dropped = queue.yield(.samples(bytes)) { queue.finish() }
        }
        socket.resume()
        work = Task { [weak self] in await self?.run() }
        armTimeout(12, message: "Codex долго не отвечает. Проверьте сеть и вход в Codex.")
    }

    func finish() {
        guard !finished, !stopping else { return }
        stopping = true
        if case .enqueued = queue.yield(.finish) {
            armTimeout(7, message: "Codex не завершил расшифровку.")
        } else {
            resolve(.failure(DictationError("Не удалось отправить всю запись.")))
        }
    }

    func cancel() {
        finished = true
        queue.finish()
        timeout?.cancel()
        work?.cancel()
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    private func run() async {
        do {
            try await send([
                "type": "session.start",
                "config": [
                    "input_audio_format": "pcm16", "sample_rate_hz": 24_000, "num_channels": 1,
                    "max_buffer_size_bytes": 4_194_304, "max_utterance_duration_ms": 30_000,
                    "session_ttl_ms": 300_000, "provider_mode": "streaming_sse",
                    "transcript_delivery_mode": "segment",
                    "vad": ["type": "server_vad", "threshold": 0.5,
                            "prefix_padding_ms": 300, "silence_duration_ms": 500]
                ]
            ])
            var event = try await receive()
            while event["type"] as? String != "session.started" {
                try handle(event)
                guard !finished else { return }
                event = try await receive()
            }
            if !stopping { timeout?.cancel() }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await self.sendAudio() }
                group.addTask { try await self.receiveTranscript() }
                do {
                    _ = try await group.next()
                    _ = try await group.next()
                } catch {
                    group.cancelAll()
                    self.socket.cancel(with: .goingAway, reason: nil)
                    throw error
                }
            }
            resolve(.success(transcript.text))
        } catch {
            resolve(.failure(error is DictationError ? error : DictationError(
                "Соединение с диктовкой Codex недоступно. Проверьте сеть и вход в Codex."
            )))
        }
    }

    private func sendAudio() async throws {
        for await command in audio {
            switch command {
            case let .samples(bytes):
                try await append(bytes)
            case .finish:
                // Trailing silence lets VAD flush the last utterance as in Codex Desktop.
                try await append(Data(count: 12_000))
                try await send(["type": "session.close"])
                return
            }
        }
        throw DictationError("Не удалось отправить всю запись.")
    }

    private func receiveTranscript() async throws {
        while !Task.isCancelled {
            let event = try await receive()
            if event["type"] as? String == "session.updated",
               let session = event["session"] as? [String: Any], session["status"] as? String == "closed" {
                guard stopping else { throw DictationError("Codex досрочно закрыл диктовку.") }
                return
            }
            try handle(event)
        }
    }

    private func handle(_ event: [String: Any]) throws {
        let type = event["type"] as? String
        switch type {
        case "transcript.segment", "transcript.final":
            try transcript.update(event, isFinal: type == "transcript.final")
            update(transcript.text)
        case "transcript.failed":
            throw DictationError("Codex не смог распознать часть записи.")
        case "error":
            throw DictationError("Codex отклонил сеанс диктовки.")
        case "session.error":
            if event["fatal"] as? Bool != false {
                throw DictationError("Codex отклонил сеанс диктовки.")
            }
        default: break
        }
    }

    private func receive() async throws -> [String: Any] {
        guard case let .string(text) = try await socket.receive(),
              let event = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw DictationError("Codex вернул незнакомый формат ответа.")
        }
        return event
    }

    private func append(_ data: Data) async throws {
        try await send(["type": "audio.append", "audio": data.base64EncodedString()])
    }

    private func send(_ event: [String: Any]) async throws {
        let bytes = try JSONSerialization.data(withJSONObject: event)
        try await socket.send(.string(String(decoding: bytes, as: UTF8.self)))
    }

    private func armTimeout(_ seconds: Int, message: String) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.resolve(.failure(DictationError(message))) }
        }
    }

    private func resolve(_ result: Result<String, Error>) {
        guard !finished else { return }
        cancel()
        complete(result)
    }
}

@MainActor
final class DeviceTranscription: Transcription {
    private let recognizer: SFSpeechRecognizer
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?
    private var timeout: Task<Void, Never>?
    private var finishing = false
    private var latest = ""
    private let complete: (Result<String, Error>) -> Void

    var consume: (AVAudioPCMBuffer) -> Void {
        let request = self.request
        return { request.append($0) }
    }

    init(language: String, update: @escaping (String) -> Void,
         complete: @escaping (Result<String, Error>) -> Void) throws {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)),
              recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
            throw DictationError("Локальное распознавание для этого языка недоступно.")
        }
        self.recognizer = recognizer
        self.complete = complete
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            Task { @MainActor in
                guard let self, self.task != nil else { return }
                if let text {
                    self.latest = text
                    update(text)
                }
                if final || (self.finishing && error != nil && !self.latest.isEmpty) {
                    self.resolve(.success(self.latest))
                } else if error != nil {
                    self.resolve(.failure(DictationError("Локальная расшифровка прервалась.")))
                }
            }
        }
    }

    func finish() {
        finishing = true
        request.endAudio()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled, let self { self.resolve(.success(self.latest)) }
        }
    }

    func cancel() {
        timeout?.cancel()
        task?.cancel()
        task = nil
    }

    private func resolve(_ result: Result<String, Error>) {
        guard task != nil else { return }
        cancel()
        complete(result)
    }
}

struct AntigravityAccount {
    let accessToken: String
    let projectId: String?
    let region: String?
    let authMethod: String?
    let expiry: Date?

    var quotaProject: String? {
        guard let projectId, !projectId.isEmpty,
              authMethod?.lowercased() != "consumer" else { return nil }
        return projectId
    }

    func isExpired(at now: Date = Date()) -> Bool {
        guard let expiry else { return false }
        return expiry <= now.addingTimeInterval(5)
    }

    static func load(now: Date = Date()) throws -> AntigravityAccount {
        var expired: AntigravityAccount?

        if let data = readKeychain(service: "gemini", account: "antigravity"),
           let parsed = parse(data: data) {
            if !parsed.isExpired(at: now) { return parsed }
            expired = parsed
        }

        let file = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("jetski-standalone-oauth-token")
        if let data = try? Data(contentsOf: file), let parsed = parse(data: data) {
            if !parsed.isExpired(at: now) { return parsed }
            if expired == nil { expired = parsed }
        }

        if expired != nil {
            throw DictationError("Сессия Antigravity истекла. Откройте Antigravity, чтобы обновить вход.")
        }
        throw DictationError("Войдите в Antigravity или выберите другой движок в settings.json.")
    }

    static func parse(data: Data) -> AntigravityAccount? {
        guard var raw = String(data: data, encoding: .utf8) else { return nil }
        raw = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        let prefix = "go-keyring-base64:"
        if raw.hasPrefix(prefix) {
            let encoded = String(raw.dropFirst(prefix.count))
            guard let decoded = Data(base64Encoded: encoded),
                  let text = String(data: decoded, encoding: .utf8) else { return nil }
            raw = text
        }
        guard let jsonData = raw.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return nil
        }
        let tokenObj = (root["token"] as? [String: Any]) ?? root
        guard let accessToken = tokenObj["access_token"] as? String,
              !accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let expiry = (tokenObj["expiry"] as? String).flatMap(parseISO8601)
        let projectId = root["project_id"] as? String
        let region = root["region"] as? String
        let authMethod = root["auth_method"] as? String
        return AntigravityAccount(
            accessToken: accessToken,
            projectId: projectId,
            region: region,
            authMethod: authMethod,
            expiry: expiry
        )
    }

    private static func readKeychain(service: String, account: String) -> Data? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, !data.isEmpty else {
            return nil
        }
        return data
    }

    private static func parseISO8601(_ value: String) -> Date? {
        let normalized = normalizeFractionalSeconds(value)
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFrac.date(from: normalized) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }

    private static func normalizeFractionalSeconds(_ value: String) -> String {
        guard let dot = value.firstIndex(of: ".") else { return value }
        var end = value.index(after: dot)
        while end < value.endIndex, value[end].isNumber {
            end = value.index(after: end)
        }
        let digits = value[value.index(after: dot)..<end]
        guard digits.count > 3 else { return value }
        let truncated = digits.prefix(3)
        return String(value[..<dot]) + "." + truncated + String(value[end...])
    }
}

struct AntigravityTranscript {
    private var committed = ""
    private var undecided = ""

    var text: String {
        let residual = Self.undecidedResidual(prefix: committed, draft: undecided)
        if committed.isEmpty { return residual }
        if residual.isEmpty { return committed }
        return Self.joinParts(committed, residual)
    }

    mutating func applyCommitted(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        committed = committed.isEmpty ? trimmed : Self.joinParts(committed, trimmed)
        undecided = ""
    }

    mutating func applyUndecided(_ value: String) {
        undecided = value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func undecidedResidual(prefix: String, draft: String) -> String {
        guard !prefix.isEmpty, !draft.isEmpty else { return draft }
        if draft.lowercased().hasPrefix(prefix.lowercased()) {
            return String(draft.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return draft
    }

    private static func joinParts(_ left: String, _ right: String) -> String {
        guard let last = left.unicodeScalars.last, let first = right.unicodeScalars.first else {
            return left + right
        }
        let noSpaceLeading: Set<UnicodeScalar> = [".", ",", "!", "?", ":", ";", ")", "]", "»", "”"]
        if CharacterSet.whitespacesAndNewlines.contains(last)
            || CharacterSet.whitespacesAndNewlines.contains(first)
            || noSpaceLeading.contains(first)
            || (isSpacelessCJK(last) && isSpacelessCJK(first)) {
            return left + right
        }
        return left + " " + right
    }

    private static func isSpacelessCJK(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (0x3040...0x30FF).contains(v) || (0x3400...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v)
    }
}

enum AntigravityWire {
    struct ServerEvent {
        let setupComplete: Bool
        let committedText: String?
        let undecidedText: String?
        let turnComplete: Bool
    }

    static func frame(_ payload: Data) -> Data {
        var out = Data(capacity: 5 + payload.count)
        out.append(0)
        var length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    static func encodeSetup(model: String) -> Data {
        let aad = fieldVarint(1, 1)
        let realtimeConfig = fieldBytes(6, aad)
        let audioTranscription = fieldBytes(2, Data())
        var setup = Data()
        setup.append(fieldString(1, model))
        setup.append(fieldBytes(5, realtimeConfig))
        setup.append(fieldBytes(8, audioTranscription))
        return frame(fieldBytes(1, setup))
    }

    static func encodeActivityStart() -> Data {
        frame(fieldBytes(3, fieldBytes(5, Data())))
    }

    static func encodeAudioChunk(_ pcm16k: Data) -> Data {
        var blob = Data()
        blob.append(fieldString(1, "audio/pcm;rate=16000"))
        blob.append(fieldBytes(2, pcm16k))
        return frame(fieldBytes(3, fieldBytes(1, blob)))
    }

    static func encodeActivityEnd() -> Data {
        frame(fieldBytes(3, fieldBytes(6, Data())))
    }

    static func encodeAudioStreamEnd() -> Data {
        frame(fieldBytes(3, fieldVarint(2, 1)))
    }

    static func parseFrames(from buffer: inout Data) throws -> [Data] {
        var frames: [Data] = []
        while buffer.count >= 5 {
            let compressed = buffer[buffer.startIndex]
            guard compressed == 0 else {
                throw DictationError("Antigravity вернул сжатый gRPC-фрейм.")
            }
            let b1 = Int(buffer[buffer.index(buffer.startIndex, offsetBy: 1)])
            let b2 = Int(buffer[buffer.index(buffer.startIndex, offsetBy: 2)])
            let b3 = Int(buffer[buffer.index(buffer.startIndex, offsetBy: 3)])
            let b4 = Int(buffer[buffer.index(buffer.startIndex, offsetBy: 4)])
            let length = (b1 << 24) | (b2 << 16) | (b3 << 8) | b4
            guard length >= 0, length <= 1_048_576 else {
                throw DictationError("Antigravity вернул некорректный размер ответа.")
            }
            let total = 5 + length
            guard buffer.count >= total else { break }
            let start = buffer.index(buffer.startIndex, offsetBy: 5)
            let end = buffer.index(buffer.startIndex, offsetBy: total)
            frames.append(Data(buffer[start..<end]))
            buffer.removeFirst(total)
        }
        return frames
    }

    static func decodeServerMessage(_ message: Data) throws -> ServerEvent {
        var setupComplete = false
        var committed: String?
        var undecided: String?
        var turnComplete = false

        var pos = 0
        let bytes = [UInt8](message)
        while pos < bytes.count {
            let tag = try readVarint(bytes, &pos)
            let field = Int(tag >> 3)
            let wire = Int(tag & 7)
            if wire == 2 {
                let slice = try readLengthDelimited(bytes, &pos)
                if field == 1 {
                    setupComplete = true
                } else if field == 2 {
                    try decodeServerContent(slice, committed: &committed, undecided: &undecided, turnComplete: &turnComplete)
                }
            } else {
                try skipField(bytes, wire: wire, &pos)
            }
        }
        return ServerEvent(
            setupComplete: setupComplete,
            committedText: committed,
            undecidedText: undecided,
            turnComplete: turnComplete
        )
    }

    private static func decodeServerContent(_ bytes: [UInt8], committed: inout String?, undecided: inout String?, turnComplete: inout Bool) throws {
        var pos = 0
        while pos < bytes.count {
            let tag = try readVarint(bytes, &pos)
            let field = Int(tag >> 3)
            let wire = Int(tag & 7)
            if wire == 0 {
                let val = try readVarint(bytes, &pos)
                if field == 3 && val != 0 { turnComplete = true }
            } else if wire == 2 {
                let slice = try readLengthDelimited(bytes, &pos)
                if field == 6 { committed = try decodeTranscriptionText(slice) }
                else if field == 11 { undecided = try decodeTranscriptionText(slice) }
            } else {
                try skipField(bytes, wire: wire, &pos)
            }
        }
    }

    private static func decodeTranscriptionText(_ bytes: [UInt8]) throws -> String? {
        var pos = 0
        var text: String?
        while pos < bytes.count {
            let tag = try readVarint(bytes, &pos)
            let field = Int(tag >> 3)
            let wire = Int(tag & 7)
            if wire == 2 {
                let slice = try readLengthDelimited(bytes, &pos)
                if field == 1 { text = String(decoding: slice, as: UTF8.self) }
            } else {
                try skipField(bytes, wire: wire, &pos)
            }
        }
        return text
    }

    private static func fieldVarint(_ fieldNumber: Int, _ value: UInt64) -> Data {
        var out = Data()
        appendVarint(&out, UInt64(fieldNumber << 3))
        appendVarint(&out, value)
        return out
    }

    private static func fieldString(_ fieldNumber: Int, _ value: String) -> Data {
        fieldBytes(fieldNumber, Data(value.utf8))
    }

    private static func fieldBytes(_ fieldNumber: Int, _ value: Data) -> Data {
        var out = Data()
        appendVarint(&out, UInt64((fieldNumber << 3) | 2))
        appendVarint(&out, UInt64(value.count))
        out.append(value)
        return out
    }

    private static func appendVarint(_ out: inout Data, _ value: UInt64) {
        var v = value
        while v >= 0x80 {
            out.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        out.append(UInt8(v))
    }

    private static func readVarint(_ bytes: [UInt8], _ pos: inout Int) throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while pos < bytes.count && shift < 64 {
            let b = bytes[pos]
            pos += 1
            result |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 { return result }
            shift += 7
        }
        throw DictationError("Antigravity вернул некорректный protobuf.")
    }

    private static func readLengthDelimited(_ bytes: [UInt8], _ pos: inout Int) throws -> [UInt8] {
        let len = try readVarint(bytes, &pos)
        guard len <= UInt64(bytes.count - pos) else {
            throw DictationError("Antigravity вернул обрезанный ответ.")
        }
        let count = Int(len)
        let slice = Array(bytes[pos..<(pos + count)])
        pos += count
        return slice
    }

    private static func skipField(_ bytes: [UInt8], wire: Int, _ pos: inout Int) throws {
        switch wire {
        case 0: _ = try readVarint(bytes, &pos)
        case 1: pos += 8
        case 2: _ = try readLengthDelimited(bytes, &pos)
        case 5: pos += 4
        default: throw DictationError("Antigravity вернул неподдерживаемый тип поля.")
        }
        guard pos <= bytes.count else {
            throw DictationError("Antigravity вернул обрезанный ответ.")
        }
    }
}

@MainActor
final class AntigravityTranscription: NSObject, Transcription, URLSessionDataDelegate, StreamDelegate {
    private enum Audio { case samples(Data), finish }

    private static var cachedModel: (model: String, until: Date)?
    private static let fetchConfigURL = URL(string: "https://aicode.googleapis.com/v1alpha:fetchConfig")!
    private static let bidiURL = URL(string: "https://aicode.googleapis.com/google.gca.aicode.v1alpha.PredictionService/BidiGenerateContent")!

    private let account: AntigravityAccount
    private var configSession: URLSession?
    private var streamSession: URLSession?
    private var uploadTask: URLSessionUploadTask?
    private var inputStream: InputStream?
    private var outputStream: OutputStream?
    private var pendingWrite = Data()
    private var shouldCloseWrite = false
    private var receiveBuffer = Data()
    private var setupComplete = false
    private let audio: AsyncStream<Audio>
    private let queue: AsyncStream<Audio>.Continuation
    private var audioTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var transcript = AntigravityTranscript()
    private var finished = false
    private var stopping = false
    private let update: (String) -> Void
    private let complete: (Result<String, Error>) -> Void

    let consume: (AVAudioPCMBuffer) -> Void

    init(update: @escaping (String) -> Void, complete: @escaping (Result<String, Error>) -> Void) throws {
        self.update = update
        self.complete = complete
        self.account = try AntigravityAccount.load()

        let (stream, continuation) = AsyncStream.makeStream(of: Audio.self, bufferingPolicy: .bufferingOldest(256))
        self.audio = stream
        self.queue = continuation
        let encoder = PCMEncoder(sampleRate: 16_000)
        self.consume = { buffer in
            guard let bytes = encoder.encode(buffer) else { return }
            if case .dropped = continuation.yield(.samples(bytes)) { continuation.finish() }
        }
        super.init()

        armTimeout(12, message: "Antigravity долго не отвечает. Проверьте сеть и вход в Antigravity.")
        startTask = Task { [weak self] in await self?.begin() }
    }

    func finish() {
        guard !finished, !stopping else { return }
        stopping = true
        if case .enqueued = queue.yield(.finish) {
            armTimeout(9, message: "Antigravity не завершил расшифровку.")
        } else {
            resolve(.failure(DictationError("Не удалось отправить всю запись.")))
        }
    }

    func cancel() {
        finished = true
        queue.finish()
        timeout?.cancel()
        startTask?.cancel()
        audioTask?.cancel()
        closeOutputStream()
        uploadTask?.cancel()
        uploadTask = nil
        streamSession?.invalidateAndCancel()
        streamSession = nil
        configSession?.invalidateAndCancel()
        configSession = nil
    }

    private func begin() async {
        do {
            let model = try await resolveModel()
            guard !finished else { return }
            startStream(model: model)
        } catch {
            resolve(.failure(error is DictationError ? error : DictationError(
                "Соединение с диктовкой Antigravity недоступно. Проверьте сеть и вход в Antigravity."
            )))
        }
    }

    private func resolveModel() async throws -> String {
        if let cached = Self.cachedModel, Date() < cached.until {
            return cached.model
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
        configSession = session
        defer {
            session.invalidateAndCancel()
            if configSession === session { configSession = nil }
        }

        var request = URLRequest(url: Self.fetchConfigURL)
        request.httpMethod = "GET"
        request.setValue("Bearer " + account.accessToken, forHTTPHeaderField: "Authorization")
        request.setValue(userAgent(), forHTTPHeaderField: "User-Agent")
        if let project = account.quotaProject {
            request.setValue(project, forHTTPHeaderField: "x-goog-user-project")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DictationError("Antigravity вернул неожиданный ответ конфигурации.")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw DictationError("Сессия Antigravity истекла. Откройте Antigravity, чтобы обновить вход.")
        }
        guard (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let surface = json["agySurfaceConfig"] as? [String: Any],
              let experiences = surface["audioTranscriptionExperiences"] as? [String: Any],
              let names = experiences["experienceNames"] as? [String],
              let model = names.first(where: { !$0.isEmpty }) else {
            throw DictationError("Для аккаунта Antigravity нет доступной модели диктовки.")
        }

        Self.cachedModel = (model, Date().addingTimeInterval(600))
        return model
    }

    private func startStream(model: String) {
        var input: InputStream?
        var output: OutputStream?
        Stream.getBoundStreams(withBufferSize: 65_536, inputStream: &input, outputStream: &output)
        guard let input, let output else {
            resolve(.failure(DictationError("Не удалось открыть поток отправки аудио.")))
            return
        }
        inputStream = input
        outputStream = output
        output.delegate = self
        output.schedule(in: .main, forMode: .common)
        output.open()

        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        let session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        streamSession = session

        var request = URLRequest(url: Self.bidiURL)
        request.httpMethod = "POST"
        request.setValue("application/grpc", forHTTPHeaderField: "Content-Type")
        request.setValue("trailers", forHTTPHeaderField: "TE")
        request.setValue("Bearer " + account.accessToken, forHTTPHeaderField: "Authorization")
        request.setValue(userAgent(), forHTTPHeaderField: "User-Agent")
        if let project = account.quotaProject {
            request.setValue(project, forHTTPHeaderField: "x-goog-user-project")
        }
        if let region = account.region, !region.isEmpty,
           let encoded = region.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            request.setValue("location=" + encoded, forHTTPHeaderField: "x-goog-request-params")
        }

        enqueueWrite(AntigravityWire.encodeSetup(model: model))
        let task = session.uploadTask(withStreamedRequest: request)
        uploadTask = task
        task.resume()
    }

    private func startAudioPump() {
        enqueueWrite(AntigravityWire.encodeActivityStart())
        audioTask = Task { [weak self] in
            guard let self else { return }
            for await command in self.audio {
                guard !self.finished else { return }
                switch command {
                case let .samples(bytes):
                    self.enqueueWrite(AntigravityWire.encodeAudioChunk(bytes))
                case .finish:
                    self.enqueueWrite(AntigravityWire.encodeAudioChunk(Data(count: 3_200)))
                    self.enqueueWrite(AntigravityWire.encodeActivityEnd())
                    self.enqueueWrite(AntigravityWire.encodeAudioStreamEnd())
                    self.finishWrite()
                    return
                }
            }
            if !self.finished && !self.stopping {
                self.resolve(.failure(DictationError("Не удалось отправить всю запись.")))
            }
        }
    }

    private func enqueueWrite(_ data: Data) {
        guard !finished, outputStream != nil else { return }
        pendingWrite.append(data)
        flushWrite()
    }

    private func finishWrite() {
        shouldCloseWrite = true
        flushWrite()
    }

    private func flushWrite() {
        guard let output = outputStream else { return }
        while !pendingWrite.isEmpty && output.hasSpaceAvailable {
            let written = pendingWrite.withUnsafeBytes { raw -> Int in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return output.write(ptr, maxLength: pendingWrite.count)
            }
            if written > 0 {
                pendingWrite.removeFirst(written)
            } else if written < 0 {
                resolve(.failure(DictationError("Соединение с диктовкой Antigravity прервалось.")))
                return
            } else {
                break
            }
        }
        if pendingWrite.isEmpty && shouldCloseWrite {
            closeOutputStream()
        }
    }

    private func closeOutputStream() {
        guard let output = outputStream else { return }
        output.delegate = nil
        output.remove(from: .main, forMode: .common)
        output.close()
        outputStream = nil
        pendingWrite.removeAll(keepingCapacity: false)
    }

    private func userAgent() -> String {
        "HoldToDictate/" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")
    }

    nonisolated func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        Task { @MainActor [weak self] in
            guard let self, !self.finished else { return }
            switch eventCode {
            case .hasSpaceAvailable:
                self.flushWrite()
            case .errorOccurred:
                self.resolve(.failure(DictationError("Соединение с диктовкой Antigravity прервалось.")))
            default:
                break
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                willPerformHTTPRedirection response: HTTPURLResponse,
                                newRequest request: URLRequest,
                                completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        Task { @MainActor [weak self] in
            completionHandler(self?.inputStream)
        }
    }

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                                didReceive response: URLResponse,
                                completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        Task { @MainActor [weak self] in
            guard let self, !self.finished else {
                completionHandler(.cancel)
                return
            }
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 401 || http.statusCode == 403 {
                    completionHandler(.cancel)
                    self.resolve(.failure(DictationError("Сессия Antigravity истекла. Откройте Antigravity, чтобы обновить вход.")))
                    return
                }
                if http.statusCode != 200 {
                    completionHandler(.cancel)
                    self.resolve(.failure(DictationError("Antigravity отклонил сеанс диктовки.")))
                    return
                }
                if let status = http.value(forHTTPHeaderField: "grpc-status")?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !status.isEmpty, status != "0" {
                    completionHandler(.cancel)
                    let msg = (status == "16" || status == "7")
                        ? "Сессия Antigravity истекла. Откройте Antigravity, чтобы обновить вход."
                        : "Antigravity отклонил сеанс диктовки."
                    self.resolve(.failure(DictationError(msg)))
                    return
                }
            }
            completionHandler(.allow)
        }
    }

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        Task { @MainActor [weak self] in
            guard let self, !self.finished else { return }
            self.receiveBuffer.append(data)
            do {
                let frames = try AntigravityWire.parseFrames(from: &self.receiveBuffer)
                for frame in frames {
                    let event = try AntigravityWire.decodeServerMessage(frame)
                    var changed = false
                    if let committed = event.committedText {
                        self.transcript.applyCommitted(committed)
                        changed = true
                    }
                    if let undecided = event.undecidedText {
                        self.transcript.applyUndecided(undecided)
                        changed = true
                    }
                    if changed { self.update(self.transcript.text) }
                    if event.setupComplete && !self.setupComplete {
                        self.setupComplete = true
                        if !self.stopping { self.timeout?.cancel() }
                        self.startAudioPump()
                    }
                }
            } catch {
                self.resolve(.failure(error is DictationError ? error : DictationError("Antigravity вернул незнакомый формат ответа.")))
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, !self.finished else { return }
            if error != nil {
                self.resolve(.failure(DictationError("Соединение с диктовкой Antigravity недоступно. Проверьте сеть и вход в Antigravity.")))
                return
            }
            if !self.setupComplete {
                self.resolve(.failure(DictationError("Antigravity закрыл сеанс до начала диктовки. Проверьте вход в Antigravity.")))
                return
            }
            if !self.stopping {
                self.resolve(.failure(DictationError("Antigravity досрочно закрыл диктовку.")))
                return
            }
            self.resolve(.success(self.transcript.text))
        }
    }

    private func armTimeout(_ seconds: Int, message: String) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.resolve(.failure(DictationError(message))) }
        }
    }

    private func resolve(_ result: Result<String, Error>) {
        guard !finished else { return }
        cancel()
        complete(result)
    }
}
